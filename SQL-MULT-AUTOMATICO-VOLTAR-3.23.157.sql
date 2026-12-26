-- =====================================================================
-- Lia Live -- AUTOMATICO VOLTAR VOLTANDO REAL
-- (usuario 3.23.157 / Admin 3.10.117)
-- PREPARADO, NAO EXECUTADO. Executar so com autorizacao do Marcio
-- ("Pode rodar o SQL"), depois de conferir a secao 0. Nao rerodar
-- sem conferir o estado atual.
--
-- Pedido do Marcio (2026-12-26 13:11): "Quando esta
-- programado pra voltar automatico nao ta voltando".
-- Causas tratadas no app/Admin 263/180: tocar no botao do
-- Admin nao salvava, config velha/inativa divergia do
-- servidor e volta real podia ficar escondida. Este SQL
-- completa no servidor (abaixo).
--
-- Muda em relacao ao SQL-MULT-2000X-3.23.156.sql (executado
-- 2026-12-26; este substitui, nao executar os antigos):
--  * UMA volta por CADA 2.000 cruzadas no mesmo lote: lote
--    grande do automatico (ex. 10.000) cruza 5 multiplos e
--    credita 5 voltas somadas, nao so 1 -- era gasto alto
--    com volta unica pequena, sensacao de nao voltar.
--  * Resposta ganha estado_voltar (bloco do servidor) e
--    voltas_garantia; app 263 sincroniza a tela por ele.
--  * Slug sorte_voltar_config inativo e reativado (valores
--    do Admin preservados).
--  * Resto intacto: marcos ate 2000x, pesos
--    85/9/4/1.4/0.4/0.2, chance 0,5%, garantia no VOLTAR,
--    retorno marco x metade do presente, credito na mesma
--    transacao, minutos do Admin valendo no servidor.
-- SEM ESTE SQL: 263/180 ja corrigem programado x servidor;
-- lote grande segue com 1 volta por cruzamento.
-- =====================================================================
-- =====================================================================
-- 0) CONFERIR ANTES DE EXECUTAR (rodar e comparar)
-- =====================================================================
-- 0.1 Assinaturas atuais (esperado: send_gift 6 args,
--     send_gift_legacy_lia 5 args, send_gift_recipients 7 args).
--     O bloco de guarda na secao 1 para a execucao se nao bater.
--   select p.proname,
--          pg_get_function_arguments(p.oid) as args,
--          pg_get_function_result(p.oid) as retorno
--   from pg_proc p join pg_namespace n on n.oid = p.pronamespace
--   where n.nspname = 'public' and p.proname like 'send_gift%';
--
-- 0.2 Slug ja existe? (se o Admin novo ja salvou, anote os valores;
--     este SQL nao sobrescreve)
--   select slug, title, body, active from public.announcements
--   where slug = 'sorte_voltar_config';
--
-- 0.3 Backup da definicao atual do wrapper (guardar fora daqui;
--     rollback na secao 5 reaplica o modo antigo):
--   select pg_get_functiondef(p.oid)
--   from pg_proc p join pg_namespace n on n.oid = p.pronamespace
--   where n.nspname = 'public' and p.proname = 'send_gift'
--     and pg_get_function_arguments(p.oid) like '%text%';
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 1) Guarda: so roda sobre o estado atual conhecido
-- ---------------------------------------------------------------------
do $$
begin
    if to_regprocedure('public.send_gift(uuid,uuid,integer,uuid,text,text)') is null
       or to_regprocedure('public.send_gift_legacy_lia(uuid,uuid,integer,uuid,text)') is null then
        raise exception 'Estado diferente do esperado (send_gift 6 args + '
            'send_gift_legacy_lia 5 args). Rode a secao 0.1 e ajuste '
            'este SQL antes de executar. Nada foi alterado.';
    end if;
    if to_regclass('public.luck_coin_returns') is null
       or to_regclass('public.announcements') is null then
        raise exception 'luck_coin_returns/announcements nao existem. '
            'Confira a secao 0 antes. Nada foi alterado.';
    end if;
end $$;

-- ---------------------------------------------------------------------
-- 2) Slug sorte_voltar_config (padrao automatico 30/30; nao sobrescreve o Admin)
-- ---------------------------------------------------------------------
insert into public.announcements (slug, title, body, active)
values (
    'sorte_voltar_config',
    'Sorte — Automático 10/30 minutos',
    '{"version":10,"modo":"automatico","automatico_ativa":true,'
        || '"intervalo_minutos":30,"intervalo_voltar_minutos":10,'
        || '"intervalo_nao_voltar_minutos":30,"automatico_inicio_ms":'
        || floor(extract(epoch from now()) * 1000)::bigint::text
        || ',"automatico_comeca_voltar":true,"voltar":true,'
        || '"voltar_pct":0.5,"nao_voltar_pct":99.5,'
        || '"marco100_pct":85,"marco300_pct":9,'
        || '"marco500_pct":4,"marco1000_pct":1.4,'
        || '"marco1500_pct":0.4,"marco2000_pct":0.2,"volta_cada_moedas":2000,'
        || '"programacao_ativa":false,'
        || '"fuso":"America/Sao_Paulo"}',
    true
)
on conflict (slug) do nothing;
-- Slug existia inativo: servidor ignorava o programado.
update public.announcements set active = true
 where slug = 'sorte_voltar_config' and active is distinct from true;

-- ---------------------------------------------------------------------
-- 2.1) Contador gasto por conta (garantia: 1 volta a cada 2.000)
-- ---------------------------------------------------------------------
create table if not exists public.lia_mult_gasto (
    sender_id uuid primary key,
    gasto bigint not null default 0,
    voltas bigint not null default 0,
    updated_at timestamptz not null default now()
);
alter table public.lia_mult_gasto enable row level security;

-- ---------------------------------------------------------------------
-- 3) send_gift: legado intacto + Voltar/Nao voltar por unidade
--    (mesma assinatura de hoje; create or replace = idempotente)
-- ---------------------------------------------------------------------
create or replace function public.send_gift(
    p_room_id uuid,
    p_gift_id uuid,
    p_quantity integer,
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
    v_result jsonb;
    v_price bigint;
    v_is_luck boolean;
    v_category text;
    v_coins bigint := 0;
    v_total_mult bigint := 0;
    v_balance bigint;
    v_counts jsonb := '{}'::jsonb;
    v_wins jsonb := '[]'::jsonb;
    v_body text;
    v_cfg jsonb := '{}'::jsonb;
    v_voltar numeric := 0.5;
    v_mc numeric[] := array[85, 9, 4, 1.4, 0.4, 0.2];
    v_marcos integer[] := array[100, 300, 500, 1000, 1500, 2000];
    v_soma_mc numeric;
    v_roll numeric;
    v_cum numeric;
    v_marco integer;
    v_voltou boolean := false;
    v_agora timestamp;
    v_minuto_dia integer;
    v_inicio integer := 0;
    v_duracao integer := 30;
    v_na_janela boolean := false;
    v_auto_inicio_ms bigint := 0;
    v_auto_comeca boolean := true;
    v_intervalo_min integer := 30;
    v_intervalo_nao_min integer := 30;
    v_agora_ms bigint := 0;
    v_bloco bigint := 0;
    v_volta_cada bigint := 2000;
    v_gasto_antes bigint := 0;
    v_gasto_depois bigint := 0;
    v_cruzou boolean := false;
    v_cruzamentos bigint := 0;
    v_voltas_garantia integer := 0;
    v_conta_marco integer;
    j integer;
begin
    if v_sender is null then
        raise exception 'Sessão expirada. Entre novamente para enviar o presente.';
    end if;
    if p_quantity is null or p_quantity < 1 or p_quantity > 100000 then
        raise exception 'Quantidade de presentes inválida.';
    end if;

    -- Idempotencia: mesma chave = mesmo resultado, sem cobrar de novo.
    if p_idempotency_key is not null and length(trim(p_idempotency_key)) > 0 then
        select result into v_result
        from public.luck_coin_returns
        where idempotency_key = p_idempotency_key
          and sender_id = v_sender;
        if v_result is not null then
            return v_result;
        end if;
    end if;

    -- Debito/pontos/PK/transacao: comportamento atual, sem mudanca.
    -- (E esta gravacao em gift_transactions que alimenta a meta
    -- 100% / carteira 5% dos marcados pelo trigger; intacta.)
    v_result := public.send_gift_legacy_lia(
        p_room_id, p_gift_id, p_quantity, p_pk_battle_id, p_pk_side);
    if v_result is null then
        v_result := '{}'::jsonb;
    end if;

    select price_coins, is_luck, category
      into v_price, v_is_luck, v_category
      from public.gifts
     where id = p_gift_id;

    if not found or not (coalesce(v_is_luck, false)
                         or coalesce(v_category, '') = 'sorte') then
        return v_result || jsonb_build_object(
            'coins_won', 0, 'wins', '[]'::jsonb,
            'multiplier', 0, 'sorte_voltar', true);
    end if;

    -- Config do Admin (slug sorte_voltar_config). Sem slug ou
    -- invalido = padrao Voltar 30 / marcos 25 cada.
    select body into v_body
      from public.announcements
     where slug = 'sorte_voltar_config' and active = true
     limit 1;
    if v_body is not null and btrim(v_body) <> '' then
        begin
            v_cfg := v_body::jsonb;
            if jsonb_typeof(v_cfg) = 'string' then
                v_cfg := (v_cfg #>> '{}')::jsonb;
            end if;
        exception when others then
            v_cfg := '{}'::jsonb;
        end;
    end if;
    -- 3.23.135: Botao Automatico sem horarios, alternando
    -- VOLTAR/NAO VOLTAR a cada 30 minutos. Regras fixas:
    -- chance 0,5%, pesos 85/9/4/1.4/0.4/0.2, volta a cada 2.000 no
    -- bloco VOLTAR. Slug antigo nao muda isso.
    v_voltar := 0.5;
    v_mc := array[85, 9, 4, 1.4, 0.4, 0.2];
    v_volta_cada := 2000;
    v_inicio := 0;
    v_duracao := 30;
    v_na_janela := false;
    if jsonb_typeof(v_cfg) = 'object'
       and coalesce(v_cfg ->> 'automatico_inicio_ms', '')
           ~ '^[0-9]+$'
       and (v_cfg ->> 'automatico_inicio_ms')::bigint > 0 then
        v_auto_inicio_ms :=
            (v_cfg ->> 'automatico_inicio_ms')::bigint;
        v_auto_comeca := coalesce(
            (v_cfg ->> 'automatico_comeca_voltar')::boolean,
            true);
        -- 3.23.138: ciclo assimetrico 10 min VOLTAR /
        -- 30 min NAO VOLTAR (periodo 40 min). Ancora =
        -- comeco do bloco inicial (automatico_comeca_voltar).
        v_intervalo_min := 10;
        if coalesce(v_cfg ->> 'intervalo_voltar_minutos', '')
               ~ '^[0-9]+$'
           and (v_cfg ->> 'intervalo_voltar_minutos')::integer > 0 then
            v_intervalo_min :=
                (v_cfg ->> 'intervalo_voltar_minutos')::integer;
        end if;
        if coalesce(v_cfg ->> 'intervalo_nao_voltar_minutos', '')
               ~ '^[0-9]+$'
           and (v_cfg ->> 'intervalo_nao_voltar_minutos')::integer > 0 then
            v_intervalo_nao_min :=
                (v_cfg ->> 'intervalo_nao_voltar_minutos')::integer;
        end if;
        v_agora_ms := floor(extract(epoch from now())
            * 1000)::bigint;
        if v_agora_ms < v_auto_inicio_ms then
            v_na_janela := v_auto_comeca;
        else
            v_bloco := (v_agora_ms - v_auto_inicio_ms)
                % ((v_intervalo_min::bigint + v_intervalo_nao_min) * 60000);
            v_na_janela := case when v_auto_comeca
                then v_bloco < v_intervalo_min::bigint * 60000
                else v_bloco >= v_intervalo_nao_min::bigint * 60000 end;
        end if;
    else
        -- Reserva: slug antigo de horarios (janela anterior)
        -- ate o Admin novo salvar o automatico.
        v_agora := now() at time zone 'America/Sao_Paulo';
        v_minuto_dia := extract(hour from v_agora)::integer * 60
            + extract(minute from v_agora)::integer;
        for j in 0..23 loop
            if (jsonb_typeof(v_cfg) <> 'object'
                or jsonb_typeof(v_cfg -> 'horarios_voltar') <> 'array'
                or jsonb_array_length(v_cfg -> 'horarios_voltar') < 24
                or coalesce((v_cfg -> 'horarios_voltar' -> j)::boolean, false))
               and mod(v_minuto_dia - (j * 60 + v_inicio) + 1440, 1440)
                   < v_duracao then
                v_na_janela := true;
                exit;
            end if;
        end loop;
    end if;
    if not v_na_janela then
        v_voltar := 0;
    end if;
    v_soma_mc := v_mc[1] + v_mc[2] + v_mc[3] + v_mc[4] + v_mc[5] + v_mc[6];
    if v_soma_mc <= 0 then
        v_mc := array[85, 9, 4, 1.4, 0.4, 0.2];
        v_soma_mc := 100;
    end if;

    -- VOLTAR / NAO VOLTAR: um sorteio por jogada. Voltou: sorteia
    -- o marco 100/300/500/1000/1500 pelas chances marco*_pct e
    -- credita total jogado x marco / 2 (metade do valor; ex.:
    -- presente 10, qtd 1, marco 500 = 10 x 500 / 2 = 2.500).
    -- Nao voltou: 0.
    -- Garantia (Marcio 2026-12-25 03:34): a cada v_volta_cada
    -- moedas gastas (padrao 2.000), UMA volta, teto 2000x.
    insert into public.lia_mult_gasto (sender_id, gasto)
    values (v_sender, 0)
    on conflict (sender_id) do nothing;
    select gasto into v_gasto_antes from public.lia_mult_gasto
     where sender_id = v_sender for update;
    v_gasto_depois := coalesce(v_gasto_antes, 0)
        + case when v_na_janela then v_price * p_quantity else 0 end;
    if v_na_janela then
        update public.lia_mult_gasto
           set gasto = v_gasto_depois, updated_at = now()
         where sender_id = v_sender;
    end if;
    v_cruzamentos := case when v_na_janela and v_volta_cada > 0
        then (v_gasto_depois / v_volta_cada)
             - (coalesce(v_gasto_antes, 0) / v_volta_cada)
        else 0 end;
    v_cruzou := v_cruzamentos > 0;
    if v_price > 0 and (v_cruzou
       or (v_voltar > 0 and random() * 100.0 < v_voltar)) then
        -- 3.23.157: uma volta por cada 2.000 cruzadas (lote
        -- grande do automatico nao perde cruzamentos).
        v_voltas_garantia := greatest(v_cruzamentos, 1)::integer;
        for v_conta_marco in 1..v_voltas_garantia loop
            v_roll := random() * v_soma_mc;
            v_cum := 0;
            v_marco := 100;
            for j in 1..6 loop
                v_cum := v_cum + v_mc[j];
                if v_roll < v_cum then
                    v_marco := v_marcos[j];
                    exit;
                end if;
            end loop;
            if v_marco > 2000 then v_marco := 2000; end if;
            v_coins := v_coins + v_price * v_marco / 2;
            v_total_mult := greatest(v_total_mult, v_marco);
            v_counts := jsonb_set(v_counts, array[v_marco::text],
                to_jsonb(coalesce((v_counts ->> v_marco::text)::integer, 0) + 1));
        end loop;
        v_voltou := true;
        update public.lia_mult_gasto
           set voltas = voltas + v_voltas_garantia
         where sender_id = v_sender;
    end if;

    select coalesce(jsonb_agg(
               jsonb_build_object(
                   'multiplier', k::integer,
                   'count', v::integer,
                   'coins', v_price * k::bigint * v::bigint / 2)
               -- v = quantity: preco x marco x quantity / 2 (metade)
               order by k::integer), '[]'::jsonb)
      into v_wins
      from jsonb_each_text(v_counts) as t(k, v);

    -- Credito na mesma transacao, com trava na linha do saldo.
    perform 1 from public.profiles where id = v_sender for update;
    if v_coins > 0 then
        update public.profiles
           set coins = coalesce(coins, 0) + v_coins
         where id = v_sender
         returning coins into v_balance;
    else
        select coins into v_balance
          from public.profiles where id = v_sender;
    end if;

    v_result := v_result || jsonb_build_object(
        'coins_won', v_coins,
        'wins', v_wins,
        'multiplier', v_total_mult,
        'sender_balance', coalesce(v_balance,
                                   (v_result ->> 'sender_balance')::bigint),
        'luck_return', true,
        'voltas_todos', true,
        'gasto_servidor', v_gasto_depois,
        'sorte_voltar', true,
        'voltar_pct', v_voltar,
        'nao_voltar_pct', 100 - v_voltar,
        'voltou', v_voltou,
        'volta_marco', v_total_mult,
        'volta_coins', v_coins,
        'credito_na_carteira', v_coins > 0,
        'estado_voltar', v_na_janela,
        'voltas_garantia', v_voltas_garantia,
        'voltaram', case when v_voltou then p_quantity else 0 end,
        'nao_voltaram', case when v_voltou then 0
                              else p_quantity end);

    insert into public.luck_coin_returns
        (sender_id, room_id, gift_id, quantity, coins_won, wins,
         idempotency_key, result)
    values
        (v_sender, p_room_id, p_gift_id, p_quantity, v_coins, v_wins,
         nullif(trim(coalesce(p_idempotency_key, '')), ''), v_result);

    return v_result;
end;
$$;

revoke all on function public.send_gift(uuid, uuid, integer, uuid, text, text)
    from public, anon;
grant execute on function public.send_gift(uuid, uuid, integer, uuid, text, text)
    to authenticated;

commit;

-- =====================================================================
-- 4) VERIFICACAO POS-EXECUCAO (rodar e conferir)
-- =====================================================================
--   select slug, body, active from public.announcements
--   where slug = 'sorte_voltar_config';
--   -- esperado: 1 linha; version 10, modo automatico,
--   -- intervalo_voltar_minutos 10, intervalo_nao_voltar_minutos 30
--
--   select proname, pg_get_function_arguments(oid)
--   from pg_proc p join pg_namespace n on n.oid = p.pronamespace
--   where n.nspname = 'public' and proname like 'send_gift%';
--   -- esperado: send_gift (6), send_gift_legacy_lia (5),
--   --           send_gift_recipients (7) — assinaturas iguais
--
--   -- Teste controlado: bloco VOLTAR vale chance fixa 0,5% +
--   -- garantia a cada 2.000; bloco NAO VOLTAR coins_won = 0 e
--   -- gasto nao conta; 30 min depois alterna sozinho.
--   -- Presente de 5 a 100x = 250.
--   select quantity, coins_won, wins,
--          result ->> 'voltaram' as voltaram,
--          result ->> 'nao_voltaram' as nao_voltaram, created_at
--   from public.luck_coin_returns order by created_at desc limit 10;
--
--   -- Meta/carteira dos marcados: conferir que continua subindo
--   -- (trigger lia_host_task_gift_trg nao foi tocado por este SQL).
-- =====================================================================
-- 5) ROLLBACK (so se precisar voltar ao modo antigo x1-x500; nao
--    executar junto). Reaplica SOMENTE a secao 2 do
--    SQL-SORTE-VOLTAS-INDEPENDENTES.sql (create or replace do
--    send_gift rolando a luck_config). As porcentagens antigas
--    continuam guardadas na luck_config (nada foi apagado) e o
--    slug sorte_voltar_config pode ficar. Depois do rollback o
--    Admin 3.10.57 continua salvando Voltar/Nao voltar, mas o
--    servidor volta a ignorar o slug — voltar tambem o Admin.
-- =====================================================================
