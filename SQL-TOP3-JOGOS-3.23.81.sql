-- Top 3 dos Jogos (3.23.81): pontos reais de todos os jogos
-- somados no servidor, ranking hoje/semana/geral.
-- Executar uma vez no Supabase (SQL Editor), com autorizacao.
-- Nao apaga nem altera nenhum dado existente.

create table if not exists public.lia_game_points (
  user_id uuid primary key,
  total_points bigint not null default 0,
  day_points bigint not null default 0,
  day_date date,
  week_points bigint not null default 0,
  week_start date,
  updated_at timestamptz not null default now()
);

create table if not exists public.lia_game_points_events (
  event_id text primary key,
  user_id uuid not null,
  points integer not null,
  game text,
  created_at timestamptz not null default now()
);

create index if not exists lia_game_points_events_user_time
  on public.lia_game_points_events (user_id, created_at desc);

alter table public.lia_game_points enable row level security;
alter table public.lia_game_points_events enable row level security;

-- Sem policies de leitura/escrita direta: so as funcoes abaixo
-- (security definer) acessam as tabelas.

create or replace function public.lia_game_points_add(
  p_event_id text,
  p_points integer,
  p_game text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
  v_today date := (now() at time zone 'America/Sao_Paulo')::date;
  v_week date := date_trunc('week',
    (now() at time zone 'America/Sao_Paulo'))::date;
  v_inserted integer;
  v_recent integer;
begin
  if v_user is null then
    raise exception 'nao_autenticado';
  end if;
  if p_event_id is null or length(p_event_id) < 8
     or length(p_event_id) > 80 then
    raise exception 'evento_invalido';
  end if;
  if p_points is null or p_points <= 0 or p_points > 2000000 then
    raise exception 'pontos_invalidos';
  end if;

  select count(*) into v_recent
    from public.lia_game_points_events
   where user_id = v_user
     and created_at > now() - interval '1 minute';
  if v_recent >= 120 then
    raise exception 'muitos_eventos';
  end if;

  insert into public.lia_game_points_events
    (event_id, user_id, points, game)
  values (p_event_id, v_user, p_points, left(coalesce(p_game, ''), 60))
  on conflict (event_id) do nothing;
  get diagnostics v_inserted = row_count;

  if v_inserted = 0 then
    return jsonb_build_object('ok', true, 'duplicado', true);
  end if;

  insert into public.lia_game_points as t
    (user_id, total_points, day_points, day_date,
     week_points, week_start, updated_at)
  values (v_user, p_points, p_points, v_today,
          p_points, v_week, now())
  on conflict (user_id) do update set
    total_points = t.total_points + excluded.total_points,
    day_points = case when t.day_date = excluded.day_date
                      then t.day_points + excluded.day_points
                      else excluded.day_points end,
    day_date = excluded.day_date,
    week_points = case when t.week_start = excluded.week_start
                       then t.week_points + excluded.week_points
                       else excluded.week_points end,
    week_start = excluded.week_start,
    updated_at = now();

  return jsonb_build_object('ok', true, 'duplicado', false);
end;
$$;

create or replace function public.lia_game_top3(
  p_period text default 'geral'
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_today date := (now() at time zone 'America/Sao_Paulo')::date;
  v_week date := date_trunc('week',
    (now() at time zone 'America/Sao_Paulo'))::date;
  v_period text := case
    when p_period in ('hoje', 'semana', 'geral') then p_period
    else 'geral' end;
  v_top jsonb;
begin
  if auth.uid() is null then
    raise exception 'nao_autenticado';
  end if;

  select coalesce(jsonb_agg(row_to_json(r)::jsonb
           order by r.points desc, r.updated_at asc), '[]'::jsonb)
    into v_top
    from (
      select t.user_id,
             coalesce(nullif(p.display_name, ''), p.username,
                      'Jogador') as name,
             p.username,
             p.avatar_url,
             p.lia_id,
             (case v_period
                when 'hoje' then
                  case when t.day_date = v_today
                       then t.day_points else 0 end
                when 'semana' then
                  case when t.week_start = v_week
                       then t.week_points else 0 end
                else t.total_points end)::bigint as points,
             t.updated_at
        from public.lia_game_points t
        left join public.profiles_public p on p.id = t.user_id
       where (case v_period
                when 'hoje' then
                  case when t.day_date = v_today
                       then t.day_points else 0 end
                when 'semana' then
                  case when t.week_start = v_week
                       then t.week_points else 0 end
                else t.total_points end) > 0
       order by points desc, t.updated_at asc
       limit 3
    ) r;

  return jsonb_build_object(
    'ok', true,
    'period', v_period,
    'top', v_top,
    'server_time', now());
end;
$$;

revoke all on function public.lia_game_points_add(text, integer, text)
  from public, anon;
revoke all on function public.lia_game_top3(text)
  from public, anon;
grant execute on function public.lia_game_points_add(text, integer, text)
  to authenticated;
grant execute on function public.lia_game_top3(text)
  to authenticated;
