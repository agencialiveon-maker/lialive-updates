-- Tarefas do Host (3.23.83): duracao real por heartbeat,
-- presente da sorte 5% na meta, exclusivo 70% direto pra
-- carteira, bonus as 00:10 com mensagem nas Mensagens
-- Oficiais. Executar uma vez no Supabase, com autorizacao.
-- Percentuais/metas/niveis/horario/texto vem do slug
-- tarefa_host_config (Admin), com padroes iguais a previa.

begin;

-- 1) Tabelas (sem acesso direto: so funcoes security definer)
create table if not exists public.lia_host_task_daily (
    user_id uuid not null,
    day date not null,
    video_min bigint not null default 0,
    audio_min bigint not null default 0,
    luck_points bigint not null default 0,
    luck_meta bigint not null default 0,
    luck_crystals bigint not null default 0,
    exclusive_crystals bigint not null default 0,
    primary key (user_id, day)
);
create table if not exists public.lia_host_task_presence (
    user_id uuid primary key,
    last_at timestamptz not null default now(),
    last_mode text
);
create table if not exists public.lia_host_task_gift_events (
    tx_key text primary key,
    receiver_id uuid not null,
    kind text not null,
    total_coins bigint not null default 0,
    credited bigint not null default 0,
    day date not null,
    created_at timestamptz not null default now()
);
create table if not exists public.lia_host_task_bonus (
    user_id uuid not null,
    day date not null,
    level integer not null default 0,
    bonus bigint not null default 0,
    points bigint not null default 0,
    minutes bigint not null default 0,
    created_at timestamptz not null default now(),
    primary key (user_id, day)
);
alter table public.lia_host_task_daily
    enable row level security;
alter table public.lia_host_task_presence
    enable row level security;
alter table public.lia_host_task_gift_events
    enable row level security;
alter table public.lia_host_task_bonus
    enable row level security;
revoke all on public.lia_host_task_daily
    from public, anon, authenticated;
revoke all on public.lia_host_task_presence
    from public, anon, authenticated;
revoke all on public.lia_host_task_gift_events
    from public, anon, authenticated;
revoke all on public.lia_host_task_bonus
    from public, anon, authenticated;

-- 2) Mensagem oficial pessoal (bonus so pra quem bateu a meta)
alter table public.official_messages
    add column if not exists recipient_id uuid;
create index if not exists official_messages_recipient_idx
    on public.official_messages (recipient_id, created_at desc);
drop policy if exists "lia_official_public_select"
    on public.official_messages;
create policy "lia_official_public_select"
    on public.official_messages for select to anon, authenticated
    using (active = true
        and (recipient_id is null
            or recipient_id = auth.uid()));

-- 3) Config do Admin (slug) com padroes da previa
create or replace function public.lia_host_task_config()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
    v_body text;
    v_cfg jsonb := '{}'::jsonb;
    v_padrao jsonb := jsonb_build_object(
        'enabled', true,
        'show_coin', true,
        'video_min', 120,
        'audio_min', 180,
        'luck_pct', 5,
        'exclusive_pct', 70,
        'pay_time', '00:10',
        'message', 'Parabéns por completar {pontos} pontos '
            || 'de Presente da Sorte e {minutos} minutos de '
            || 'duração ontem! Você recebeu {cristais} '
            || 'cristais. A recompensa foi creditada em '
            || 'sua conta.',
        'goals', jsonb_build_array(
            jsonb_build_object('label',
                'Fazer live por 120 minutos.',
                'minutes', 120, 'kind', 'video'),
            jsonb_build_object('label',
                'Fazer live de áudio / Subir no áudio por '
                || '180 minutos.',
                'minutes', 180, 'kind', 'audio')),
        'levels', jsonb_build_array(
            jsonb_build_object('goal', 150000, 'bonus', 10000),
            jsonb_build_object('goal', 300000, 'bonus', 13000)));
begin
    select body into v_body
      from public.announcements
     where slug = 'tarefa_host_config' and active = true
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
    if jsonb_typeof(v_cfg) <> 'object' then
        v_cfg := '{}'::jsonb;
    end if;
    return v_padrao || v_cfg;
end;
$$;
revoke all on function public.lia_host_task_config()
    from public, anon, authenticated;

-- 4) Bonus do dia anterior (idempotente por usuario/dia)
create or replace function public.lia_host_task_process(
    p_user uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
    v_cfg jsonb := public.lia_host_task_config();
    v_now timestamp := (now() at time zone 'America/Sao_Paulo');
    v_today date := v_now::date;
    v_pay time := make_time(
        least(23, greatest(0, coalesce(
            nullif(split_part(coalesce(v_cfg ->> 'pay_time',
                '00:10'), ':', 1), '')::integer, 0))),
        least(59, greatest(0, coalesce(
            nullif(split_part(coalesce(v_cfg ->> 'pay_time',
                '00:10'), ':', 2), '')::integer, 10))),
        0);
    v_day date;
    r record;
    v_dur_ok boolean;
    v_level integer;
    v_bonus bigint;
    v_minutes bigint;
    v_inserted uuid;
    v_msg text;
    v_paid jsonb := '[]'::jsonb;
begin
    if coalesce((v_cfg ->> 'enabled')::boolean, true) = false
    then
        return jsonb_build_object('paid', v_paid);
    end if;
    for v_day in
        select d::date
          from generate_series(v_today - 7, v_today - 1,
                interval '1 day') as d
    loop
        -- ontem so depois do horario; dias mais antigos ja
        -- processam na leitura (app abriu depois).
        if v_day = v_today - 1 and v_now::time < v_pay then
            continue;
        end if;
        select * into r
          from public.lia_host_task_daily
         where user_id = p_user and day = v_day;
        if not found then
            continue;
        end if;
        if exists (select 1 from public.lia_host_task_bonus
                    where user_id = p_user and day = v_day) then
            continue;
        end if;
        select coalesce(bool_or(
            case when g ->> 'kind' = 'audio'
                 then r.audio_min
                      >= coalesce((g ->> 'minutes')::bigint, 0)
                 else r.video_min
                      >= coalesce((g ->> 'minutes')::bigint, 0)
            end), false)
          into v_dur_ok
          from jsonb_array_elements(
              coalesce(v_cfg -> 'goals', '[]'::jsonb)) as g;
        select coalesce(max(idx), 0),
               coalesce((array_agg(
                   coalesce((lv ->> 'bonus')::bigint, 0)
                   order by idx desc))[1], 0)
          into v_level, v_bonus
          from jsonb_array_elements(
              coalesce(v_cfg -> 'levels', '[]'::jsonb))
              with ordinality as t(lv, idx)
         where r.luck_meta
               >= coalesce((lv ->> 'goal')::bigint, 0)
           and coalesce((lv ->> 'goal')::bigint, 0) > 0;
        v_minutes := r.video_min + r.audio_min;
        if not v_dur_ok or v_level = 0 then
            v_bonus := 0;
            v_level := 0;
        end if;
        insert into public.lia_host_task_bonus
            (user_id, day, level, bonus, points, minutes)
        values (p_user, v_day, v_level, v_bonus,
                r.luck_points, v_minutes)
        on conflict (user_id, day) do nothing
        returning user_id into v_inserted;
        if v_inserted is not null and v_bonus > 0 then
            update public.profiles
               set diamonds = coalesce(diamonds, 0) + v_bonus
             where id = p_user;
            v_msg := coalesce(nullif(v_cfg ->> 'message', ''),
                'Parabéns por completar {pontos} pontos de '
                || 'Presente da Sorte e {minutos} minutos de '
                || 'duração ontem! Você recebeu {cristais} '
                || 'cristais. A recompensa foi creditada em '
                || 'sua conta.');
            v_msg := replace(v_msg, '{pontos}',
                replace(to_char(r.luck_points, 'FM999G999G999G999'), ',', '.'));
            v_msg := replace(v_msg, '{minutos}',
                replace(to_char(v_minutes, 'FM999G999G999G999'), ',', '.'));
            v_msg := replace(v_msg, '{cristais}',
                replace(to_char(v_bonus, 'FM999G999G999G999'), ',', '.'));
            insert into public.official_messages
                (title, body, active, recipient_id)
            values ('Tarefa de Salário do Host', v_msg, true,
                    p_user);
            v_paid := v_paid || jsonb_build_object(
                'day', v_day, 'level', v_level,
                'bonus', v_bonus);
        end if;
        v_inserted := null;
    end loop;
    return jsonb_build_object('paid', v_paid);
end;
$$;
revoke all on function public.lia_host_task_process(uuid)
    from public, anon, authenticated;

-- 5) Status do dia (processa bonus pendente na leitura)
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
begin
    if v_user is null then
        raise exception 'Sessão expirada. Entre novamente.';
    end if;
    v_paid := public.lia_host_task_process(v_user);
    select * into r
      from public.lia_host_task_daily
     where user_id = v_user and day = v_today;
    return jsonb_build_object(
        'config', public.lia_host_task_config(),
        'day', v_today,
        'paid', coalesce(v_paid -> 'paid', '[]'::jsonb),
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

-- 6) Heartbeat de duracao (1 min, sem duplicar)
create or replace function public.lia_host_task_heartbeat(
    p_mode text)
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
    v_add integer := 0;
begin
    if v_user is null then
        raise exception 'Sessão expirada. Entre novamente.';
    end if;
    if p_mode not in ('video', 'audio') then
        raise exception 'Modo inválido.';
    end if;
    select last_at into v_last
      from public.lia_host_task_presence
     where user_id = v_user
     for update;
    if v_last is null then
        -- primeiro heartbeat chega apos 60s no app
        v_add := 1;
        insert into public.lia_host_task_presence
            (user_id, last_at, last_mode)
        values (v_user, now(), p_mode)
        on conflict (user_id) do update
            set last_at = excluded.last_at,
                last_mode = excluded.last_mode;
    elsif now() - v_last >= interval '50 seconds' then
        v_add := 1;
        update public.lia_host_task_presence
           set last_at = now(), last_mode = p_mode
         where user_id = v_user;
    end if;
    if v_add = 1 then
        insert into public.lia_host_task_daily as d
            (user_id, day, video_min, audio_min)
        values (v_user, v_today,
            case when p_mode = 'video' then 1 else 0 end,
            case when p_mode = 'audio' then 1 else 0 end)
        on conflict (user_id, day) do update
            set video_min = d.video_min
                + case when p_mode = 'video' then 1 else 0 end,
              audio_min = d.audio_min
                + case when p_mode = 'audio' then 1 else 0 end;
    end if;
    perform public.lia_host_task_process(v_user);
    return jsonb_build_object('ok', true, 'added', v_add);
end;
$$;
revoke all on function public.lia_host_task_heartbeat(text)
    from public, anon;
grant execute on function public.lia_host_task_heartbeat(text)
    to authenticated;

-- 7) Presente jogado: sorte % na meta, exclusivo % carteira.
--    Trigger le a linha como json (sem depender de coluna
--    opcional) e o catalogo gifts pelo id ou nome.
create or replace function public.lia_host_task_gift_trg()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
    v_row jsonb := to_jsonb(NEW);
    v_cfg jsonb := public.lia_host_task_config();
    v_receiver uuid;
    v_gift_id uuid;
    v_kind text;
    v_total bigint;
    v_points bigint;
    v_credit bigint := 0;
    v_day date;
    v_key text;
    v_inserted text;
begin
  begin
    if coalesce((v_cfg ->> 'enabled')::boolean, true) = false
    then
        return NEW;
    end if;
    begin
        v_receiver := nullif(v_row ->> 'receiver_id', '')::uuid;
    exception when others then
        return NEW;
    end;
    if v_receiver is null then
        return NEW;
    end if;
    begin
        v_gift_id := nullif(v_row ->> 'gift_id', '')::uuid;
    exception when others then
        v_gift_id := null;
    end;
    select case
             when coalesce(g.is_luck, false)
                  or g.category in ('sorte', 'megasorte')
                 then 'sorte'
             when g.category = 'exclusivo' then 'exclusivo'
             else null end
      into v_kind
      from public.gifts g
     where (v_gift_id is not null and g.id = v_gift_id)
        or (v_gift_id is null
            and nullif(v_row ->> 'gift_name', '') is not null
            and g.name = v_row ->> 'gift_name')
     limit 1;
    if v_kind is null then
        return NEW;
    end if;
    v_total := coalesce(
        nullif(v_row ->> 'total_coins', '')::bigint,
        nullif(v_row ->> 'points_awarded', '')::bigint, 0);
    v_points := coalesce(
        nullif(v_row ->> 'points_awarded', '')::bigint,
        v_total);
    if v_total <= 0 then
        return NEW;
    end if;
    v_day := (coalesce(
        nullif(v_row ->> 'created_at', '')::timestamptz, now())
        at time zone 'America/Sao_Paulo')::date;
    v_key := coalesce(nullif(v_row ->> 'id', ''),
        md5(v_row::text));
    if v_kind = 'sorte' then
        v_credit := floor(v_total
            * coalesce((v_cfg ->> 'luck_pct')::numeric, 5)
            / 100)::bigint;
    else
        v_credit := floor(v_total
            * coalesce((v_cfg ->> 'exclusive_pct')::numeric, 70)
            / 100)::bigint;
    end if;
    insert into public.lia_host_task_gift_events
        (tx_key, receiver_id, kind, total_coins, credited, day)
    values (v_key, v_receiver, v_kind, v_total, v_credit, v_day)
    on conflict (tx_key) do nothing
    returning tx_key into v_inserted;
    if v_inserted is null then
        return NEW;
    end if;
    insert into public.lia_host_task_daily as d
        (user_id, day, luck_points, luck_meta, luck_crystals,
         exclusive_crystals)
    values (v_receiver, v_day,
        case when v_kind = 'sorte' then v_points else 0 end,
        case when v_kind = 'sorte' then v_credit else 0 end,
        case when v_kind = 'sorte' then v_credit else 0 end,
        case when v_kind = 'exclusivo' then v_credit else 0 end)
    on conflict (user_id, day) do update
        set luck_points = d.luck_points
            + case when v_kind = 'sorte' then v_points else 0 end,
          luck_meta = d.luck_meta
            + case when v_kind = 'sorte' then v_credit else 0 end,
          luck_crystals = d.luck_crystals
            + case when v_kind = 'sorte' then v_credit else 0 end,
          exclusive_crystals = d.exclusive_crystals
            + case when v_kind = 'exclusivo'
                   then v_credit else 0 end;
    if v_kind = 'exclusivo' and v_credit > 0 then
        update public.profiles
           set diamonds = coalesce(diamonds, 0) + v_credit
         where id = v_receiver;
    end if;
  exception when others then
    -- contabilizar nunca pode quebrar o envio do presente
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

commit;
