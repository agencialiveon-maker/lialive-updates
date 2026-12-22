-- Tarefas do Host (3.23.87): meta do host pra sala toda
-- ver, marcado na multiplicacao conta na meta da pessoa
-- (100% meta, 5% carteira sem duplicar o credito legado)
-- e status do host por RPC. Executar uma vez, com
-- autorizacao.

begin;

-- 1) Conta presente com suporte a carteira ja paga (marcado).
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
    v_points bigint := 0;
    v_goal bigint := 0;
    v_credit bigint := 0;
    v_day date;
    v_key text;
    v_old_wallet bigint;
    v_delta bigint := 0;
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
        -- reserva: categoria/nome gravados na propria linha
        if coalesce((v_row ->> 'is_luck')::boolean, false)
           or lower(coalesce(v_row ->> 'category', ''))
              like '%sorte%'
           or lower(coalesce(v_row ->> 'gift_name', ''))
              like '%sorte%' then
            v_kind := 'sorte';
        elsif lower(coalesce(v_row ->> 'category', ''))
              like '%exclusiv%' then
            v_kind := 'exclusivo';
        else
            return false;
        end if;
    end if;
    -- valor jogado: total gravado, senao pontos, senao
    -- quantidade x preco; lote soma o total jogado inteiro
    begin
        v_total := floor(coalesce(
            nullif(v_row ->> 'total_coins', '')::numeric, 0)
            )::bigint;
    exception when others then
        v_total := 0;
    end;
    begin
        v_points := floor(coalesce(
            nullif(v_row ->> 'points_awarded', '')::numeric, 0)
            )::bigint;
    exception when others then
        v_points := 0;
    end;
    begin
        v_qty := greatest(1, floor(coalesce(
            nullif(v_row ->> 'quantity', '')::numeric,
            nullif(v_row ->> 'qty', '')::numeric,
            nullif(v_row ->> 'amount', '')::numeric, 1)
            )::bigint);
    exception when others then
        v_qty := 1;
    end;
    if v_total <= 0 then
        v_total := v_points;
    end if;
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
    select wallet_credited into v_old_wallet
      from public.lia_host_task_gift_events
     where tx_key = v_key
     for update;
    if not found then
        insert into public.lia_host_task_gift_events
            (tx_key, receiver_id, kind, total_coins,
             goal_points, credited, wallet_credited, day)
        values (v_key, v_receiver, v_kind, v_total,
                v_goal, v_credit, v_credit, v_day);
        v_delta := v_credit;
    else
        update public.lia_host_task_gift_events
           set receiver_id = v_receiver, kind = v_kind,
               total_coins = v_total, goal_points = v_goal,
               credited = v_credit,
               wallet_credited = v_credit, day = v_day
         where tx_key = v_key;
        v_delta := v_credit - coalesce(v_old_wallet, 0);
    end if;
    -- Marcado na multiplicacao: o credito legado ja caiu na
    -- carteira (diamonds); nao paga os 5% de novo.
    if coalesce((v_row ->> 'wallet_prepaid')::boolean, false)
    then
        v_delta := 0;
    end if;
    if v_delta <> 0 then
        update public.profiles
           set diamonds = greatest(0,
               coalesce(diamonds, 0) + v_delta)
         where id = v_receiver;
    end if;
    -- dia recomposto a partir dos eventos (minutos intactos)
    insert into public.lia_host_task_daily as d
        (user_id, day, luck_points, luck_meta, luck_crystals,
         exclusive_crystals)
    select v_receiver, v_day,
        coalesce(sum(goal_points) filter
            (where kind = 'sorte'), 0),
        coalesce(sum(goal_points) filter
            (where kind = 'sorte'), 0),
        coalesce(sum(credited) filter
            (where kind = 'sorte'), 0),
        coalesce(sum(credited) filter
            (where kind = 'exclusivo'), 0)
      from public.lia_host_task_gift_events
     where receiver_id = v_receiver and day = v_day
    on conflict (user_id, day) do update
        set luck_points = excluded.luck_points,
            luck_meta = excluded.luck_meta,
            luck_crystals = excluded.luck_crystals,
            exclusive_crystals = excluded.exclusive_crystals;
    return true;
end;
$$;
revoke all on function
    public.lia_host_task_conta_presente(jsonb)
    from public, anon, authenticated;


-- 2) Meta do host da sala (todo mundo ve atualizada).
create or replace function public.lia_host_task_room(
    p_host uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
    v_today date := (now() at time zone
        'America/Sao_Paulo')::date;
    r record;
begin
    if auth.uid() is null then
        raise exception 'Sessão expirada. Entre novamente.';
    end if;
    select * into r
      from public.lia_host_task_daily
     where user_id = p_host and day = v_today;
    return jsonb_build_object(
        'day', v_today,
        'today', jsonb_build_object(
            'video_min', coalesce(r.video_min, 0),
            'audio_min', coalesce(r.audio_min, 0),
            'luck_meta', coalesce(r.luck_meta, 0),
            'luck_crystals', coalesce(r.luck_crystals, 0),
            'exclusive_crystals',
                coalesce(r.exclusive_crystals, 0)));
end;
$$;
revoke all on function public.lia_host_task_room(uuid)
    from public, anon;
grant execute on function public.lia_host_task_room(uuid)
    to authenticated;

-- 3) Marcado na multiplicacao: gift_recipient_credits e
--    onde o marcado recebe; sorte conta na meta dele.
create or replace function
    public.lia_host_task_marcado_trg()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
    v_price bigint := 0;
begin
    begin
        -- Host ja conta pelo gift_transactions; marcado que
        -- e o host nao conta dobrado.
        if exists (select 1 from public.rooms
                    where id = new.room_id
                      and host_id = new.recipient_id) then
            return new;
        end if;
        select coalesce(price_coins, 0) into v_price
          from public.gifts where id = new.gift_id;
        perform public.lia_host_task_conta_presente(
            jsonb_build_object(
                'id', 'marcado:' || new.id::text,
                'receiver_id', new.recipient_id,
                'gift_id', new.gift_id,
                'total_coins', v_price
                    * greatest(1, new.quantity),
                'quantity', new.quantity,
                'created_at', new.created_at,
                'wallet_prepaid',
                    coalesce(new.credit_column, '')
                        = 'diamonds'));
    exception when others then
        null;
    end;
    return new;
end;
$$;
drop trigger if exists lia_host_task_marcado_trg
    on public.gift_recipient_credits;
create trigger lia_host_task_marcado_trg
    after insert on public.gift_recipient_credits
    for each row
    execute function public.lia_host_task_marcado_trg();

-- 4) Recontagem dos marcados de hoje e ontem (sem duplicar).
do $$
declare
    r record;
    v_price bigint;
begin
    for r in
        select * from public.gift_recipient_credits
         where (created_at at time zone
                'America/Sao_Paulo')::date
               >= (now() at time zone
                   'America/Sao_Paulo')::date - 1
    loop
        begin
            if exists (select 1 from public.rooms
                        where id = r.room_id
                          and host_id = r.recipient_id) then
                continue;
            end if;
            select coalesce(price_coins, 0) into v_price
              from public.gifts where id = r.gift_id;
            perform public.lia_host_task_conta_presente(
                jsonb_build_object(
                    'id', 'marcado:' || r.id::text,
                    'receiver_id', r.recipient_id,
                    'gift_id', r.gift_id,
                    'total_coins', v_price
                        * greatest(1, r.quantity),
                    'quantity', r.quantity,
                    'created_at', r.created_at,
                    'wallet_prepaid',
                        coalesce(r.credit_column, '')
                            = 'diamonds'));
        exception when others then
            null;
        end;
    end loop;
end $$;

commit;
