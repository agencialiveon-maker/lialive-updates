-- ============================================================
-- Lia Live — SITE PHP administravel vinculado ao app
-- Venda de moedas pelo site creditando no saldo do app,
-- conferir Lia ID e Admin PHP controlando revendedores/saques.
--
-- PREPARADO, NAO EXECUTADO. So rodar com autorizacao do Marcio.
-- Rodar o arquivo INTEIRO uma unica vez. No final ele mostra
-- o SEGREDO DO SITE uma unica vez: copiar e colar no Admin
-- PHP (Configuracoes > Segredo do site). Nao compartilhar.
-- O site usa so a chave anon + esse segredo (sem service_role).
-- Credito: uma unica vez por pedido, nunca inventado.
-- ============================================================

-- 0) CONFERIR ANTES (se algo faltar, parar)
select column_name, data_type
from information_schema.columns
where table_schema = 'public' and table_name = 'profiles'
  and column_name in ('id','coins','display_name','username','lia_id')
order by column_name;

select to_regclass('public.revenda_revendedores') as revenda_ok;

create extension if not exists pgcrypto;

-- 1) SEGREDO + LEDGER DE VENDAS DO SITE
create table if not exists public.site_config_segredo (
  id int primary key check (id = 1),
  segredo_hash text not null,
  criado_em timestamptz not null default now()
);
create table if not exists public.site_vendas_ledger (
  id bigint generated always as identity primary key,
  pedido_ref text not null unique,
  cliente_id uuid not null,
  lia_id text not null,
  coins bigint not null check (coins > 0),
  valor_centavos bigint not null default 0,
  criado_em timestamptz not null default now()
);
alter table public.site_config_segredo enable row level security;
alter table public.site_vendas_ledger enable row level security;
revoke all on public.site_config_segredo from anon, authenticated;
revoke all on public.site_vendas_ledger from anon, authenticated;

-- Gera o segredo so na primeira vez; depois nao mostra de novo.
do $$
declare v_segredo text;
begin
  if not exists (select 1 from public.site_config_segredo where id = 1) then
    v_segredo := encode(gen_random_bytes(24), 'hex');
    insert into public.site_config_segredo(id, segredo_hash)
    values (1, encode(digest(v_segredo, 'sha256'), 'hex'));
    raise notice 'SEGREDO DO SITE (copiar agora, so aparece uma vez): %', v_segredo;
  else
    raise notice 'Segredo do site ja existe (nao foi trocado).';
  end if;
end $$;

create or replace function public.lia_site_confere(p_segredo text)
returns boolean
language sql stable security definer
set search_path = public
as $$
  select exists (
    select 1 from public.site_config_segredo
    where id = 1
      and segredo_hash = encode(digest(coalesce(p_segredo,''), 'sha256'), 'hex')
  )
$$;
revoke all on function public.lia_site_confere(text) from anon, authenticated;

-- 2) CONFERIR LIA ID (publico, so nome/foto — igual a busca do app)
create or replace function public.lia_site_buscar_cliente(p_lia_id text)
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
declare v jsonb;
begin
  select jsonb_build_object(
      'lia_id', to_jsonb(p)->>'lia_id',
      'nome', coalesce(p.display_name, p.username, 'Usuario Lia Live'),
      'avatar_url', coalesce(to_jsonb(p)->>'avatar_url', ''))
    into v
  from public.profiles p
  where to_jsonb(p)->>'lia_id' = trim(coalesce(p_lia_id,''))
  limit 1;
  if v is null then
    return jsonb_build_object('ok', false, 'erro', 'Lia ID nao encontrado');
  end if;
  return jsonb_build_object('ok', true, 'cliente', v);
end $$;

-- 3) CREDITAR MOEDAS NO SALDO DO APP (uma vez por pedido)
create or replace function public.lia_site_creditar(
  p_segredo text, p_pedido_ref text, p_lia_id text,
  p_coins bigint, p_valor_centavos bigint)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
declare v_cliente uuid; v_saldo bigint;
begin
  if not public.lia_site_confere(p_segredo) then
    return jsonb_build_object('ok', false, 'erro', 'Segredo invalido');
  end if;
  if p_coins is null or p_coins <= 0 or p_coins > 10000000 then
    return jsonb_build_object('ok', false, 'erro', 'Quantidade invalida');
  end if;
  select p.id into v_cliente from public.profiles p
  where to_jsonb(p)->>'lia_id' = trim(coalesce(p_lia_id,''))
  limit 1;
  if v_cliente is null then
    return jsonb_build_object('ok', false, 'erro', 'Cliente nao encontrado pelo Lia ID');
  end if;
  -- idempotencia: mesmo pedido nunca credita duas vezes
  insert into public.site_vendas_ledger(pedido_ref, cliente_id, lia_id, coins, valor_centavos)
  values (p_pedido_ref, v_cliente, trim(p_lia_id), p_coins, coalesce(p_valor_centavos,0))
  on conflict (pedido_ref) do nothing;
  if not found then
    select coins into v_saldo from public.profiles where id = v_cliente;
    return jsonb_build_object('ok', true, 'ja_creditado', true, 'saldo', v_saldo);
  end if;
  update public.profiles set coins = coins + p_coins
  where id = v_cliente
  returning coins into v_saldo;
  return jsonb_build_object('ok', true, 'ja_creditado', false, 'saldo', v_saldo);
end $$;

-- 4) ADMIN PHP: REVENDEDORES E SAQUES (mesmas tabelas do app)
create or replace function public.lia_site_revenda_estado(p_segredo text)
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
begin
  if not public.lia_site_confere(p_segredo) then
    return jsonb_build_object('ok', false, 'erro', 'Segredo invalido');
  end if;
  return jsonb_build_object('ok', true,
    'revendedores', coalesce((
      select jsonb_agg(jsonb_build_object(
          'user_id', r.user_id, 'status', r.status,
          'bloqueado', r.bloqueado, 'nivel', r.nivel,
          'estoque_coins', r.estoque_coins,
          'lucro_centavos', r.lucro_centavos,
          'nome', coalesce(pr.display_name, pr.username, 'Revendedor'),
          'lia_id', to_jsonb(pr)->>'lia_id')
        order by (r.status = 'pendente') desc, r.criado_em desc)
      from public.revenda_revendedores r
      left join public.profiles pr on pr.id = r.user_id
    ), '[]'::jsonb),
    'saques', coalesce((
      select jsonb_agg(jsonb_build_object(
          'id', s.id, 'valor_centavos', s.valor_centavos,
          'chave_pix', s.chave_pix,
          'nome', coalesce(pr.display_name, pr.username, 'Revendedor'),
          'lia_id', to_jsonb(pr)->>'lia_id')
        order by s.criado_em)
      from public.revenda_saques s
      left join public.profiles pr on pr.id = s.revendedor_id
      where s.status = 'solicitado'
    ), '[]'::jsonb));
end $$;

create or replace function public.lia_site_revenda_acao(
  p_segredo text, p_acao text, p_user_id uuid, p_id uuid)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
declare v_saque public.revenda_saques%rowtype;
begin
  if not public.lia_site_confere(p_segredo) then
    return jsonb_build_object('ok', false, 'erro', 'Segredo invalido');
  end if;
  if p_acao = 'liberar' then
    update public.revenda_revendedores
    set status = 'ativo', bloqueado = false, atualizado_em = now()
    where user_id = p_user_id;
  elsif p_acao = 'bloquear' then
    update public.revenda_revendedores
    set bloqueado = true, atualizado_em = now()
    where user_id = p_user_id;
  elsif p_acao = 'desbloquear' then
    update public.revenda_revendedores
    set bloqueado = false, atualizado_em = now()
    where user_id = p_user_id;
  elsif p_acao = 'excluir' then
    delete from public.revenda_revendedores where user_id = p_user_id;
  elsif p_acao in ('saque_pago','saque_recusar') then
    select * into v_saque from public.revenda_saques
    where id = p_id and status = 'solicitado' for update;
    if not found then
      return jsonb_build_object('ok', false, 'erro', 'Saque nao esta aguardando');
    end if;
    if p_acao = 'saque_pago' then
      update public.revenda_saques
      set status = 'pago', resolvido_em = now() where id = p_id;
    else
      update public.revenda_saques
      set status = 'recusado', resolvido_em = now() where id = p_id;
      -- recusar devolve o lucro ao revendedor
      update public.revenda_revendedores
      set lucro_centavos = lucro_centavos + v_saque.valor_centavos,
          atualizado_em = now()
      where user_id = v_saque.revendedor_id;
    end if;
  else
    return jsonb_build_object('ok', false, 'erro', 'Acao invalida');
  end if;
  return jsonb_build_object('ok', true);
end $$;

grant execute on function public.lia_site_buscar_cliente(text) to anon, authenticated;
grant execute on function public.lia_site_creditar(text, text, text, bigint, bigint) to anon, authenticated;
grant execute on function public.lia_site_revenda_estado(text) to anon, authenticated;
grant execute on function public.lia_site_revenda_acao(text, text, uuid, uuid) to anon, authenticated;

-- Conferencia final
select 'site_php_pronto' as resultado,
       (select count(*) from public.site_config_segredo) as segredo_criado;
