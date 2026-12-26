-- =====================================================================
-- Lia Live -- HONGBAO igual a previa v3 aprovada
-- (usuario 3.23.141 / Admin 3.10.101)
-- PREPARADO, NAO EXECUTADO. Executar so com autorizacao do Marcio
-- ("Pode rodar o SQL"), no SQL Editor do Supabase (projeto LiaLive),
-- DEPOIS de conferir a secao 0. Nao rerodar sem conferir o estado.
--
-- Pedido do Marcio (2026-12-25 23:34, previa v3 aprovada
-- 2026-12-26 00:19): Hongbao igual ao video de referencia, mesmo
-- tamanho, tudo controlado no Administrativo.
--
-- O que este SQL cria (idempotente, nao debita/credita ao rodar):
--  * slug hongbao_config (padrao da previa; nao sobrescreve Admin)
--  * tabelas lia_hongbaos, lia_hongbao_participantes,
--    lia_hongbao_ganhadores (RLS ligada, sem acesso direto)
--  * RPC lia_hongbao_criar: debita o valor da carteira do
--    remetente e guarda no envelope, na mesma transacao;
--    avisa no chat da sala (marcador interno no fim, o app
--    esconde) e, com aviso geral, grava o slug hongbao_aviso.
--  * RPC lia_hongbao_estado: envelope ativo da sala + ganhadores.
--  * RPC lia_hongbao_participar: registra participacao e confere
--    o requisito (seguir o host / seguir o remetente).
--  * RPC lia_hongbao_abrir: depois do tempo, entrega UMA parte
--    da divisao (sorteada ou igual, conforme Admin) e credita
--    na carteira de quem abriu, na mesma transacao. Uma parte
--    por pessoa; envelope vencido sem pegar devolve o resto
--    pro remetente (na proxima leitura/criacao na sala).
-- Sem este SQL: o app mostra o Hongbao na aba Interacao e o
-- Admin salva a config, mas enviar avisa que precisa ativar no
-- servidor e NADA e debitado nem ganho inventado.
-- =====================================================================
-- 0) CONFERIR ANTES DE EXECUTAR (rodar e comparar)
-- =====================================================================
-- 0.1 Tabelas/colunas esperadas:
--   select to_regclass('public.profiles'),
--          to_regclass('public.rooms'),
--          to_regclass('public.follows'),
--          to_regclass('public.announcements'),
--          to_regclass('public.chat_messages');
-- 0.2 Slug ja existe? (se o Admin novo ja salvou, nao sobrescreve)
--   select slug, body, active from public.announcements
--   where slug = 'hongbao_config';
-- =====================================================================

begin;

do $$
begin
    if to_regclass('public.profiles') is null
       or to_regclass('public.announcements') is null then
        raise exception 'profiles/announcements nao existem. '
            'Confira a secao 0 antes. Nada foi alterado.';
    end if;
end $$;

-- ---------------------------------------------------------------------
-- 1) Config padrao da previa (Admin controla depois, sem nova versao)
-- ---------------------------------------------------------------------
insert into public.announcements (slug, title, body, active)
values (
    'hongbao_config',
    'Hongbao Lia Live',
    '{"version":1,"enabled":true,'
        || '"coins_values":[1000,5000,10000,50000],'
        || '"gift_packages":[1000,5000,20000,100000],'
        || '"quantities":[5,10,20,50,100],'
        || '"times_sec":[10,30,60,180],'
        || '"requirement":"sem","aviso_geral":false,'
        || '"divisao":"sorteada"}',
    true
)
on conflict (slug) do nothing;

-- ---------------------------------------------------------------------
-- 2) Tabelas
-- ---------------------------------------------------------------------
create table if not exists public.lia_hongbaos (
    id uuid primary key default gen_random_uuid(),
    room_id uuid not null,
    sender_id uuid not null,
    sender_name text not null default '',
    valor bigint not null check (valor > 0),
    quantia integer not null check (quantia > 0),
    requisito text not null default 'sem'
        check (requisito in ('sem', 'seguir_host', 'me_seguir')),
    aviso_geral boolean not null default false,
    modo text not null default 'coins',
    divisao text not null default 'sorteada',
    partes jsonb not null default '[]'::jsonb,
    partes_entregues integer not null default 0,
    abre_em timestamptz not null,
    expira_em timestamptz not null,
    status text not null default 'ativo'
        check (status in ('ativo', 'encerrado', 'devolvido')),
    created_at timestamptz not null default now()
);
create index if not exists lia_hongbaos_room_idx
    on public.lia_hongbaos (room_id, status, created_at desc);

create table if not exists public.lia_hongbao_participantes (
    hongbao_id uuid not null references public.lia_hongbaos(id),
    user_id uuid not null,
    created_at timestamptz not null default now(),
    primary key (hongbao_id, user_id)
);

create table if not exists public.lia_hongbao_ganhadores (
    hongbao_id uuid not null references public.lia_hongbaos(id),
    user_id uuid not null,
    nome text not null default '',
    valor bigint not null check (valor > 0),
    created_at timestamptz not null default now(),
    primary key (hongbao_id, user_id)
);

alter table public.lia_hongbaos enable row level security;
alter table public.lia_hongbao_participantes enable row level security;
alter table public.lia_hongbao_ganhadores enable row level security;
revoke all on public.lia_hongbaos from public, anon, authenticated;
revoke all on public.lia_hongbao_participantes
    from public, anon, authenticated;
revoke all on public.lia_hongbao_ganhadores
    from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 3) Helpers internos
-- ---------------------------------------------------------------------
create or replace function public.lia_hongbao_json(
    p_h public.lia_hongbaos)
returns jsonb
language sql
stable
set search_path = public
as $$
    select jsonb_build_object(
        'id', p_h.id,
        'room_id', p_h.room_id,
        'sender_id', p_h.sender_id,
        'sender_name', p_h.sender_name,
        'valor', p_h.valor,
        'quantia', p_h.quantia,
        'requisito', p_h.requisito,
        'aviso_geral', p_h.aviso_geral,
        'modo', p_h.modo,
        'partes_entregues', p_h.partes_entregues,
        'abre_em_epoch_ms',
            floor(extract(epoch from p_h.abre_em) * 1000)::bigint,
        'restam_seg', greatest(0,
            ceil(extract(epoch from (p_h.abre_em - now())))::bigint),
        'status', p_h.status);
$$;

-- Devolve o resto de envelope vencido pro remetente (uma vez).
create or replace function public.lia_hongbao_devolver_vencidos(
    p_room_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
    v_h public.lia_hongbaos%rowtype;
    v_resto bigint;
    i integer;
begin
    for v_h in
        select * from public.lia_hongbaos
         where room_id = p_room_id
           and status = 'ativo'
           and expira_em < now()
         for update
    loop
        v_resto := 0;
        for i in (v_h.partes_entregues + 1)
                .. jsonb_array_length(v_h.partes) loop
            v_resto := v_resto
                + coalesce((v_h.partes ->> (i - 1))::bigint, 0);
        end loop;
        if v_resto > 0 then
            perform set_config('app.internal_update', 'on', true);
            update public.profiles
               set coins = coalesce(coins, 0) + v_resto
             where id = v_h.sender_id;
        end if;
        update public.lia_hongbaos
           set status = 'devolvido'
         where id = v_h.id;
    end loop;
end;
$$;
revoke all on function public.lia_hongbao_devolver_vencidos(uuid)
    from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 4) Criar: debita e guarda no envelope (mesma transacao)
-- ---------------------------------------------------------------------
create or replace function public.lia_hongbao_criar(
    p_room_id uuid,
    p_valor bigint,
    p_quantia integer,
    p_tempo_seg integer,
    p_requisito text default 'sem',
    p_aviso_geral boolean default false,
    p_modo text default 'coins')
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
    v_sender uuid := auth.uid();
    v_cfg jsonb := '{}'::jsonb;
    v_body text;
    v_nome text := '';
    v_saldo bigint;
    v_partes jsonb := '[]'::jsonb;
    v_resto bigint;
    v_parte bigint;
    v_divisao text := 'sorteada';
    v_h public.lia_hongbaos%rowtype;
    i integer;
begin
    if v_sender is null then
        raise exception 'Sessão expirada. Entre novamente.';
    end if;
    if p_room_id is null or p_valor is null or p_valor <= 0
       or p_quantia is null or p_quantia < 1 or p_quantia > 1000
       or p_tempo_seg is null or p_tempo_seg < 1
       or p_tempo_seg > 86400 then
        raise exception 'Hongbao inválido.';
    end if;
    if coalesce(p_requisito, 'sem')
            not in ('sem', 'seguir_host', 'me_seguir') then
        raise exception 'Requisito inválido.';
    end if;

    select body into v_body
      from public.announcements
     where slug = 'hongbao_config' and active = true
     limit 1;
    if v_body is not null and btrim(v_body) <> '' then
        begin
            v_cfg := v_body::jsonb;
        exception when others then
            v_cfg := '{}'::jsonb;
        end;
    end if;
    if jsonb_typeof(v_cfg) = 'object'
       and coalesce((v_cfg ->> 'enabled')::boolean, true) = false then
        raise exception 'Hongbao desativado pelo administrador.';
    end if;
    if jsonb_typeof(v_cfg) = 'object'
       and coalesce(v_cfg ->> 'divisao', '') in ('sorteada', 'igual') then
        v_divisao := v_cfg ->> 'divisao';
    end if;

    perform public.lia_hongbao_devolver_vencidos(p_room_id);

    select coalesce(display_name, username, '') into v_nome
      from public.profiles where id = v_sender;

    -- Divisao: quantia partes somando exatamente o valor.
    v_resto := p_valor;
    for i in 1 .. p_quantia loop
        if i = p_quantia then
            v_parte := v_resto;
        elsif v_divisao = 'igual' then
            v_parte := greatest(1, p_valor / p_quantia);
            if v_parte > v_resto - (p_quantia - i) then
                v_parte := greatest(1, v_resto - (p_quantia - i));
            end if;
        else
            -- sorteada: media do resto, entre 1 e o que sobra
            -- guardando 1 pra cada parte seguinte.
            v_parte := greatest(1, least(
                v_resto - (p_quantia - i),
                floor(random() * 2 * (v_resto::numeric
                    / (p_quantia - i + 1)))::bigint + 1));
        end if;
        v_partes := v_partes || to_jsonb(v_parte);
        v_resto := v_resto - v_parte;
    end loop;

    -- Debito atomico: so debita se tiver saldo.
    perform set_config('app.internal_update', 'on', true);
    update public.profiles
       set coins = coalesce(coins, 0) - p_valor
     where id = v_sender
       and coalesce(coins, 0) >= p_valor
     returning coins into v_saldo;
    if v_saldo is null then
        raise exception 'Saldo insuficiente para esse Hongbao.';
    end if;

    insert into public.lia_hongbaos (
        room_id, sender_id, sender_name, valor, quantia,
        requisito, aviso_geral, modo, divisao, partes,
        abre_em, expira_em)
    values (
        p_room_id, v_sender, v_nome, p_valor, p_quantia,
        coalesce(p_requisito, 'sem'),
        coalesce(p_aviso_geral, false),
        coalesce(p_modo, 'coins'), v_divisao, v_partes,
        now() + make_interval(secs => p_tempo_seg),
        now() + make_interval(secs => p_tempo_seg) + interval '10 minutes')
    returning * into v_h;

    -- Aviso no chat da sala (marcador interno escondido pelo app).
    begin
        insert into public.chat_messages (room_id, user_id, body)
        values (p_room_id, v_sender,
            '🧧 ' || v_nome || ' enviou um Hongbao! '
            || 'Toque no envelope para participar [[lia-hongbao:'
            || v_h.id::text || ']]');
    exception when others then
        null; -- chat e aviso; o envelope ja existe
    end;

    if coalesce(p_aviso_geral, false) then
        insert into public.announcements (slug, title, body, active)
        values ('hongbao_aviso', 'Hongbao Lia Live',
            jsonb_build_object(
                'hongbao_id', v_h.id,
                'room_id', p_room_id,
                'sender_name', v_nome,
                'valor', p_valor,
                'abre_em_epoch_ms',
                    floor(extract(epoch from v_h.abre_em)
                        * 1000)::bigint)::text,
            true)
        on conflict (slug) do update
            set body = excluded.body, active = true;
    end if;

    return jsonb_build_object(
        'ok', true,
        'sender_balance', v_saldo,
        'hongbao', public.lia_hongbao_json(v_h));
end;
$$;
revoke all on function public.lia_hongbao_criar(
    uuid, bigint, integer, integer, text, boolean, text)
    from public, anon;
grant execute on function public.lia_hongbao_criar(
    uuid, bigint, integer, integer, text, boolean, text)
    to authenticated;

-- ---------------------------------------------------------------------
-- 5) Estado da sala
-- ---------------------------------------------------------------------
create or replace function public.lia_hongbao_estado(
    p_room_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
    v_h public.lia_hongbaos%rowtype;
    v_ganhadores jsonb;
begin
    if auth.uid() is null then
        raise exception 'Sessão expirada. Entre novamente.';
    end if;
    perform public.lia_hongbao_devolver_vencidos(p_room_id);
    select * into v_h
      from public.lia_hongbaos
     where room_id = p_room_id
       and status = 'ativo'
     order by created_at desc
     limit 1;
    if not found then
        return jsonb_build_object('hongbao', null);
    end if;
    select coalesce(jsonb_agg(jsonb_build_object(
               'nome', nome, 'valor', valor)
               order by created_at), '[]'::jsonb)
      into v_ganhadores
      from public.lia_hongbao_ganhadores
     where hongbao_id = v_h.id;
    return jsonb_build_object(
        'hongbao', public.lia_hongbao_json(v_h),
        'ganhadores', v_ganhadores);
end;
$$;
revoke all on function public.lia_hongbao_estado(uuid)
    from public, anon;
grant execute on function public.lia_hongbao_estado(uuid)
    to authenticated;

-- ---------------------------------------------------------------------
-- 6) Participar (confere requisito)
-- ---------------------------------------------------------------------
create or replace function public.lia_hongbao_participar(
    p_hongbao_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
    v_user uuid := auth.uid();
    v_h public.lia_hongbaos%rowtype;
    v_host uuid;
begin
    if v_user is null then
        raise exception 'Sessão expirada. Entre novamente.';
    end if;
    select * into v_h from public.lia_hongbaos
     where id = p_hongbao_id and status = 'ativo';
    if not found then
        raise exception 'Esse Hongbao já acabou.';
    end if;
    if v_user <> v_h.sender_id then
        if v_h.requisito = 'seguir_host' then
            select host_id into v_host
              from public.rooms where id = v_h.room_id;
            if v_host is not null and v_host <> v_user
               and not exists (
                   select 1 from public.follows
                    where follower_id = v_user
                      and following_id = v_host) then
                raise exception
                    'Siga o host para participar do Hongbao.';
            end if;
        elsif v_h.requisito = 'me_seguir' then
            if not exists (
                select 1 from public.follows
                 where follower_id = v_user
                   and following_id = v_h.sender_id) then
                raise exception
                    'Siga quem enviou para participar do Hongbao.';
            end if;
        end if;
    end if;
    insert into public.lia_hongbao_participantes
        (hongbao_id, user_id)
    values (p_hongbao_id, v_user)
    on conflict do nothing;
    return jsonb_build_object('ok', true);
end;
$$;
revoke all on function public.lia_hongbao_participar(uuid)
    from public, anon;
grant execute on function public.lia_hongbao_participar(uuid)
    to authenticated;

-- ---------------------------------------------------------------------
-- 7) Abrir: uma parte por pessoa, credito na mesma transacao
-- ---------------------------------------------------------------------
create or replace function public.lia_hongbao_abrir(
    p_hongbao_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
    v_user uuid := auth.uid();
    v_h public.lia_hongbaos%rowtype;
    v_ganho bigint := 0;
    v_saldo bigint;
    v_nome text := '';
    v_ganhadores jsonb;
    v_ja bigint;
begin
    if v_user is null then
        raise exception 'Sessão expirada. Entre novamente.';
    end if;
    -- Requisito vale tambem na abertura.
    perform public.lia_hongbao_participar(p_hongbao_id);

    select * into v_h from public.lia_hongbaos
     where id = p_hongbao_id
     for update;
    if not found or v_h.status <> 'ativo' then
        raise exception 'Esse Hongbao já acabou.';
    end if;
    if now() < v_h.abre_em then
        raise exception 'O Hongbao ainda não abriu.';
    end if;

    select valor into v_ja
      from public.lia_hongbao_ganhadores
     where hongbao_id = p_hongbao_id and user_id = v_user;
    if v_ja is not null then
        select coins into v_saldo
          from public.profiles where id = v_user;
        select coalesce(jsonb_agg(jsonb_build_object(
                   'nome', nome, 'valor', valor)
                   order by created_at), '[]'::jsonb)
          into v_ganhadores
          from public.lia_hongbao_ganhadores
         where hongbao_id = p_hongbao_id;
        return jsonb_build_object(
            'ok', true, 'ganho', v_ja, 'ja_abriu', true,
            'sender_balance', v_saldo,
            'ganhadores', v_ganhadores);
    end if;

    if v_h.partes_entregues >= jsonb_array_length(v_h.partes) then
        update public.lia_hongbaos set status = 'encerrado'
         where id = p_hongbao_id;
        raise exception 'Os envelopes já acabaram.';
    end if;

    v_ganho := coalesce(
        (v_h.partes ->> v_h.partes_entregues)::bigint, 0);
    select coalesce(display_name, username, '') into v_nome
      from public.profiles where id = v_user;

    perform set_config('app.internal_update', 'on', true);
    update public.profiles
       set coins = coalesce(coins, 0) + v_ganho
     where id = v_user
     returning coins into v_saldo;

    insert into public.lia_hongbao_ganhadores
        (hongbao_id, user_id, nome, valor)
    values (p_hongbao_id, v_user, v_nome, v_ganho);

    update public.lia_hongbaos
       set partes_entregues = partes_entregues + 1,
           status = case
               when partes_entregues + 1
                        >= jsonb_array_length(partes)
                   then 'encerrado' else 'ativo' end
     where id = p_hongbao_id;

    select coalesce(jsonb_agg(jsonb_build_object(
               'nome', nome, 'valor', valor)
               order by created_at), '[]'::jsonb)
      into v_ganhadores
      from public.lia_hongbao_ganhadores
     where hongbao_id = p_hongbao_id;

    return jsonb_build_object(
        'ok', true, 'ganho', v_ganho, 'ja_abriu', false,
        'sender_balance', v_saldo,
        'ganhadores', v_ganhadores);
end;
$$;
revoke all on function public.lia_hongbao_abrir(uuid)
    from public, anon;
grant execute on function public.lia_hongbao_abrir(uuid)
    to authenticated;

commit;

-- =====================================================================
-- 4) VERIFICACAO POS-EXECUCAO (rodar e conferir)
-- =====================================================================
--   select slug, body, active from public.announcements
--   where slug = 'hongbao_config';
--   select proname from pg_proc p
--   join pg_namespace n on n.oid = p.pronamespace
--   where n.nspname = 'public' and proname like 'lia_hongbao%';
--   -- esperado: criar, estado, participar, abrir (+ helpers)
--   -- Teste: enviar Hongbao 1000/5/10s numa sala, outra conta
--   -- toca no envelope, espera abrir e confere o credito na
--   -- carteira; repetir nao credita de novo.
-- =====================================================================
