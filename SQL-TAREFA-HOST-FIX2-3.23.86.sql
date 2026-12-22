-- Tarefas do Host (3.23.86): fix2 meta reconciliada.
-- Causa: eventos contados na regra antiga (meta 5%) nunca
-- foram recalculados quando a regra virou meta 100%; a
-- recontagem antiga so inseria o que faltava. Agora cada
-- presente e reconciliado (meta/carteira pela regra atual),
-- o dia e recomposto a partir dos eventos e a carteira so
-- recebe a diferenca (sem duplicar cristal ja creditado).
-- Sorte: meta 100% do valor jogado, carteira 5%.
-- Exclusivo: zero na meta, 70% direto pra carteira.
-- Executar uma vez no Supabase, com autorizacao.

begin;

alter table public.lia_host_task_gift_events
    add column if not exists goal_points bigint not null
    default 0;
alter table public.lia_host_task_gift_events
    add column if not exists wallet_credited bigint not null
    default 0;

-- Eventos antigos: exclusivo ja pagava a carteira; sorte
-- so passou a pagar na regra meta100 (2026-12-22 ~10:52
-- SP). Antes disso credited era so registro (5% na meta),
-- sem cair na carteira.
update public.lia_host_task_gift_events
   set wallet_credited = credited
 where wallet_credited = 0 and credited > 0
   and (kind = 'exclusivo'
        or created_at >= timestamptz
           '2026-12-22 10:52:00 America/Sao_Paulo');

-- 1) Reconciliar um presente: calcula pela regra atual,
--    atualiza o evento se ja existia e paga so a diferenca.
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

-- 2) Status passa a trazer os ultimos presentes contados
--    (diagnostico visivel na tela das Tarefas).
create or replace function public.lia_host_task_status()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
    v_user uuid := auth.uid();
    v_today date := (now() at time zone
        'America/Sao_Paulo')::date;
    r record;
    v_paid jsonb;
    v_recent jsonb;
begin
    if v_user is null then
        raise exception 'Sessão expirada. Entre novamente.';
    end if;
    v_paid := public.lia_host_task_process(v_user);
    select * into r
      from public.lia_host_task_daily
     where user_id = v_user and day = v_today;
    select coalesce(jsonb_agg(jsonb_build_object(
               'kind', kind, 'total', total_coins,
               'goal', goal_points, 'credit', credited)
               order by created_at desc), '[]'::jsonb)
      into v_recent
      from (select kind, total_coins, goal_points, credited,
                   created_at
              from public.lia_host_task_gift_events
             where receiver_id = v_user and day = v_today
             order by created_at desc
             limit 5) e;
    return jsonb_build_object(
        'config', public.lia_host_task_config(),
        'day', v_today,
        'paid', coalesce(v_paid -> 'paid', '[]'::jsonb),
        'recent', v_recent,
        'today', jsonb_build_object(
            'video_min', coalesce(r.video_min, 0),
            'audio_min', coalesce(r.audio_min, 0),
            'luck_points', coalesce(r.luck_points, 0),
            'luck_meta', coalesce(r.luck_meta, 0),
            'luck_crystals', coalesce(r.luck_crystals, 0),
            'exclusive_crystals',
                coalesce(r.exclusive_crystals, 0)));
end;
$$;
revoke all on function public.lia_host_task_status()
    from public, anon;
grant execute on function public.lia_host_task_status()
    to authenticated;

-- 3) Reconciliacao de hoje e ontem: todo presente de sorte/
--    exclusivo recalculado pela regra atual, sem duplicar.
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
               >= (now() at time zone
                   'America/Sao_Paulo')::date - 1
    loop
        begin
            perform public.lia_host_task_conta_presente(r.j);
        exception when others then
            null;
        end;
    end loop;
end $$;

commit;
