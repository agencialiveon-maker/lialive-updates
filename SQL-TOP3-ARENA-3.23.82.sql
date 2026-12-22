-- Top 3 Arena de Cristal (3.23.82): ranking da janela atual
-- (padrao 1 hora) que zera na virada, fila dos outros
-- jogadores e ranking final da janela anterior pro aviso.
-- Executar uma vez no Supabase (SQL Editor), com autorizacao.
-- Nao apaga nem altera nenhum dado existente; usa os eventos
-- ja guardados em lia_game_points_events (SQL da 3.23.81).

create index if not exists lia_game_points_events_time
  on public.lia_game_points_events (created_at desc);

create or replace function public.lia_game_ranking(
  p_mode text default 'janela',
  p_minutes integer default 60,
  p_limit integer default 30
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_mode text := case
    when p_mode in ('janela', 'hoje', 'semana', 'geral')
      then p_mode
    else 'janela' end;
  v_minutes integer := greatest(5, least(1440,
    coalesce(p_minutes, 60)));
  v_limit integer := greatest(3, least(50,
    coalesce(p_limit, 30)));
  v_span interval := make_interval(mins => v_minutes);
  v_start timestamptz := to_timestamp(
    floor(extract(epoch from now()) / (v_minutes * 60))
    * (v_minutes * 60));
  v_today date := (now() at time zone 'America/Sao_Paulo')::date;
  v_week date := date_trunc('week',
    (now() at time zone 'America/Sao_Paulo'))::date;
  v_top jsonb := '[]'::jsonb;
  v_prev jsonb := '[]'::jsonb;
begin
  if auth.uid() is null then
    raise exception 'nao_autenticado';
  end if;

  if v_mode = 'janela' then
    -- janela atual: so pontos ganhos nesta janela; na virada
    -- a janela muda e o ranking exibido zera de verdade
    select coalesce(jsonb_agg(row_to_json(r)::jsonb
             order by r.points desc, r.updated_at asc),
             '[]'::jsonb)
      into v_top
      from (
        select e.user_id,
               coalesce(nullif(p.display_name, ''), p.username,
                        'Jogador') as name,
               p.username,
               p.avatar_url,
               p.lia_id,
               sum(e.points)::bigint as points,
               max(e.created_at) as updated_at
          from public.lia_game_points_events e
          left join public.profiles_public p
            on p.id = e.user_id
         where e.created_at >= v_start
           and e.created_at < v_start + v_span
         group by e.user_id, p.display_name, p.username,
                  p.avatar_url, p.lia_id
        having sum(e.points) > 0
         order by points desc, updated_at asc
         limit v_limit
      ) r;

    -- janela anterior: ranking final pra mostrar pra todos
    -- (aviso do Top 1) antes de comecar tudo de novo
    select coalesce(jsonb_agg(row_to_json(r)::jsonb
             order by r.points desc, r.updated_at asc),
             '[]'::jsonb)
      into v_prev
      from (
        select e.user_id,
               coalesce(nullif(p.display_name, ''), p.username,
                        'Jogador') as name,
               p.username,
               p.avatar_url,
               p.lia_id,
               sum(e.points)::bigint as points,
               max(e.created_at) as updated_at
          from public.lia_game_points_events e
          left join public.profiles_public p
            on p.id = e.user_id
         where e.created_at >= v_start - v_span
           and e.created_at < v_start
         group by e.user_id, p.display_name, p.username,
                  p.avatar_url, p.lia_id
        having sum(e.points) > 0
         order by points desc, updated_at asc
         limit v_limit
      ) r;
  else
    -- zerar desligado no Admin: periodo hoje/semana/geral
    select coalesce(jsonb_agg(row_to_json(r)::jsonb
             order by r.points desc, r.updated_at asc),
             '[]'::jsonb)
      into v_top
      from (
        select t.user_id,
               coalesce(nullif(p.display_name, ''), p.username,
                        'Jogador') as name,
               p.username,
               p.avatar_url,
               p.lia_id,
               (case v_mode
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
         where (case v_mode
                  when 'hoje' then
                    case when t.day_date = v_today
                         then t.day_points else 0 end
                  when 'semana' then
                    case when t.week_start = v_week
                         then t.week_points else 0 end
                  else t.total_points end) > 0
         order by points desc, t.updated_at asc
         limit v_limit
      ) r;
  end if;

  return jsonb_build_object(
    'ok', true,
    'mode', v_mode,
    'top', v_top,
    'prev_top', v_prev,
    'window_start', v_start,
    'window_end', v_start + v_span,
    'server_time', now());
end;
$$;

revoke all on function public.lia_game_ranking(text, integer, integer)
  from public, anon;
grant execute on function public.lia_game_ranking(text, integer, integer)
  to authenticated;
