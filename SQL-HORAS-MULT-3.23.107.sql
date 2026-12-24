-- =====================================================================
-- Lia Live — HORAS + VOLTA METADE + 1500x: programacao de horas, Voltar OU Nao voltar, marcos 100/300/500/1000/1500x (3.23.107 / Admin 3.10.67)
-- PREPARADO, NAO EXECUTADO. Executar so com autorizacao do Marcio,
-- no SQL Editor do Supabase (projeto LiaLive), DEPOIS de conferir a
-- secao 0. Ordem recomendada: 1) este SQL; 2) instalar usuario
-- 3.23.107 + Admin 3.10.67; 3) conferir/ajustar no Admin o card
-- "Sorte — Voltar / Nao voltar" e salvar.
--
-- Pedido do Marcio (2026-12-23): tirar os presentes da sorte antigos
-- e o modo de voltar antigo (porcentagens x1-x500 da luck_config);
-- modo novo so com "Voltar" e "Nao voltar" (0-100%, somando 100).
-- Regra do retorno NOVA (Marcio, 2026-12-24 02:33): "As voltas
-- serao metade do valor do presente". Quando VOLTAR, sorteia um
-- marco entre 100x/300x/500x/1000x/1500x e o retorno e
--     retorno = marco x metade do preco do presente
-- Exemplo: presente de 10 moedas voltando de 500x volta
-- 500 x 5 = 2.500 moedas. NAO VOLTAR = 0. (Substitui a regra
-- anterior preco x marco inteiro; junta horas programadas e
-- 1500x, que ainda estavam pendentes de SQL.)
--
-- O que faz:
--  * Cria o slug sorte_voltar_config em announcements SE ainda nao
--    existir (padrao Voltar 30 / Nao voltar 70; chances dos marcos
--    dentro do Voltar: 100x 20 / 300x 20 / 500x 20 / 1000x 20 / 1500x 20).
--    Se o Admin novo ja salvou, mantem o que esta salvo.
--  * Substitui SO o corpo do wrapper send_gift (mesma assinatura de
--    6 args): send_gift_legacy_lia intacto (debito, pontos do
--    host/PK, gift_transactions) e send_gift_recipients intacto
--    (chama send_gift com quantity x nº de marcados).
--  * Presente da sorte (is_luck ou category='sorte'): por JOGADA
--    (uma chamada send_gift; com marcados, quantity ja vem
--    multiplicada pelo nº de marcados), rola Voltar% (slug
--    sorte_voltar_config). Voltou: sorteia UM marco pelas chances
--    marco*_pct (somando 100 dentro do Voltar; soma diferente de
--    100 e normalizada) e credita TOTAL JOGADO x marco / 2
--    (preco x quantity x marco / 2; marco e par, divisao exata) em profiles.coins de QUEM JOGOU,
--    na mesma transacao. Nao voltou: 0. A luck_config 'sorte'
--    NAO e mais lida (linhas ficam so para rollback; nada apagado).
--    NOTA: difere do modo antigo (sorteio por unidade); aqui e um
--    sorteio so por jogada, igual ao retornoVoltar() do app 203.
--  * Resposta compativel: coins_won (total), wins
--    [{multiplier: marco, count, coins}] agrupado por marco,
--    multiplier = marco sorteado (0 se nao voltou), sender_balance ja
--    liquido; novos: sorte_voltar=true, voltar_pct, nao_voltar_pct,
--    voltaram / nao_voltaram (unidades). Idempotencia e log em
--    luck_coin_returns preservados.
--  * Meta 100% / carteira 5% dos marcados NAO muda: continua no
--    trigger lia_host_task_gift_trg sobre gift_transactions (que o
--    legado continua gravando igual), sem relacao com o retorno.
--
-- CORRECAO 3.23.107 (Marcio, 2026-12-24 03:07: "Liguei a
-- programacao de horas e nao ta aparecendo a multiplicacao"):
-- o servidor atual (SQL 3.23.97) IGNORA programacao_ativa/
-- horarios_voltar e so le modo/voltar_pct -- por isso a hora
-- programada nao mandava na volta real. Este SQL faz a hora
-- atual (America/Sao_Paulo) mandar: verde volta, vermelha nao
-- volta. A faixa da multiplicacao aparece sempre no app
-- 3.23.107, com placa so quando volta.
--
-- SEM ESTE SQL o Admin novo salva o slug, mas o servidor continua
-- rolando o modo antigo x1-x500 da luck_config e creditando
-- coins_won por ele: mudar Voltar% no Admin nao teria efeito no
-- retorno real. Por isso ele e indispensavel junto da versao nova.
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
-- 2) Slug sorte_voltar_config (padrao 30/70; nao sobrescreve o Admin)
-- ---------------------------------------------------------------------
insert into public.announcements (slug, title, body, active)
values (
    'sorte_voltar_config',
    'Sorte — Voltar / Não voltar',
    '{"version":1,"voltar_pct":30,"nao_voltar_pct":70,'
        || '"marco100_pct":20,"marco300_pct":20,'
        || '"marco500_pct":20,"marco1000_pct":20,'
        || '"marco1500_pct":20}',
    true
)
on conflict (slug) do nothing;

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
    v_voltar numeric := 30;
    v_mc numeric[] := array[20, 20, 20, 20, 20];
    v_marcos integer[] := array[100, 300, 500, 1000, 1500];
    v_soma_mc numeric;
    v_roll numeric;
    v_cum numeric;
    v_marco integer;
    v_voltou boolean := false;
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
    if jsonb_typeof(v_cfg) = 'object' then
        -- Admin 3.10.59: so dois botoes, marca so um, sem
        -- porcentagem. "modo" manda: voltar = sempre volta,
        -- nao_voltar = nunca volta. Sem modo, cai na
        -- porcentagem antiga (compatibilidade).
        if v_cfg ->> 'modo' = 'voltar' then
            v_voltar := 100;
        elsif v_cfg ->> 'modo' = 'nao_voltar' then
            v_voltar := 0;
        else
            v_voltar := least(100, greatest(0,
                coalesce((v_cfg ->> 'voltar_pct')::numeric, 30)));
        end if;
        -- Programacao a cada uma hora (Admin 3.10.62): se ligada,
        -- a hora atual em America/Sao_Paulo manda (verde volta,
        -- vermelho nao volta), por cima do modo geral.
        if coalesce((v_cfg ->> 'programacao_ativa')::boolean, false)
           and jsonb_typeof(v_cfg -> 'horarios_voltar') = 'array'
           and jsonb_array_length(v_cfg -> 'horarios_voltar') >= 24 then
            if coalesce((v_cfg -> 'horarios_voltar' ->
                    extract(hour from (now() at time zone 'America/Sao_Paulo'))::int)::boolean, true) then
                v_voltar := 100;
            else
                v_voltar := 0;
            end if;
        end if;
        v_mc[1] := least(100, greatest(0,
            coalesce((v_cfg ->> 'marco100_pct')::numeric, 20)));
        v_mc[2] := least(100, greatest(0,
            coalesce((v_cfg ->> 'marco300_pct')::numeric, 20)));
        v_mc[3] := least(100, greatest(0,
            coalesce((v_cfg ->> 'marco500_pct')::numeric, 20)));
        v_mc[4] := least(100, greatest(0,
            coalesce((v_cfg ->> 'marco1000_pct')::numeric, 20)));
        v_mc[5] := least(100, greatest(0,
            coalesce((v_cfg ->> 'marco1500_pct')::numeric, 20)));
    end if;
    v_soma_mc := v_mc[1] + v_mc[2] + v_mc[3] + v_mc[4] + v_mc[5];
    if v_soma_mc <= 0 then
        v_mc := array[20, 20, 20, 20, 20];
        v_soma_mc := 100;
    end if;

    -- VOLTAR / NAO VOLTAR: um sorteio por jogada. Voltou: sorteia
    -- o marco 100/300/500/1000/1500 pelas chances marco*_pct e
    -- credita total jogado x marco / 2 (metade do valor; ex.:
    -- presente 10, qtd 1, marco 500 = 10 x 500 / 2 = 2.500).
    -- Nao voltou: 0.
    if v_price > 0 and v_voltar > 0
       and random() * 100.0 < v_voltar then
        v_roll := random() * v_soma_mc;
        v_cum := 0;
        v_marco := 100;
        for j in 1..5 loop
            v_cum := v_cum + v_mc[j];
            if v_roll < v_cum then
                v_marco := v_marcos[j];
                exit;
            end if;
        end loop;
        v_voltou := true;
        v_coins := v_price * p_quantity::bigint * v_marco / 2;
        v_total_mult := v_marco;
        v_counts := jsonb_build_object(v_marco::text, p_quantity);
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
        'sorte_voltar', true,
        'voltar_pct', v_voltar,
        'nao_voltar_pct', 100 - v_voltar,
        'voltou', v_voltou,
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
--   -- esperado: 1 linha, voltar_pct + nao_voltar_pct = 100,
--   -- marco100/300/500/1000_pct somando 100
--
--   select proname, pg_get_function_arguments(oid)
--   from pg_proc p join pg_namespace n on n.oid = p.pronamespace
--   where n.nspname = 'public' and proname like 'send_gift%';
--   -- esperado: send_gift (6), send_gift_legacy_lia (5),
--   --           send_gift_recipients (7) — assinaturas iguais
--
--   -- Teste controlado: no Admin por Voltar 100% e marco500 100%,
--   -- jogar 1 presente da sorte de 10 moedas: coins_won = 2.500
--   -- (metade do valor), wins=[{multiplier:500,count:1,coins:2500}]. Depois
--   -- Voltar 0%: coins_won = 0. Restaurar 30/70 e marcos 25 cada.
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
