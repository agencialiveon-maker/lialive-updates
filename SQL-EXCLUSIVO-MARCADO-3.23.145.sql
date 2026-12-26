-- =====================================================================
-- Lia Live — exclusivo jogado pra outra pessoa contabiliza nos
-- cristais DELA normalmente (3.23.145, pedido do Marcio em
-- 2026-12-26 02:08).
--
-- PREPARADO, NAO EXECUTADO. Executar so com autorizacao expressa
-- do Marcio ("Pode rodar o SQL"), conferindo a secao 0 antes.
-- Sem este SQL, o app 3.23.145 cai sozinho no send_gift atual
-- (erro de funcao inexistente e antes de qualquer debito, sem
-- cobrar dobrado) e o exclusivo continua creditando so o host.
--
-- Problema de hoje: o exclusivo vai pelo send_gift sem
-- destinatarios; o servidor trata o host da sala como recebedor
-- e credita 70% em profiles.diamonds pra ele, mesmo marcando
-- outra pessoa no "Para:".
--
-- O que este SQL faz:
--  * Cria public.lia_send_exclusivo_marcado(room, gift, quantity,
--    recipient_ids uuid[], pk_battle_id, pk_side,
--    idempotency_key), chamado pelo app 3.23.145 so para
--    presente exclusivo com marcado.
--  * Debita UMA vez de quem jogou: preco x quantidade x nº de
--    marcados (mesma conta da caixa hoje), com trava de saldo.
--  * Para CADA marcado, grava uma linha em gift_transactions
--    com receiver_id = a pessoa marcada (total = preco x qtd).
--    O trigger ja executado das Tarefas do Host
--    (lia_host_task_conta_presente, SQL 3.23.87) credita entao
--    o percentual do exclusivo (exclusive_pct, hoje 70%) em
--    profiles.diamonds DA PESSOA MARCADA e soma nos cristais
--    de exclusivo do dia dela — igualzinho a quando o host
--    recebe. A funcao tambem chama conta_presente com a mesma
--    chave da transacao como garantia (delta zero se o trigger
--    ja creditou: nao paga dobrado).
--  * O host NAO recebe pela parte dos outros: so recebe a parte
--    dele se ele tambem estiver marcado.
--  * Idempotencia: mesma p_idempotency_key devolve o resultado
--    gravado, sem debitar/creditar de novo.
--  * Nao usa send_gift_recipients de proposito: aquele credita
--    ~100% pra cada marcado E o host ainda levaria 70% do
--    total pelo caminho legado (credito dobrado).
--
-- Limites honestos:
--  * Placar PK: o caminho legado atualizava o placar dentro do
--    send_gift; aqui a transacao por marcado fica gravada
--    (receiver/pontos), mas se o placar PK nao ler
--    gift_transactions, ele pode nao somar o exclusivo marcado
--    em sala PK. Conferir no aparelho depois de executar.
--  * gift_transactions: a insercao usa so as colunas que
--    existirem (sender_id/receiver_id/room_id/gift_id/quantity/
--    unit_price_coins/total_coins/points_awarded/multiplier).
--    unit_price_coins e NOT NULL sem default no banco real
--    (conferido em 2026-12-26: sem ela o SQL nao rodava) e
--    entra com o preco unitario do presente. Se houver outra
--    coluna NOT NULL sem default, a transacao inteira volta
--    atras (nada debita) e o erro aparece no app — conferir a
--    secao 0.2 antes de executar.
-- =====================================================================
-- 0) CONFERIR ANTES DE EXECUTAR (rodar separado, so leitura)
-- =====================================================================
-- 0.1 conta_presente e config existem (SQL 3.23.83/87 executados):
--   select to_regprocedure(
--     'public.lia_host_task_conta_presente(jsonb)') as conta,
--          to_regprocedure(
--     'public.lia_host_task_config()') as config;
--   -- esperado: os dois preenchidos (nao nulos)
--
-- 0.2 Colunas de gift_transactions (NOT NULL sem default alem
--     das usadas aqui = ajustar antes de executar; ja conferido:
--     unit_price_coins e NOT NULL sem default e esta incluida):
--   select column_name, data_type, is_nullable, column_default
--   from information_schema.columns
--   where table_schema = 'public'
--     and table_name = 'gift_transactions'
--   order by ordinal_position;
--
-- 0.3 Colunas basicas usadas:
--   select table_name, column_name
--   from information_schema.columns
--   where table_schema = 'public'
--     and ((table_name = 'profiles'
--           and column_name in ('id', 'coins', 'diamonds'))
--       or (table_name = 'gifts'
--           and column_name in ('id', 'price_coins', 'category',
--                               'points'))
--       or (table_name = 'rooms'
--           and column_name in ('id', 'host_id')))
--   order by table_name, column_name;
-- =====================================================================

begin;

-- Trava de pre-condicao: sem conta_presente/config, nao cria
-- nada (o app continua no caminho atual, sem debito errado).
do $$
begin
    if to_regprocedure(
           'public.lia_host_task_conta_presente(jsonb)') is null
       or to_regprocedure(
           'public.lia_host_task_config()') is null then
        raise exception
          'Falta lia_host_task_conta_presente/config (SQL '
          '3.23.83/87). Nao executar este SQL antes.';
    end if;
end $$;

-- ---------------------------------------------------------------------
-- 1) Log de idempotencia do exclusivo marcado
-- ---------------------------------------------------------------------
create table if not exists public.lia_exclusivo_marcado_log (
    idempotency_key text primary key,
    sender_id       uuid not null,
    room_id         uuid,
    gift_id         uuid,
    quantity        integer not null,
    recipients      integer not null,
    total_coins     bigint not null,
    result          jsonb not null,
    created_at      timestamptz not null default now()
);
alter table public.lia_exclusivo_marcado_log
    enable row level security;
-- Sem policies: so a funcao security definer escreve.

-- ---------------------------------------------------------------------
-- 2) lia_send_exclusivo_marcado
-- ---------------------------------------------------------------------
create or replace function public.lia_send_exclusivo_marcado(
    p_room_id uuid,
    p_gift_id uuid,
    p_quantity integer,
    p_recipient_ids uuid[],
    p_pk_battle_id uuid default null,
    p_pk_side text default null,
    p_idempotency_key text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
    v_sender uuid := auth.uid();
    v_recipients uuid[];
    v_count integer;
    v_price bigint := 0;
    v_points bigint := 0;
    v_category text := '';
    v_total bigint := 0;
    v_each bigint := 0;
    v_balance bigint;
    v_key text := nullif(trim(coalesce(p_idempotency_key, '')), '');
    v_old jsonb;
    v_cfg jsonb;
    v_pct numeric := 70;
    v_crystals_each bigint := 0;
    v_cols text[];
    v_vals text[];
    v_sql text;
    v_tx_id uuid;
    v_result jsonb;
    r uuid;
    v_col text;
begin
    if v_sender is null then
        raise exception
          'Sessão expirada. Entre novamente para enviar o presente.';
    end if;
    if p_quantity is null or p_quantity < 1 or p_quantity > 100000 then
        raise exception 'Quantidade de presentes inválida.';
    end if;

    select coalesce(array_agg(distinct x), '{}'::uuid[])
      into v_recipients
      from unnest(coalesce(p_recipient_ids, '{}'::uuid[])) as x
     where x is not null;
    v_count := coalesce(array_length(v_recipients, 1), 0);
    if v_count < 1 then
        raise exception 'Selecione pelo menos uma pessoa no Para:.';
    end if;
    if v_count > 200 then
        raise exception 'Muitos destinatários marcados (máx. 200).';
    end if;
    if p_quantity::bigint * v_count > 100000 then
        raise exception 'Quantidade total de presentes inválida.';
    end if;

    -- Idempotencia: mesma chave = mesmo resultado, sem cobrar
    -- nem creditar de novo.
    if v_key is not null then
        perform pg_advisory_xact_lock(
            hashtextextended('lia_exclusivo_marcado:' || v_key, 0));
        select result into v_old
          from public.lia_exclusivo_marcado_log
         where idempotency_key = v_key;
        if v_old is not null then
            return v_old;
        end if;
    end if;

    -- Presente tem que ser exclusivo (categoria), com preco.
    select coalesce(price_coins, 0),
           coalesce(nullif(points, 0), price_coins, 0),
           lower(coalesce(category, ''))
      into v_price, v_points, v_category
      from public.gifts
     where id = p_gift_id;
    if not found or v_price <= 0 then
        raise exception 'Presente exclusivo não encontrado.';
    end if;
    if v_category not like '%exclusiv%' then
        raise exception 'Este presente não é exclusivo.';
    end if;

    -- Sala e marcados existem de verdade.
    if p_room_id is not null and not exists (
        select 1 from public.rooms where id = p_room_id) then
        raise exception 'Sala não encontrada.';
    end if;
    if (select count(*) from public.profiles
         where id = any (v_recipients)) <> v_count then
        raise exception 'Pessoa marcada não encontrada.';
    end if;

    v_each := v_price * p_quantity;
    v_total := v_each * v_count;

    -- Debito unico, com trava de saldo (nada debita se faltar).
    update public.profiles
       set coins = coalesce(coins, 0) - v_total
     where id = v_sender
       and coalesce(coins, 0) >= v_total
    returning coins into v_balance;
    if v_balance is null then
        raise exception 'Moedas insuficientes para este envio.';
    end if;

    v_cfg := public.lia_host_task_config();
    v_pct := coalesce((v_cfg ->> 'exclusive_pct')::numeric, 70);
    v_crystals_each := floor(v_each * v_pct / 100)::bigint;

    -- Colunas de gift_transactions que existem de verdade.
    select array_agg(column_name order by ordinal_position)
      into v_cols
      from information_schema.columns
     where table_schema = 'public'
       and table_name = 'gift_transactions'
       and column_name in ('sender_id', 'receiver_id', 'room_id',
                           'gift_id', 'quantity', 'unit_price_coins',
                           'total_coins', 'points_awarded',
                           'multiplier');
    if v_cols is null
       or not ('receiver_id' = any (v_cols))
       or not ('gift_id' = any (v_cols)) then
        raise exception
          'gift_transactions sem receiver_id/gift_id: conferir '
          'a secao 0.2 antes de executar.';
    end if;

    foreach r in array v_recipients loop
        -- Valores na MESMA ordem de v_cols (ordinal_position),
        -- incluindo unit_price_coins (NOT NULL sem default).
        v_vals := array[]::text[];
        foreach v_col in array v_cols loop
            v_vals := v_vals || case v_col
                when 'sender_id' then
                    quote_literal(v_sender::text) || '::uuid'
                when 'receiver_id' then
                    quote_literal(r::text) || '::uuid'
                when 'room_id' then case when p_room_id is null
                    then 'null'
                    else quote_literal(p_room_id::text) || '::uuid'
                    end
                when 'gift_id' then
                    quote_literal(p_gift_id::text) || '::uuid'
                when 'quantity' then p_quantity::text
                when 'unit_price_coins' then v_price::text
                when 'total_coins' then v_each::text
                when 'points_awarded' then
                    (v_points * p_quantity)::text
                when 'multiplier' then '1'
                else 'null'
            end;
        end loop;

        -- receiver_id = pessoa marcada: o trigger das Tarefas
        -- do Host credita os cristais (70%) pra ELA.
        v_sql := 'insert into public.gift_transactions ('
                 || array_to_string(v_cols, ', ')
                 || ') values ('
                 || array_to_string(v_vals, ', ')
                 || ') returning id';
        execute v_sql into v_tx_id;

        -- Garantia com a MESMA chave da transacao: se o trigger
        -- ja creditou, o delta e zero (sem pagar dobrado); se
        -- o trigger nao existir/nao rodar, credita aqui.
        perform public.lia_host_task_conta_presente(
            jsonb_build_object(
                'id', v_tx_id::text,
                'receiver_id', r,
                'gift_id', p_gift_id,
                'total_coins', v_each,
                'quantity', p_quantity,
                'created_at', now()));
    end loop;

    v_result := jsonb_build_object(
        'sender_balance', v_balance,
        'total_coins', v_total,
        'points_awarded', v_points * p_quantity * v_count,
        'multiplier', 1,
        'recipients_count', v_count,
        'recipients_credited', v_count,
        'crystals_per_recipient', v_crystals_each,
        'exclusive_pct', v_pct);

    if v_key is not null then
        insert into public.lia_exclusivo_marcado_log
            (idempotency_key, sender_id, room_id, gift_id,
             quantity, recipients, total_coins, result)
        values (v_key, v_sender, p_room_id, p_gift_id,
                p_quantity, v_count, v_total, v_result)
        on conflict (idempotency_key) do nothing;
    end if;

    return v_result;
end;
$$;

revoke all on function public.lia_send_exclusivo_marcado(
    uuid, uuid, integer, uuid[], uuid, text, text)
    from public, anon;
grant execute on function public.lia_send_exclusivo_marcado(
    uuid, uuid, integer, uuid[], uuid, text, text)
    to authenticated;

commit;

-- =====================================================================
-- 3) VERIFICACAO POS-EXECUCAO (rodar e conferir)
-- =====================================================================
--   select proname, pg_get_function_arguments(oid)
--   from pg_proc p join pg_namespace n on n.oid = p.pronamespace
--   where n.nspname = 'public'
--     and proname = 'lia_send_exclusivo_marcado';
--   -- esperado: 1 linha, 7 args (uuid, uuid, integer, uuid[],
--   --           uuid, text, text)
--
--   -- Depois de jogar um exclusivo pra outra pessoa pelo app
--   -- 3.23.145 (anotar cristais dela e do host antes/depois):
--   select sender_id, recipients, total_coins, result, created_at
--   from public.lia_exclusivo_marcado_log
--   order by created_at desc limit 5;
--   -- esperado: 1 linha; cristais da marcada sobem
--   -- floor(preco x qtd x 70%); host nao sobe pela parte dela.
-- =====================================================================
-- 4) ROLLBACK (so se precisar voltar; nao executar junto)
-- =====================================================================
--   begin;
--   drop function if exists public.lia_send_exclusivo_marcado(
--       uuid, uuid, integer, uuid[], uuid, text, text);
--   commit;
--   -- O log pode ficar. Sem a funcao, o app 3.23.145 volta
--   -- sozinho ao send_gift atual, sem cobrar dobrado.
-- =====================================================================
