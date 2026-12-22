-- Tarefas do Host (3.23.85): fix meta nao zera e contagem
-- 100% do valor jogado. Heartbeat curto com segundos
-- acumulados, trigger robusto (valor decimal, categoria
-- variada, quantidade x preco) e recontagem dos presentes
-- de hoje que nao entraram (sem duplicar: chave do evento).
-- Executar uma vez no Supabase, com autorizacao.

begin;

alter table public.lia_host_task_presence
    add column if not exists carry_sec integer not null
    default 0;

-- 1) Heartbeat v2: app bate a cada 20s; segundos acumulam,
--    fechar/reabrir nao perde nem inventa minuto.
create or replace function public.lia_host_task_heartbeat2(
    p_mode text, p_start boolean default false)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
    v_user uuid := auth.uid();
    v_today date := (now() at time zone
        'America/Sao_Paulo')::date;
    v_last timestamptz;
    v_carry integer := 0;
    v_elapsed integer;
    v_add integer := 0;
begin
    if v_user is null then
        raise exception 'Sessão expirada. Entre novamente.';
    end if;
    if p_mode not in ('video', 'audio') then
        raise exception 'Modo inválido.';
    end if;
    select last_at, coalesce(carry_sec, 0)
      into v_last, v_carry
      from public.lia_host_task_presence
     where user_id = v_user
     for update;
    if v_last is null or coalesce(p_start, false) then
        insert into public.lia_host_task_presence
            (user_id, last_at, last_mode, carry_sec)
        values (v_user, now(), p_mode, v_carry)
        on conflict (user_id) do update
            set last_at = excluded.last_at,
                last_mode = excluded.last_mode;
    else
        v_elapsed := floor(extract(epoch from
            (now() - v_last)))::integer;
        if v_elapsed > 90 then
            -- ficou fora: nao conta o tempo ausente
            v_elapsed := 0;
        end if;
        v_carry := v_carry + greatest(v_elapsed, 0);
        v_add := least(v_carry / 60, 3);
        v_carry := v_carry - v_add * 60;
        update public.lia_host_task_presence
           set last_at = now(), last_mode = p_mode,
               carry_sec = v_carry
         where user_id = v_user;
    end if;
    if v_add > 0 then
        insert into public.lia_host_task_daily as d
            (user_id, day, video_min, audio_min)
        values (v_user, v_today,
            case when p_mode = 'video' then v_add else 0 end,
            case when p_mode = 'audio' then v_add else 0 end)
        on conflict (user_id, day) do update
            set video_min = d.video_min
                + case when p_mode = 'video'
                       then v_add else 0 end,
              audio_min = d.audio_min
                + case when p_mode = 'audio'
                       then v_add else 0 end;
    end if;
    perform public.lia_host_task_process(v_user);
    return jsonb_build_object('ok', true, 'added', v_add);
end;
$$;
revoke all on function
    public.lia_host_task_heartbeat2(text, boolean)
    from public, anon;
grant execute on function
    public.lia_host_task_heartbeat2(text, boolean)
    to authenticated;

-- 2) Contabilizar um presente (linha json): sorte 100% do
--    valor jogado na meta e 5% na carteira; exclusivo zero
--    na meta e 70% na carteira. Idempotente pela chave.
create or replace function public.lia_host_task_conta_presente(
    v_row jsonb)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
    v_cfg jsonb := public.lia_host_task_config();
    v_receiver uuid;
    v_gift_id uuid;
    v_kind text;
    v_price bigint := 0;
    v_qty bigint := 1;
    v_total bigint := 0;
    v_goal bigint := 0;
    v_credit bigint := 0;
    v_day date;
    v_key text;
    v_inserted text;
begin
    if coalesce((v_cfg ->> 'enabled')::boolean, true) = false
    then
        return false;
    end if;
    begin
        v_receiver := nullif(v_row ->> 'receiver_id', '')::uuid;
    exception when others then
        return false;
    end;
    if v_receiver is null then
        return false;
    end if;
    begin
        v_gift_id := nullif(v_row ->> 'gift_id', '')::uuid;
    exception when others then
        v_gift_id := null;
    end;
    select case
             when coalesce(g.is_luck, false)
                  or lower(coalesce(g.category, ''))
                     like '%sorte%'
                 then 'sorte'
             when lower(coalesce(g.category, ''))
                  like '%exclusiv%'
                 then 'exclusivo'
             else null end,
           coalesce(g.price_coins, 0)
      into v_kind, v_price
      from public.gifts g
     where (v_gift_id is not null and g.id = v_gift_id)
        or (v_gift_id is null
            and nullif(v_row ->> 'gift_name', '') is not null
            and g.name = v_row ->> 'gift_name')
     limit 1;
    if v_kind is null then
        return false;
    end if;
    -- valor jogado: total gravado (aceita decimal), senao
    -- pontos, senao quantidade x preco do catalogo
    begin
        v_total := floor(coalesce(
            nullif(v_row ->> 'total_coins', '')::numeric, 0)
            )::bigint;
    exception when others then
        v_total := 0;
    end;
    if v_total <= 0 then
        begin
            v_total := floor(coalesce(
                nullif(v_row ->> 'points_awarded', '')::numeric,
                0))::bigint;
        exception when others then
            v_total := 0;
        end;
    end if;
    begin
        v_qty := greatest(1, floor(coalesce(
            nullif(v_row ->> 'quantity', '')::numeric,
            nullif(v_row ->> 'qty', '')::numeric,
            nullif(v_row ->> 'amount', '')::numeric, 1)
            )::bigint);
    exception when others then
        v_qty := 1;
    end;
    if v_total <= 0 and v_price > 0 then
        v_total := v_price * v_qty;
    end if;
    if v_total <= 0 then
        return false;
    end if;
    v_day := (coalesce(
        nullif(v_row ->> 'created_at', '')::timestamptz, now())
        at time zone 'America/Sao_Paulo')::date;
    v_key := coalesce(nullif(v_row ->> 'id', ''),
        md5(v_row::text));
    if v_kind = 'sorte' then
        v_goal := floor(v_total * coalesce(
            (v_cfg ->> 'luck_goal_pct')::numeric, 100)
            / 100)::bigint;
        v_credit := floor(v_total * coalesce(
            (v_cfg ->> 'luck_wallet_pct')::numeric,
            (v_cfg ->> 'luck_pct')::numeric, 5)
            / 100)::bigint;
    else
        v_goal := 0;
        v_credit := floor(v_total * coalesce(
            (v_cfg ->> 'exclusive_pct')::numeric, 70)
            / 100)::bigint;
    end if;
    insert into public.lia_host_task_gift_events
        (tx_key, receiver_id, kind, total_coins, credited, day)
    values (v_key, v_receiver, v_kind, v_total, v_credit, v_day)
    on conflict (tx_key) do nothing
    returning tx_key into v_inserted;
    if v_inserted is null then
        return false;
    end if;
    insert into public.lia_host_task_daily as d
        (user_id, day, luck_points, luck_meta, luck_crystals,
         exclusive_crystals)
    values (v_receiver, v_day,
        case when v_kind = 'sorte' then v_goal else 0 end,
        case when v_kind = 'sorte' then v_goal else 0 end,
        case when v_kind = 'sorte' then v_credit else 0 end,
        case when v_kind = 'exclusivo' then v_credit else 0 end)
    on conflict (user_id, day) do update
        set luck_points = d.luck_points
            + case when v_kind = 'sorte' then v_goal else 0 end,
          luck_meta = d.luck_meta
            + case when v_kind = 'sorte' then v_goal else 0 end,
          luck_crystals = d.luck_crystals
            + case when v_kind = 'sorte' then v_credit else 0 end,
          exclusive_crystals = d.exclusive_crystals
            + case when v_kind = 'exclusivo'
                   then v_credit else 0 end;
    if v_credit > 0 then
        update public.profiles
           set diamonds = coalesce(diamonds, 0) + v_credit
         where id = v_receiver;
    end if;
    return true;
end;
$$;
revoke all on function
    public.lia_host_task_conta_presente(jsonb)
    from public, anon, authenticated;

-- 3) Trigger passa a usar a contagem robusta acima.
create or replace function public.lia_host_task_gift_trg()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
    begin
        perform public.lia_host_task_conta_presente(
            to_jsonb(NEW));
    exception when others then
        return NEW;
    end;
    return NEW;
end;
$$;
revoke all on function public.lia_host_task_gift_trg()
    from public, anon, authenticated;
drop trigger if exists lia_host_task_gift_trg
    on public.gift_transactions;
create trigger lia_host_task_gift_trg
    after insert on public.gift_transactions
    for each row
    execute function public.lia_host_task_gift_trg();

-- 4) Recontagem de hoje: presente jogado hoje que nao entrou
--    (ex.: cast antigo falhou) entra agora, sem duplicar.
do $$
declare
    r record;
begin
    for r in
        select to_jsonb(gt) as j
          from public.gift_transactions gt
         where (coalesce(
                nullif(to_jsonb(gt) ->> 'created_at', '')
                    ::timestamptz, now())
                at time zone 'America/Sao_Paulo')::date
               = (now() at time zone
                  'America/Sao_Paulo')::date
    loop
        begin
            perform public.lia_host_task_conta_presente(r.j);
        exception when others then
            null;
        end;
    end loop;
end $$;

commit;
