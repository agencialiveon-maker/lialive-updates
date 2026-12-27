-- ============================================================
-- Lia Live 3.23.166 (272) + Admin 3.10.126 (189)
-- REVENDA DE MOEDAS: estoque, venda pelo Lia ID, pedidos,
-- lucro, saque Pix, controle total no Admin.
-- Complementos do Marcio (2026-12-27 12:48):
--   * no Admin: controlar os revendedores, liberar, excluir
--     e varias funcoes (editar estoque/lucro/nivel, bloquear);
--   * so consegue abrir o painel quem e revendedor
--     (conferido no servidor: ativo e nao bloqueado).
--
-- PREPARADO, NAO EXECUTADO. So rodar com autorizacao dele.
-- Pagamento: Pix na chave da loja (Admin > Revenda).
-- Credito/entrega SO depois que o Admin confirmar o
-- pagamento no card Revenda (nunca automatico, nunca
-- inventado). Saque de lucro: pedido cai no Admin, ele
-- paga por fora e marca Pago; recusar devolve o lucro.
-- ============================================================

-- ------------------------------------------------------------
-- 0) CONFERIR ANTES (rodar junto; se algo faltar, parar)
-- ------------------------------------------------------------
select column_name, data_type
from information_schema.columns
where table_schema = 'public' and table_name = 'profiles'
  and column_name in ('id','coins','role','display_name',
                      'username','lia_id','vip_level')
order by column_name;

select proname from pg_proc
where pronamespace = 'public'::regnamespace
  and proname in ('lia_is_admin');

select slug from public.announcements
where slug = 'revenda_config';

-- lia_is_admin: cria so se ainda nao existir (nao sobrescreve)
do $$
begin
  if not exists (
    select 1 from pg_proc
    where pronamespace = 'public'::regnamespace
      and proname = 'lia_is_admin'
  ) then
    execute $f$
      create function public.lia_is_admin()
      returns boolean
      language sql stable security definer
      set search_path = public
      as $b$
        select exists (
          select 1 from public.profiles
          where id = auth.uid() and role = 'admin'
        )
      $b$
    $f$;
  end if;
end $$;

-- ------------------------------------------------------------
-- 1) TABELAS
-- ------------------------------------------------------------
create table if not exists public.revenda_revendedores (
  user_id uuid primary key,
  status text not null default 'ativo'
    check (status in ('pendente','ativo','bloqueado')),
  bloqueado boolean not null default false,
  nivel text not null default 'Bronze',
  estoque_coins bigint not null default 0,
  lucro_centavos bigint not null default 0,
  vendido_total_coins bigint not null default 0,
  nome_loja text not null default '',
  chave_pix text not null default '',
  criado_em timestamptz not null default now(),
  atualizado_em timestamptz not null default now()
);

create table if not exists public.revenda_pedidos (
  id uuid primary key default gen_random_uuid(),
  revendedor_id uuid not null,
  cliente_id uuid not null,
  cliente_lia_id text not null,
  coins bigint not null check (coins > 0),
  preco_centavos bigint not null check (preco_centavos > 0),
  custo_centavos bigint not null default 0,
  taxa_centavos bigint not null default 0,
  lucro_centavos bigint not null default 0,
  status text not null default 'aguardando_pago'
    check (status in ('aguardando_pago','aguardando_confirmacao',
                      'entregue','cancelado')),
  idempotency_key text not null,
  criado_em timestamptz not null default now(),
  pago_em timestamptz,
  entregue_em timestamptz,
  unique (revendedor_id, idempotency_key)
);

create table if not exists public.revenda_estoque_compras (
  id uuid primary key default gen_random_uuid(),
  revendedor_id uuid not null,
  coins bigint not null check (coins > 0),
  preco_centavos bigint not null check (preco_centavos > 0),
  status text not null default 'aguardando_pago'
    check (status in ('aguardando_pago','aguardando_confirmacao',
                      'creditado','cancelado')),
  idempotency_key text not null,
  criado_em timestamptz not null default now(),
  pago_em timestamptz,
  creditado_em timestamptz,
  unique (revendedor_id, idempotency_key)
);

create table if not exists public.revenda_saques (
  id uuid primary key default gen_random_uuid(),
  revendedor_id uuid not null,
  valor_centavos bigint not null check (valor_centavos > 0),
  chave_pix text not null,
  status text not null default 'solicitado'
    check (status in ('solicitado','pago','recusado','cancelado')),
  idempotency_key text not null,
  criado_em timestamptz not null default now(),
  resolvido_em timestamptz,
  unique (revendedor_id, idempotency_key)
);

create table if not exists public.revenda_ledger (
  id bigint generated always as identity primary key,
  revendedor_id uuid,
  tipo text not null,
  descricao text not null default '',
  coins bigint not null default 0,
  valor_centavos bigint not null default 0,
  referencia text not null default '',
  criado_em timestamptz not null default now()
);

create index if not exists revenda_pedidos_rev_idx
  on public.revenda_pedidos (revendedor_id, criado_em desc);
create index if not exists revenda_pedidos_status_idx
  on public.revenda_pedidos (status, criado_em desc);
create index if not exists revenda_compras_status_idx
  on public.revenda_estoque_compras (status, criado_em desc);
create index if not exists revenda_saques_status_idx
  on public.revenda_saques (status, criado_em desc);
create index if not exists revenda_ledger_rev_idx
  on public.revenda_ledger (revendedor_id, criado_em desc);

alter table public.revenda_revendedores enable row level security;
alter table public.revenda_pedidos enable row level security;
alter table public.revenda_estoque_compras enable row level security;
alter table public.revenda_saques enable row level security;
alter table public.revenda_ledger enable row level security;

revoke all on public.revenda_revendedores from anon, authenticated;
revoke all on public.revenda_pedidos from anon, authenticated;
revoke all on public.revenda_estoque_compras from anon, authenticated;
revoke all on public.revenda_saques from anon, authenticated;
revoke all on public.revenda_ledger from anon, authenticated;

-- ------------------------------------------------------------
-- 2) AJUDANTES
-- ------------------------------------------------------------
create or replace function public.lia_revenda_config()
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
declare
  v_body text;
  v_padrao jsonb := jsonb_build_object(
    'enabled', true,
    'aprovacao_manual', true,
    'vip_minimo', 0,
    'pix_chave', '',
    'estoque_coins', jsonb_build_array(10000,50000,100000,500000),
    'estoque_precos_centavos',
      jsonb_build_array(7990,34990,59990,249990),
    'estoque_desconto_pct', jsonb_build_array(20,30,40,50),
    'custo_centavos_por_1000', 600,
    'preco_min_centavos_por_1000', 500,
    'preco_max_centavos_por_1000', 2000,
    'taxa_pct', 0,
    'limite_diario_coins', 0,
    'saque_minimo_centavos', 1000
  );
begin
  select body into v_body from public.announcements
  where slug = 'revenda_config' limit 1;
  if v_body is null or v_body = '' then
    return v_padrao;
  end if;
  return v_padrao || v_body::jsonb;
exception when others then
  return v_padrao;
end $$;

create or replace function public.lia_revenda_log(
  p_rev uuid, p_tipo text, p_descricao text,
  p_coins bigint, p_valor bigint, p_ref text)
returns void
language sql security definer
set search_path = public
as $$
  insert into public.revenda_ledger
    (revendedor_id, tipo, descricao, coins, valor_centavos,
     referencia)
  values (p_rev, p_tipo, p_descricao, coalesce(p_coins,0),
          coalesce(p_valor,0), coalesce(p_ref,''));
$$;

-- So revendedor ativo (liberado, nao bloqueado) usa o painel.
create or replace function public.lia_revenda_exigir_ativo()
returns public.revenda_revendedores
language plpgsql security definer
set search_path = public
as $$
declare
  v_rev public.revenda_revendedores;
  v_cfg jsonb := public.lia_revenda_config();
begin
  if auth.uid() is null then
    raise exception 'Entre na sua conta primeiro';
  end if;
  if not coalesce((v_cfg->>'enabled')::boolean, true) then
    raise exception 'Revenda desligada pelo Admin';
  end if;
  select * into v_rev from public.revenda_revendedores
  where user_id = auth.uid();
  if not found then
    raise exception 'Painel so para revendedor';
  end if;
  if v_rev.bloqueado or v_rev.status = 'bloqueado' then
    raise exception 'Revenda bloqueada pelo Admin';
  end if;
  if v_rev.status = 'pendente' then
    raise exception 'Aguardando liberacao do Admin';
  end if;
  return v_rev;
end $$;

create or replace function public.lia_revenda_estado_json(
  p_user uuid)
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
declare
  v_rev public.revenda_revendedores;
  v_resultado jsonb;
begin
  select * into v_rev from public.revenda_revendedores
  where user_id = p_user;
  if not found then
    return jsonb_build_object(
      'revendedor', null,
      'pedidos', '[]'::jsonb,
      'compras', '[]'::jsonb,
      'historico', '[]'::jsonb,
      'vendido_hoje_coins', 0,
      'lucro_hoje_centavos', 0,
      'lucro_mes_centavos', 0,
      'a_receber_centavos', 0
    );
  end if;
  select jsonb_build_object(
    'revendedor', jsonb_build_object(
      'user_id', v_rev.user_id,
      'status', v_rev.status,
      'bloqueado', v_rev.bloqueado,
      'nivel', v_rev.nivel,
      'estoque_coins', v_rev.estoque_coins,
      'lucro_centavos', v_rev.lucro_centavos,
      'vendido_total_coins', v_rev.vendido_total_coins,
      'nome_loja', v_rev.nome_loja,
      'chave_pix', v_rev.chave_pix
    ),
    'pedidos', coalesce((
      select jsonb_agg(to_jsonb(p) order by p.criado_em desc)
      from (select * from public.revenda_pedidos
            where revendedor_id = p_user
            order by criado_em desc limit 50) p
    ), '[]'::jsonb),
    'compras', coalesce((
      select jsonb_agg(to_jsonb(c) order by c.criado_em desc)
      from (select * from public.revenda_estoque_compras
            where revendedor_id = p_user
            order by criado_em desc limit 20) c
    ), '[]'::jsonb),
    'historico', coalesce((
      select jsonb_agg(to_jsonb(l) order by l.criado_em desc)
      from (select * from public.revenda_ledger
            where revendedor_id = p_user
            order by criado_em desc limit 50) l
    ), '[]'::jsonb),
    'vendido_hoje_coins', coalesce((
      select sum(coins) from public.revenda_pedidos
      where revendedor_id = p_user and status = 'entregue'
        and entregue_em >= date_trunc('day', now())
    ), 0),
    'lucro_hoje_centavos', coalesce((
      select sum(lucro_centavos) from public.revenda_pedidos
      where revendedor_id = p_user and status = 'entregue'
        and entregue_em >= date_trunc('day', now())
    ), 0),
    'lucro_mes_centavos', coalesce((
      select sum(lucro_centavos) from public.revenda_pedidos
      where revendedor_id = p_user and status = 'entregue'
        and entregue_em >= date_trunc('month', now())
    ), 0),
    'a_receber_centavos', coalesce((
      select sum(preco_centavos) from public.revenda_pedidos
      where revendedor_id = p_user
        and status in ('aguardando_pago','aguardando_confirmacao')
    ), 0)
  ) into v_resultado;
  return v_resultado;
end $$;

-- ------------------------------------------------------------
-- 3) RPCs DO REVENDEDOR
-- ------------------------------------------------------------
create or replace function public.lia_revenda_estado()
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
begin
  if auth.uid() is null then
    raise exception 'Entre na sua conta primeiro';
  end if;
  return public.lia_revenda_estado_json(auth.uid());
end $$;

create or replace function public.lia_revenda_ativar()
returns jsonb
language plpgsql security definer
set search_path = public
as $$
declare
  v_cfg jsonb := public.lia_revenda_config();
  v_vip bigint := 0;
  v_status text;
begin
  if auth.uid() is null then
    raise exception 'Entre na sua conta primeiro';
  end if;
  if not coalesce((v_cfg->>'enabled')::boolean, true) then
    raise exception 'Revenda desligada pelo Admin';
  end if;
  select coalesce((to_jsonb(p)->>'vip_level')::bigint, 0)
    into v_vip
  from public.profiles p where p.id = auth.uid();
  if v_vip < coalesce((v_cfg->>'vip_minimo')::bigint, 0) then
    raise exception 'Precisa de VIP % para revender',
      (v_cfg->>'vip_minimo');
  end if;
  v_status := case
    when coalesce((v_cfg->>'aprovacao_manual')::boolean, true)
      then 'pendente' else 'ativo' end;
  insert into public.revenda_revendedores (user_id, status)
  values (auth.uid(), v_status)
  on conflict (user_id) do nothing;
  perform public.lia_revenda_log(auth.uid(), 'ativacao',
    case when v_status = 'pendente'
      then 'Solicitou revenda, aguardando liberacao do Admin'
      else 'Revenda ativada' end, 0, 0, '');
  return public.lia_revenda_estado_json(auth.uid());
end $$;

create or replace function public.lia_revenda_comprar_estoque(
  p_coins bigint, p_idempotency_key text)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
declare
  v_rev public.revenda_revendedores :=
    public.lia_revenda_exigir_ativo();
  v_cfg jsonb := public.lia_revenda_config();
  v_preco bigint;
  v_compra public.revenda_estoque_compras;
  i int;
begin
  if p_idempotency_key is null or p_idempotency_key = '' then
    raise exception 'Pedido sem chave, tenta de novo';
  end if;
  select * into v_compra from public.revenda_estoque_compras
  where revendedor_id = auth.uid()
    and idempotency_key = p_idempotency_key;
  if found then
    return jsonb_build_object('compra', to_jsonb(v_compra));
  end if;
  for i in 0 .. jsonb_array_length(v_cfg->'estoque_coins') - 1 loop
    if (v_cfg->'estoque_coins'->>i)::bigint = p_coins then
      v_preco := (v_cfg->'estoque_precos_centavos'->>i)::bigint;
    end if;
  end loop;
  if v_preco is null then
    raise exception 'Pacote de estoque nao existe mais';
  end if;
  insert into public.revenda_estoque_compras
    (revendedor_id, coins, preco_centavos, idempotency_key)
  values (auth.uid(), p_coins, v_preco, p_idempotency_key)
  returning * into v_compra;
  perform public.lia_revenda_log(auth.uid(), 'estoque_pedido',
    'Pedido de estoque aguardando pagamento', p_coins, v_preco,
    v_compra.id::text);
  return jsonb_build_object('compra', to_jsonb(v_compra));
end $$;

create or replace function public.lia_revenda_vender(
  p_cliente_lia_id text, p_coins bigint,
  p_preco_centavos bigint, p_idempotency_key text)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
declare
  v_rev public.revenda_revendedores;
  v_cfg jsonb := public.lia_revenda_config();
  v_cliente uuid;
  v_pedido public.revenda_pedidos;
  v_por_1000 numeric;
  v_custo bigint;
  v_taxa bigint;
  v_hoje bigint;
  v_limite bigint;
begin
  v_rev := public.lia_revenda_exigir_ativo();
  if p_idempotency_key is null or p_idempotency_key = '' then
    raise exception 'Pedido sem chave, tenta de novo';
  end if;
  select * into v_pedido from public.revenda_pedidos
  where revendedor_id = auth.uid()
    and idempotency_key = p_idempotency_key;
  if found then
    return jsonb_build_object('pedido', to_jsonb(v_pedido));
  end if;
  if p_coins is null or p_coins <= 0 then
    raise exception 'Quantidade invalida';
  end if;
  if p_preco_centavos is null or p_preco_centavos <= 0 then
    raise exception 'Preco invalido';
  end if;
  select p.id into v_cliente from public.profiles p
  where to_jsonb(p)->>'lia_id' = trim(p_cliente_lia_id)
  limit 1;
  if v_cliente is null then
    raise exception 'Cliente nao encontrado pelo Lia ID';
  end if;
  if v_cliente = auth.uid() then
    raise exception 'Nao da para vender para voce mesmo';
  end if;
  v_por_1000 := p_preco_centavos::numeric * 1000 / p_coins;
  if v_por_1000 <
      coalesce((v_cfg->>'preco_min_centavos_por_1000')::bigint, 500)
     or v_por_1000 >
      coalesce((v_cfg->>'preco_max_centavos_por_1000')::bigint, 2000)
  then
    raise exception 'Preco fora do minimo/maximo do Admin';
  end if;
  v_limite := coalesce((v_cfg->>'limite_diario_coins')::bigint, 0);
  if v_limite > 0 then
    select coalesce(sum(coins),0) into v_hoje
    from public.revenda_pedidos
    where revendedor_id = auth.uid()
      and status <> 'cancelado'
      and criado_em >= date_trunc('day', now());
    if v_hoje + p_coins > v_limite then
      raise exception 'Limite diario de venda atingido';
    end if;
  end if;
  -- reserva o estoque na hora (devolve se cancelar)
  update public.revenda_revendedores
  set estoque_coins = estoque_coins - p_coins,
      atualizado_em = now()
  where user_id = auth.uid() and estoque_coins >= p_coins
  returning * into v_rev;
  if not found then
    raise exception 'Estoque insuficiente';
  end if;
  v_custo := round(p_coins::numeric
    * coalesce((v_cfg->>'custo_centavos_por_1000')::bigint, 600)
    / 1000);
  v_taxa := round(p_preco_centavos::numeric
    * coalesce((v_cfg->>'taxa_pct')::bigint, 0) / 100);
  insert into public.revenda_pedidos
    (revendedor_id, cliente_id, cliente_lia_id, coins,
     preco_centavos, custo_centavos, taxa_centavos,
     lucro_centavos, idempotency_key)
  values (auth.uid(), v_cliente, trim(p_cliente_lia_id), p_coins,
     p_preco_centavos, v_custo, v_taxa,
     p_preco_centavos - v_custo - v_taxa, p_idempotency_key)
  returning * into v_pedido;
  perform public.lia_revenda_log(auth.uid(), 'venda_pedido',
    'Venda aguardando pagamento, Lia ID '
      || trim(p_cliente_lia_id),
    p_coins, p_preco_centavos, v_pedido.id::text);
  return jsonb_build_object('pedido', to_jsonb(v_pedido));
end $$;

create or replace function public.lia_revenda_avisar_pagamento(
  p_tipo text, p_id uuid)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
declare v_n int;
begin
  perform public.lia_revenda_exigir_ativo();
  if p_tipo = 'estoque' then
    update public.revenda_estoque_compras
    set status = 'aguardando_confirmacao', pago_em = now()
    where id = p_id and revendedor_id = auth.uid()
      and status = 'aguardando_pago';
  else
    update public.revenda_pedidos
    set status = 'aguardando_confirmacao', pago_em = now()
    where id = p_id and revendedor_id = auth.uid()
      and status = 'aguardando_pago';
  end if;
  get diagnostics v_n = row_count;
  return jsonb_build_object('ok', v_n > 0);
end $$;

create or replace function public.lia_revenda_cancelar(
  p_tipo text, p_id uuid)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
declare
  v_pedido public.revenda_pedidos;
  v_n int;
begin
  perform public.lia_revenda_exigir_ativo();
  if p_tipo = 'estoque' then
    update public.revenda_estoque_compras
    set status = 'cancelado'
    where id = p_id and revendedor_id = auth.uid()
      and status in ('aguardando_pago','aguardando_confirmacao');
    get diagnostics v_n = row_count;
  else
    update public.revenda_pedidos
    set status = 'cancelado'
    where id = p_id and revendedor_id = auth.uid()
      and status in ('aguardando_pago','aguardando_confirmacao')
    returning * into v_pedido;
    get diagnostics v_n = row_count;
    if v_n > 0 then
      update public.revenda_revendedores
      set estoque_coins = estoque_coins + v_pedido.coins,
          atualizado_em = now()
      where user_id = auth.uid();
      perform public.lia_revenda_log(auth.uid(), 'venda_cancelada',
        'Venda cancelada, estoque devolvido',
        v_pedido.coins, v_pedido.preco_centavos,
        v_pedido.id::text);
    end if;
  end if;
  return jsonb_build_object('ok', v_n > 0);
end $$;

create or replace function public.lia_revenda_loja(
  p_nome_loja text, p_chave_pix text)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
begin
  perform public.lia_revenda_exigir_ativo();
  update public.revenda_revendedores
  set nome_loja = coalesce(trim(p_nome_loja), ''),
      chave_pix = coalesce(trim(p_chave_pix), ''),
      atualizado_em = now()
  where user_id = auth.uid();
  return public.lia_revenda_estado_json(auth.uid());
end $$;

create or replace function public.lia_revenda_sacar(
  p_valor_centavos bigint, p_chave_pix text,
  p_idempotency_key text)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
declare
  v_cfg jsonb := public.lia_revenda_config();
  v_saque public.revenda_saques;
  v_min bigint;
begin
  perform public.lia_revenda_exigir_ativo();
  if p_idempotency_key is null or p_idempotency_key = '' then
    raise exception 'Saque sem chave, tenta de novo';
  end if;
  select * into v_saque from public.revenda_saques
  where revendedor_id = auth.uid()
    and idempotency_key = p_idempotency_key;
  if found then
    return jsonb_build_object('saque', to_jsonb(v_saque));
  end if;
  v_min := coalesce((v_cfg->>'saque_minimo_centavos')::bigint, 1000);
  if p_valor_centavos is null or p_valor_centavos < v_min then
    raise exception 'Saque abaixo do minimo do Admin';
  end if;
  if p_chave_pix is null or trim(p_chave_pix) = '' then
    raise exception 'Coloque sua chave Pix';
  end if;
  -- reserva o lucro na hora (devolve se o Admin recusar)
  update public.revenda_revendedores
  set lucro_centavos = lucro_centavos - p_valor_centavos,
      atualizado_em = now()
  where user_id = auth.uid()
    and lucro_centavos >= p_valor_centavos;
  if not found then
    raise exception 'Lucro insuficiente';
  end if;
  insert into public.revenda_saques
    (revendedor_id, valor_centavos, chave_pix, idempotency_key)
  values (auth.uid(), p_valor_centavos, trim(p_chave_pix),
          p_idempotency_key)
  returning * into v_saque;
  perform public.lia_revenda_log(auth.uid(), 'saque_pedido',
    'Saque de lucro solicitado, aguardando o Admin',
    0, p_valor_centavos, v_saque.id::text);
  return jsonb_build_object('saque', to_jsonb(v_saque));
end $$;

-- ------------------------------------------------------------
-- 4) RPCs DO ADMIN: controlar, liberar, excluir, varias funcoes
-- ------------------------------------------------------------
create or replace function public.lia_revenda_exigir_admin()
returns void
language plpgsql security definer
set search_path = public
as $$
begin
  if auth.uid() is null or not public.lia_is_admin() then
    raise exception 'So o Admin';
  end if;
end $$;

create or replace function public.lia_revenda_admin_estado()
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
declare v_resultado jsonb;
begin
  perform public.lia_revenda_exigir_admin();
  select jsonb_build_object(
    'pedidos', coalesce((
      select jsonb_agg(x order by x->>'criado_em' desc)
      from (
        select jsonb_build_object(
          'tipo', 'venda', 'id', p.id, 'coins', p.coins,
          'preco_centavos', p.preco_centavos,
          'status', p.status,
          'cliente_lia_id', p.cliente_lia_id,
          'revendedor_nome', coalesce(
            pr.display_name, pr.username, 'Revendedor'),
          'criado_em', p.criado_em) as x
        from public.revenda_pedidos p
        left join public.profiles pr on pr.id = p.revendedor_id
        where p.status in
          ('aguardando_pago','aguardando_confirmacao')
        union all
        select jsonb_build_object(
          'tipo', 'estoque', 'id', c.id, 'coins', c.coins,
          'preco_centavos', c.preco_centavos,
          'status', c.status, 'cliente_lia_id', '-',
          'revendedor_nome', coalesce(
            pr.display_name, pr.username, 'Revendedor'),
          'criado_em', c.criado_em)
        from public.revenda_estoque_compras c
        left join public.profiles pr on pr.id = c.revendedor_id
        where c.status in
          ('aguardando_pago','aguardando_confirmacao')
      ) u
    ), '[]'::jsonb),
    'saques', coalesce((
      select jsonb_agg(jsonb_build_object(
          'id', s.id, 'valor_centavos', s.valor_centavos,
          'chave_pix', s.chave_pix, 'status', s.status,
          'revendedor_nome', coalesce(
            pr.display_name, pr.username, 'Revendedor'),
          'criado_em', s.criado_em)
        order by s.criado_em desc)
      from public.revenda_saques s
      left join public.profiles pr on pr.id = s.revendedor_id
      where s.status = 'solicitado'
    ), '[]'::jsonb),
    'revendedores', coalesce((
      select jsonb_agg(jsonb_build_object(
          'user_id', r.user_id, 'status', r.status,
          'bloqueado', r.bloqueado, 'nivel', r.nivel,
          'estoque_coins', r.estoque_coins,
          'lucro_centavos', r.lucro_centavos,
          'vendido_total_coins', r.vendido_total_coins,
          'nome_loja', r.nome_loja,
          'chave_pix', r.chave_pix,
          'nome', coalesce(pr.display_name, pr.username,
                           'Revendedor'),
          'lia_id', to_jsonb(pr)->>'lia_id',
          'criado_em', r.criado_em)
        order by (r.status = 'pendente') desc, r.criado_em desc)
      from public.revenda_revendedores r
      left join public.profiles pr on pr.id = r.user_id
    ), '[]'::jsonb),
    'auditoria', coalesce((
      select jsonb_agg(to_jsonb(l) order by l.criado_em desc)
      from (select * from public.revenda_ledger
            order by criado_em desc limit 50) l
    ), '[]'::jsonb)
  ) into v_resultado;
  return v_resultado;
end $$;

-- Confirmar pagamento: entrega/credito uma unica vez.
create or replace function public.lia_revenda_admin_confirmar(
  p_tipo text, p_id uuid)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
declare
  v_pedido public.revenda_pedidos;
  v_compra public.revenda_estoque_compras;
begin
  perform public.lia_revenda_exigir_admin();
  if p_tipo = 'estoque' then
    update public.revenda_estoque_compras
    set status = 'creditado', creditado_em = now(),
        pago_em = coalesce(pago_em, now())
    where id = p_id
      and status in ('aguardando_pago','aguardando_confirmacao')
    returning * into v_compra;
    if not found then
      raise exception 'Pedido de estoque ja resolvido';
    end if;
    update public.revenda_revendedores
    set estoque_coins = estoque_coins + v_compra.coins,
        atualizado_em = now()
    where user_id = v_compra.revendedor_id;
    perform public.lia_revenda_log(v_compra.revendedor_id,
      'estoque_creditado',
      'Admin confirmou o Pix, estoque creditado',
      v_compra.coins, v_compra.preco_centavos,
      v_compra.id::text);
    return jsonb_build_object('ok', true, 'tipo', 'estoque');
  end if;
  update public.revenda_pedidos
  set status = 'entregue', entregue_em = now(),
      pago_em = coalesce(pago_em, now())
  where id = p_id
    and status in ('aguardando_pago','aguardando_confirmacao')
  returning * into v_pedido;
  if not found then
    raise exception 'Venda ja resolvida';
  end if;
  update public.profiles
  set coins = coalesce(coins, 0) + v_pedido.coins
  where id = v_pedido.cliente_id;
  update public.revenda_revendedores
  set lucro_centavos = lucro_centavos + v_pedido.lucro_centavos,
      vendido_total_coins =
        vendido_total_coins + v_pedido.coins,
      atualizado_em = now()
  where user_id = v_pedido.revendedor_id;
  perform public.lia_revenda_log(v_pedido.revendedor_id,
    'venda_entregue',
    'Admin confirmou o Pix, moedas entregues ao Lia ID '
      || v_pedido.cliente_lia_id,
    v_pedido.coins, v_pedido.preco_centavos,
    v_pedido.id::text);
  return jsonb_build_object('ok', true, 'tipo', 'venda');
end $$;

create or replace function public.lia_revenda_admin_saque(
  p_id uuid, p_acao text)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
declare v_saque public.revenda_saques;
begin
  perform public.lia_revenda_exigir_admin();
  if p_acao not in ('pago','recusado') then
    raise exception 'Acao invalida';
  end if;
  update public.revenda_saques
  set status = p_acao, resolvido_em = now()
  where id = p_id and status = 'solicitado'
  returning * into v_saque;
  if not found then
    raise exception 'Saque ja resolvido';
  end if;
  if p_acao = 'recusado' then
    update public.revenda_revendedores
    set lucro_centavos = lucro_centavos + v_saque.valor_centavos,
        atualizado_em = now()
    where user_id = v_saque.revendedor_id;
  end if;
  perform public.lia_revenda_log(v_saque.revendedor_id,
    'saque_' || p_acao,
    case when p_acao = 'pago'
      then 'Admin pagou o saque de lucro'
      else 'Admin recusou o saque, lucro devolvido' end,
    0, v_saque.valor_centavos, v_saque.id::text);
  return jsonb_build_object('ok', true);
end $$;

-- Liberar revendedor (pendente ou bloqueado -> ativo)
create or replace function public.lia_revenda_admin_liberar(
  p_user_id uuid)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
begin
  perform public.lia_revenda_exigir_admin();
  update public.revenda_revendedores
  set status = 'ativo', bloqueado = false, atualizado_em = now()
  where user_id = p_user_id;
  if not found then
    raise exception 'Revendedor nao encontrado';
  end if;
  perform public.lia_revenda_log(p_user_id, 'liberado',
    'Admin liberou o revendedor', 0, 0, '');
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.lia_revenda_admin_bloquear(
  p_user_id uuid, p_bloquear boolean)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
begin
  perform public.lia_revenda_exigir_admin();
  update public.revenda_revendedores
  set bloqueado = p_bloquear,
      status = case when p_bloquear then 'bloqueado'
                    else 'ativo' end,
      atualizado_em = now()
  where user_id = p_user_id;
  if not found then
    raise exception 'Revendedor nao encontrado';
  end if;
  perform public.lia_revenda_log(p_user_id,
    case when p_bloquear then 'bloqueado' else 'desbloqueado' end,
    case when p_bloquear then 'Admin bloqueou o revendedor'
         else 'Admin desbloqueou o revendedor' end, 0, 0, '');
  return jsonb_build_object('ok', true);
end $$;

-- Editar estoque, lucro e nivel (com auditoria antes/depois)
create or replace function public.lia_revenda_admin_editar(
  p_user_id uuid, p_estoque_coins bigint,
  p_lucro_centavos bigint, p_nivel text)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
declare v_antes public.revenda_revendedores;
begin
  perform public.lia_revenda_exigir_admin();
  if p_estoque_coins < 0 or p_lucro_centavos < 0 then
    raise exception 'Estoque/lucro nao pode ser negativo';
  end if;
  select * into v_antes from public.revenda_revendedores
  where user_id = p_user_id;
  if not found then
    raise exception 'Revendedor nao encontrado';
  end if;
  update public.revenda_revendedores
  set estoque_coins = p_estoque_coins,
      lucro_centavos = p_lucro_centavos,
      nivel = coalesce(nullif(trim(p_nivel), ''), nivel),
      atualizado_em = now()
  where user_id = p_user_id;
  perform public.lia_revenda_log(p_user_id, 'editado',
    'Admin editou: estoque ' || v_antes.estoque_coins
      || ' -> ' || p_estoque_coins || ', lucro '
      || v_antes.lucro_centavos || ' -> ' || p_lucro_centavos
      || ' centavos, nivel ' || v_antes.nivel || ' -> '
      || coalesce(nullif(trim(p_nivel), ''), v_antes.nivel),
    p_estoque_coins - v_antes.estoque_coins,
    p_lucro_centavos - v_antes.lucro_centavos, '');
  return jsonb_build_object('ok', true);
end $$;

-- Excluir revendedor: cancela o que esta aguardando,
-- apaga o cadastro, historico fica na auditoria/pedidos.
create or replace function public.lia_revenda_admin_excluir(
  p_user_id uuid)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
declare v_rev public.revenda_revendedores;
begin
  perform public.lia_revenda_exigir_admin();
  select * into v_rev from public.revenda_revendedores
  where user_id = p_user_id;
  if not found then
    raise exception 'Revendedor nao encontrado';
  end if;
  update public.revenda_pedidos set status = 'cancelado'
  where revendedor_id = p_user_id
    and status in ('aguardando_pago','aguardando_confirmacao');
  update public.revenda_estoque_compras set status = 'cancelado'
  where revendedor_id = p_user_id
    and status in ('aguardando_pago','aguardando_confirmacao');
  update public.revenda_saques
  set status = 'cancelado', resolvido_em = now()
  where revendedor_id = p_user_id and status = 'solicitado';
  perform public.lia_revenda_log(p_user_id, 'excluido',
    'Admin excluiu o revendedor (estoque '
      || v_rev.estoque_coins || ' moedas e lucro '
      || v_rev.lucro_centavos || ' centavos zerados)',
    v_rev.estoque_coins, v_rev.lucro_centavos, '');
  delete from public.revenda_revendedores
  where user_id = p_user_id;
  return jsonb_build_object('ok', true);
end $$;

-- ------------------------------------------------------------
-- 5) PERMISSOES + CONFIG INICIAL (padrao da previa)
-- ------------------------------------------------------------
revoke all on function public.lia_revenda_config()
  from public, anon, authenticated;
revoke all on function public.lia_revenda_log(
  uuid, text, text, bigint, bigint, text)
  from public, anon, authenticated;
revoke all on function public.lia_revenda_exigir_ativo()
  from public, anon, authenticated;
revoke all on function public.lia_revenda_estado_json(uuid)
  from public, anon, authenticated;
revoke all on function public.lia_revenda_exigir_admin()
  from public, anon, authenticated;

grant execute on function public.lia_revenda_estado()
  to authenticated;
grant execute on function public.lia_revenda_ativar()
  to authenticated;
grant execute on function public.lia_revenda_comprar_estoque(
  bigint, text) to authenticated;
grant execute on function public.lia_revenda_vender(
  text, bigint, bigint, text) to authenticated;
grant execute on function public.lia_revenda_avisar_pagamento(
  text, uuid) to authenticated;
grant execute on function public.lia_revenda_cancelar(text, uuid)
  to authenticated;
grant execute on function public.lia_revenda_loja(text, text)
  to authenticated;
grant execute on function public.lia_revenda_sacar(
  bigint, text, text) to authenticated;
grant execute on function public.lia_revenda_admin_estado()
  to authenticated;
grant execute on function public.lia_revenda_admin_confirmar(
  text, uuid) to authenticated;
grant execute on function public.lia_revenda_admin_saque(uuid, text)
  to authenticated;
grant execute on function public.lia_revenda_admin_liberar(uuid)
  to authenticated;
grant execute on function public.lia_revenda_admin_bloquear(
  uuid, boolean) to authenticated;
grant execute on function public.lia_revenda_admin_editar(
  uuid, bigint, bigint, text) to authenticated;
grant execute on function public.lia_revenda_admin_excluir(uuid)
  to authenticated;

insert into public.announcements (slug, title, body, active)
values (
  'revenda_config',
  'Revenda de Moedas Lia Live',
  jsonb_build_object(
    'version', 1,
    'enabled', true,
    'aprovacao_manual', true,
    'vip_minimo', 0,
    'pix_chave', '',
    'estoque_coins', jsonb_build_array(10000,50000,100000,500000),
    'estoque_precos_centavos',
      jsonb_build_array(7990,34990,59990,249990),
    'estoque_desconto_pct', jsonb_build_array(20,30,40,50),
    'custo_centavos_por_1000', 600,
    'preco_min_centavos_por_1000', 500,
    'preco_max_centavos_por_1000', 2000,
    'taxa_pct', 0,
    'limite_diario_coins', 0,
    'saque_minimo_centavos', 1000
  )::text,
  true
)
on conflict (slug) do nothing;

-- Conferir no fim
select 'revenda_revendedores' as tabela, count(*) as linhas
from public.revenda_revendedores
union all
select 'revenda_pedidos', count(*) from public.revenda_pedidos
union all
select 'revenda_estoque_compras', count(*)
from public.revenda_estoque_compras
union all
select 'revenda_saques', count(*) from public.revenda_saques
union all
select 'revenda_ledger', count(*) from public.revenda_ledger;

select slug, active from public.announcements
where slug = 'revenda_config';
