-- Lia Live 3.23.73 (179) + Admin 3.10.37 (100)
-- Editar Perfil luxo: Sexo, Aniversario e Link na Bio VIP 10
-- + amigos online na Msg e ficar Off-line so VIP 10.
-- Idempotente. NAO executado ainda: falta autorizacao do Marcio.
-- Sem este SQL o app salva apelido/bio/local e avisa que os
-- campos novos aguardam ativacao; presenca nao grava.
begin;

-- 1) Colunas novas do perfil (Local reusa city existente)
alter table public.profiles
  add column if not exists gender text,
  add column if not exists birth_date date,
  add column if not exists bio_link text;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'profiles_gender_check'
      and conrelid = 'public.profiles'::regclass
  ) then
    alter table public.profiles
      add constraint profiles_gender_check
      check (gender is null or gender in
        ('Masculino', 'Feminino', 'Outro', 'Prefiro não dizer'));
  end if;
  if not exists (
    select 1 from pg_constraint
    where conname = 'profiles_bio_link_len_check'
      and conrelid = 'public.profiles'::regclass
  ) then
    alter table public.profiles
      add constraint profiles_bio_link_len_check
      check (bio_link is null or char_length(bio_link) <= 200);
  end if;
end $$;

-- 2) Config do Admin (slug perfil_msg_config) lida no servidor
create or replace function public.lia_perfil_msg_cfg()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_body text;
  v_cfg jsonb;
begin
  select body::text into v_body
  from public.announcements
  where slug = 'perfil_msg_config' and active = true
  limit 1;
  if v_body is null or btrim(v_body) = '' then
    return '{}'::jsonb;
  end if;
  begin
    v_cfg := v_body::jsonb;
  exception when others then
    begin
      v_cfg := (v_body #>> '{}')::jsonb;
    exception when others then
      return '{}'::jsonb;
    end;
  end;
  if jsonb_typeof(v_cfg) = 'string' then
    begin
      v_cfg := (v_cfg #>> '{}')::jsonb;
    exception when others then
      return '{}'::jsonb;
    end;
  end if;
  return coalesce(v_cfg, '{}'::jsonb);
end;
$$;

create or replace function public.lia_vip_ok(p_user_id uuid, p_minimo int)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(
    (select vip_level >= p_minimo
       and (vip_until is null or vip_until > now())
     from public.profiles
     where id = p_user_id),
    false);
$$;

-- 3) Trava do Link na Bio no servidor (nao so no app):
--    so grava bio_link novo com o recurso ligado no Admin
--    e VIP maior ou igual ao minimo configurado.
create or replace function public.lia_bio_link_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_cfg jsonb := public.lia_perfil_msg_cfg();
  v_minimo int := coalesce(
    nullif(v_cfg ->> 'link_bio_vip_minimo', '')::int, 10);
  v_liberado boolean := coalesce(
    nullif(v_cfg ->> 'link_bio_liberado', '')::boolean, true);
begin
  if new.bio_link is not null and btrim(new.bio_link) <> ''
     and (old.bio_link is distinct from new.bio_link) then
    if not v_liberado then
      raise exception 'Link na Bio desativado pelo administrador';
    end if;
    if not public.lia_vip_ok(new.id, v_minimo) then
      raise exception 'Exclusivo VIP %: so quem e VIP % pode colocar link na bio',
        v_minimo, v_minimo;
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists lia_bio_link_guard_trg on public.profiles;
create trigger lia_bio_link_guard_trg
  before update of bio_link on public.profiles
  for each row execute function public.lia_bio_link_guard();

-- 4) Link na bio de outra pessoa sem recriar profiles_public:
--    devolve o link so se ligado no Admin e dono com VIP ok.
create or replace function public.lia_bio_link(p_user_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_cfg jsonb := public.lia_perfil_msg_cfg();
  v_minimo int := coalesce(
    nullif(v_cfg ->> 'link_bio_vip_minimo', '')::int, 10);
  v_liberado boolean := coalesce(
    nullif(v_cfg ->> 'link_bio_liberado', '')::boolean, true);
  v_link text;
begin
  if not v_liberado then
    return jsonb_build_object('bio_link', null);
  end if;
  if not public.lia_vip_ok(p_user_id, v_minimo) then
    return jsonb_build_object('bio_link', null);
  end if;
  select nullif(btrim(bio_link), '') into v_link
  from public.profiles
  where id = p_user_id;
  return jsonb_build_object('bio_link', v_link);
end;
$$;

revoke all on function public.lia_bio_link(uuid) from public;
grant execute on function public.lia_bio_link(uuid) to authenticated;

-- 5) Presenca: amigos online na Msg + ficar Off-line VIP 10
create table if not exists public.lia_presence (
  user_id uuid primary key references public.profiles(id)
    on delete cascade,
  last_seen_at timestamptz not null default now(),
  hidden boolean not null default false
);

create index if not exists lia_presence_last_seen_idx
  on public.lia_presence (last_seen_at desc);

alter table public.lia_presence enable row level security;

drop policy if exists lia_presence_select on public.lia_presence;
create policy lia_presence_select
  on public.lia_presence
  for select
  to authenticated
  using (hidden = false or user_id = auth.uid());

drop policy if exists lia_presence_insert on public.lia_presence;
create policy lia_presence_insert
  on public.lia_presence
  for insert
  to authenticated
  with check (user_id = auth.uid());

drop policy if exists lia_presence_update on public.lia_presence;
create policy lia_presence_update
  on public.lia_presence
  for update
  to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid());

grant select, insert, update on public.lia_presence to authenticated;

-- Quem nao tem o VIP minimo nao fica invisivel: o servidor
-- forca hidden=false (inclusive se o VIP expirar depois).
create or replace function public.lia_presence_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_cfg jsonb := public.lia_perfil_msg_cfg();
  v_minimo int := coalesce(
    nullif(v_cfg ->> 'offline_vip_minimo', '')::int, 10);
begin
  if new.hidden and not public.lia_vip_ok(new.user_id, v_minimo) then
    new.hidden := false;
  end if;
  new.last_seen_at := now();
  return new;
end;
$$;

drop trigger if exists lia_presence_guard_trg on public.lia_presence;
create trigger lia_presence_guard_trg
  before insert or update on public.lia_presence
  for each row execute function public.lia_presence_guard();

commit;
