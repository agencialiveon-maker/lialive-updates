-- ============================================================
-- Lia Live — LIA LIVE WEB com login por QR Code (3.23.169)
-- O site mostra um QR Code temporario; o app ja logado escaneia
-- e confirma no celular; o site entra na MESMA conta com uma
-- sessao web propria, revogavel, sem nunca receber o token do
-- app (previa v2 aprovada pelo Marcio).
--
-- PREPARADO LOCALMENTE, NAO EXECUTADO. So rodar com autorizacao
-- do Marcio, o arquivo INTEIRO uma unica vez. Idempotente e
-- transacional: rodar de novo nao duplica nem troca nada.
-- Nenhum segredo embutido neste arquivo.
--
-- Seguranca:
--  * codigo do QR e codigo de consulta sao segredos aleatorios
--    gerados na Edge Function lia-web-qr; no banco fica SOMENTE
--    o hash sha256 (extensions.digest qualificado), nunca o
--    texto puro. O mesmo vale para o token da sessao web.
--  * codigo de uso unico, expira em ~60s (apos aprovar, ganha
--    +30s so para o site trocar pela sessao); troca atomica:
--    o mesmo codigo nunca gera duas sessoes.
--  * tabelas com RLS ligado, SEM policies publicas; grants so
--    para service_role. anon/authenticated nao leem nem escrevem.
--  * RPCs security definer com search_path fixo, execute so
--    para service_role (quem chama e a Edge Function; a
--    aprovacao exige JWT valido do app conferido la, e o
--    user_id aprovado vem do JWT, nunca do corpo do pedido).
-- ============================================================

-- 0) CONFERIR ANTES (somente leitura; se algo faltar, parar)
select column_name, data_type
from information_schema.columns
where table_schema = 'public' and table_name = 'profiles'
  and column_name in ('id','lia_id','display_name','username',
                      'avatar_url','status','coins')
order by column_name;

select column_name, data_type
from information_schema.columns
where table_schema = 'public' and table_name = 'rooms'
  and column_name in ('id','title','room_type','viewer_count',
                      'cover_url','host_id','is_official','status')
order by column_name;

select to_regclass('public.profiles') as profiles_ok,
       to_regclass('public.rooms') as rooms_ok,
       to_regclass('public.lia_web_qr_codigos') as qr_ja_existe,
       to_regclass('public.lia_web_sessoes') as sessoes_ja_existe;

select proname as digest_ok
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'extensions' and p.proname = 'digest';

begin;

create extension if not exists pgcrypto with schema extensions;

-- 1) CODIGOS QR TEMPORARIOS (uso unico, so hash no banco)
create table if not exists public.lia_web_qr_codigos (
  id uuid primary key default gen_random_uuid(),
  -- hash sha256 (hex) do segredo que vai DENTRO do QR Code;
  -- quem escaneia e o app logado. Nunca o texto puro.
  codigo_hash text not null unique,
  -- hash sha256 (hex) do segredo de consulta que fica so no
  -- navegador que pediu o QR (polling de estado + troca pela
  -- sessao). Separado do codigo: ver o QR nao basta para
  -- roubar a sessao, e consultar nao aprova nada.
  consulta_hash text not null unique,
  status text not null default 'aguardando'
    check (status in ('aguardando','aprovado','recusado',
                      'usado','expirado','cancelado')),
  -- dono da conta que aprovou no app (null ate aprovar)
  user_id uuid,
  criado_em timestamptz not null default now(),
  expira_em timestamptz not null default (now() + interval '60 seconds'),
  aprovado_em timestamptz,
  usado_em timestamptz,
  -- resumo do aparelho que pediu o QR, p/ tela de confirmacao
  -- no app ("Entrar no Lia Live Web?" + aparelho/IP resumido)
  ip_resumo text,
  user_agent_resumo text
);
create index if not exists lia_web_qr_codigos_expira_idx
  on public.lia_web_qr_codigos (expira_em);
create index if not exists lia_web_qr_codigos_ip_idx
  on public.lia_web_qr_codigos (ip_resumo, criado_em desc);

-- 2) SESSOES WEB REVOGAVEIS (token opaco proprio, so hash)
create table if not exists public.lia_web_sessoes (
  id uuid primary key default gen_random_uuid(),
  token_hash text not null unique,
  user_id uuid not null,
  origem text not null default 'qr',
  criado_em timestamptz not null default now(),
  expira_em timestamptz not null default (now() + interval '30 days'),
  ultimo_uso_em timestamptz,
  revogada_em timestamptz,
  ip_resumo text,
  user_agent_resumo text
);
create index if not exists lia_web_sessoes_user_idx
  on public.lia_web_sessoes (user_id, revogada_em);
create index if not exists lia_web_sessoes_expira_idx
  on public.lia_web_sessoes (expira_em);

alter table public.lia_web_qr_codigos enable row level security;
alter table public.lia_web_sessoes enable row level security;
-- Sem policies: com RLS ligado e sem policy, anon/authenticated
-- nao acessam nada. So a Edge Function (service_role) acessa.
revoke all on public.lia_web_qr_codigos from anon, authenticated;
revoke all on public.lia_web_sessoes from anon, authenticated;
grant select, insert, update, delete
  on public.lia_web_qr_codigos to service_role;
grant select, insert, update, delete
  on public.lia_web_sessoes to service_role;

-- 3) HASH (unico caminho: extensions.digest qualificado)
create or replace function public.lia_web_hash(p_texto text)
returns text
language sql stable security definer
set search_path = public, extensions
as $$
  select encode(extensions.digest(coalesce(p_texto, ''), 'sha256'), 'hex')
$$;
revoke all on function public.lia_web_hash(text)
  from public, anon, authenticated;
grant execute on function public.lia_web_hash(text) to service_role;

-- 4) LIMPEZA DE EXPIRADOS (chamada de leve ao criar codigo;
--    tambem pode ser rodada a mao / por cron depois)
create or replace function public.lia_web_limpar_expirados()
returns jsonb
language plpgsql security definer
set search_path = public, extensions
as $$
declare v_codigos int; v_sessoes int;
begin
  delete from public.lia_web_qr_codigos
  where expira_em < now() - interval '1 day'
     or (status in ('usado','recusado','cancelado')
         and criado_em < now() - interval '1 day');
  get diagnostics v_codigos = row_count;
  delete from public.lia_web_sessoes
  where expira_em < now() - interval '30 days'
     or (revogada_em is not null
         and revogada_em < now() - interval '30 days');
  get diagnostics v_sessoes = row_count;
  return jsonb_build_object('ok', true,
    'codigos_removidos', v_codigos,
    'sessoes_removidas', v_sessoes);
end $$;
revoke all on function public.lia_web_limpar_expirados()
  from public, anon, authenticated;
grant execute on function public.lia_web_limpar_expirados()
  to service_role;

-- 5) CRIAR CODIGO (site pede o QR; segredos nascem na funcao)
create or replace function public.lia_web_qr_criar(
  p_codigo text, p_consulta text,
  p_ip_resumo text, p_user_agent_resumo text)
returns jsonb
language plpgsql security definer
set search_path = public, extensions
as $$
declare v_id uuid; v_expira timestamptz; v_recentes int;
begin
  if length(coalesce(p_codigo, '')) < 32
     or length(coalesce(p_consulta, '')) < 32 then
    return jsonb_build_object('ok', false, 'erro', 'Codigo invalido');
  end if;
  -- trava simples contra enxurrada de QR do mesmo endereco
  select count(*) into v_recentes
  from public.lia_web_qr_codigos
  where ip_resumo is not distinct from nullif(p_ip_resumo, '')
    and criado_em > now() - interval '1 minute';
  if v_recentes >= 20 then
    return jsonb_build_object('ok', false,
      'erro', 'Muitos codigos pedidos. Aguarde um pouco.');
  end if;
  insert into public.lia_web_qr_codigos
    (codigo_hash, consulta_hash, ip_resumo, user_agent_resumo)
  values (public.lia_web_hash(p_codigo),
          public.lia_web_hash(p_consulta),
          nullif(left(coalesce(p_ip_resumo, ''), 64), ''),
          nullif(left(coalesce(p_user_agent_resumo, ''), 180), ''))
  returning id, expira_em into v_id, v_expira;
  -- limpeza oportunista, sem travar a criacao se falhar
  begin
    perform public.lia_web_limpar_expirados();
  exception when others then null;
  end;
  return jsonb_build_object('ok', true, 'id', v_id,
    'expira_em', v_expira, 'expira_segundos', 60);
end $$;
revoke all on function public.lia_web_qr_criar(text, text, text, text)
  from public, anon, authenticated;
grant execute on function public.lia_web_qr_criar(text, text, text, text)
  to service_role;

-- 6) ESTADO (polling do site, pelo segredo de consulta)
create or replace function public.lia_web_qr_estado(p_consulta text)
returns jsonb
language plpgsql security definer
set search_path = public, extensions
as $$
declare v public.lia_web_qr_codigos%rowtype;
begin
  select * into v from public.lia_web_qr_codigos
  where consulta_hash = public.lia_web_hash(p_consulta);
  if not found then
    return jsonb_build_object('ok', false, 'erro', 'Codigo nao encontrado');
  end if;
  if v.status in ('aguardando','aprovado') and v.expira_em <= now() then
    update public.lia_web_qr_codigos set status = 'expirado'
    where id = v.id;
    v.status := 'expirado';
  end if;
  return jsonb_build_object('ok', true, 'estado', v.status,
    'expira_em', v.expira_em,
    'segundos_restantes',
      greatest(0, floor(extract(epoch from (v.expira_em - now())))::int));
end $$;
revoke all on function public.lia_web_qr_estado(text)
  from public, anon, authenticated;
grant execute on function public.lia_web_qr_estado(text) to service_role;

-- 7) DETALHE P/ CONFIRMACAO NO APP (quem escaneou ve de onde
--    veio o pedido antes de aprovar; nao muda nada)
create or replace function public.lia_web_qr_detalhe(p_codigo text)
returns jsonb
language plpgsql security definer
set search_path = public, extensions
as $$
declare v public.lia_web_qr_codigos%rowtype;
begin
  select * into v from public.lia_web_qr_codigos
  where codigo_hash = public.lia_web_hash(p_codigo);
  if not found then
    return jsonb_build_object('ok', false, 'erro', 'Codigo nao encontrado');
  end if;
  if v.status in ('aguardando','aprovado') and v.expira_em <= now() then
    update public.lia_web_qr_codigos set status = 'expirado'
    where id = v.id;
    v.status := 'expirado';
  end if;
  return jsonb_build_object('ok', true, 'estado', v.status,
    'criado_em', v.criado_em, 'expira_em', v.expira_em,
    'ip_resumo', v.ip_resumo,
    'user_agent_resumo', v.user_agent_resumo);
end $$;
revoke all on function public.lia_web_qr_detalhe(text)
  from public, anon, authenticated;
grant execute on function public.lia_web_qr_detalhe(text) to service_role;

-- 8) APROVAR / RECUSAR (app logado; p_user_id vem do JWT
--    conferido na Edge Function, nunca do corpo do pedido)
create or replace function public.lia_web_qr_aprovar(
  p_codigo text, p_user_id uuid, p_aprovar boolean)
returns jsonb
language plpgsql security definer
set search_path = public, extensions
as $$
declare v public.lia_web_qr_codigos%rowtype; v_status text;
begin
  if p_user_id is null then
    return jsonb_build_object('ok', false, 'erro', 'Conta nao identificada');
  end if;
  select status into v_status from public.profiles where id = p_user_id;
  if not found then
    return jsonb_build_object('ok', false, 'erro', 'Conta nao encontrada');
  end if;
  if v_status in ('blocked','banned') then
    return jsonb_build_object('ok', false, 'erro', 'Conta nao pode entrar');
  end if;
  select * into v from public.lia_web_qr_codigos
  where codigo_hash = public.lia_web_hash(p_codigo)
  for update;
  if not found then
    return jsonb_build_object('ok', false, 'erro', 'Codigo nao encontrado');
  end if;
  if v.status <> 'aguardando' then
    return jsonb_build_object('ok', false,
      'erro', 'Codigo ja utilizado ou encerrado', 'estado', v.status);
  end if;
  if v.expira_em <= now() then
    update public.lia_web_qr_codigos set status = 'expirado'
    where id = v.id;
    return jsonb_build_object('ok', false,
      'erro', 'Codigo expirado. Gere um novo no site.',
      'estado', 'expirado');
  end if;
  if coalesce(p_aprovar, true) then
    update public.lia_web_qr_codigos
    set status = 'aprovado', user_id = p_user_id,
        aprovado_em = now(),
        -- janela curta p/ o site trocar pela sessao mesmo se a
        -- aprovacao aconteceu no ultimo segundo dos 60s
        expira_em = greatest(expira_em, now() + interval '30 seconds')
    where id = v.id;
    return jsonb_build_object('ok', true, 'estado', 'aprovado');
  else
    update public.lia_web_qr_codigos
    set status = 'recusado', user_id = p_user_id, aprovado_em = now()
    where id = v.id;
    return jsonb_build_object('ok', true, 'estado', 'recusado');
  end if;
end $$;
revoke all on function public.lia_web_qr_aprovar(text, uuid, boolean)
  from public, anon, authenticated;
grant execute on function public.lia_web_qr_aprovar(text, uuid, boolean)
  to service_role;

-- 9) TROCAR CODIGO APROVADO POR SESSAO WEB (uso unico, atomico:
--    o update condicional garante que so uma troca vence)
create or replace function public.lia_web_qr_trocar(
  p_consulta text, p_sessao text,
  p_ip_resumo text, p_user_agent_resumo text)
returns jsonb
language plpgsql security definer
set search_path = public, extensions
as $$
declare v_user uuid; v_expira timestamptz;
begin
  if length(coalesce(p_sessao, '')) < 32 then
    return jsonb_build_object('ok', false, 'erro', 'Sessao invalida');
  end if;
  update public.lia_web_qr_codigos
  set status = 'usado', usado_em = now()
  where consulta_hash = public.lia_web_hash(p_consulta)
    and status = 'aprovado'
    and expira_em > now()
    and user_id is not null
  returning user_id into v_user;
  if v_user is null then
    return jsonb_build_object('ok', false,
      'erro', 'Codigo nao aprovado, expirado ou ja usado');
  end if;
  insert into public.lia_web_sessoes
    (token_hash, user_id, ip_resumo, user_agent_resumo, ultimo_uso_em)
  values (public.lia_web_hash(p_sessao), v_user,
          nullif(left(coalesce(p_ip_resumo, ''), 64), ''),
          nullif(left(coalesce(p_user_agent_resumo, ''), 180), ''),
          now())
  returning expira_em into v_expira;
  return jsonb_build_object('ok', true, 'user_id', v_user,
    'sessao_expira_em', v_expira);
end $$;
revoke all on function public.lia_web_qr_trocar(text, text, text, text)
  from public, anon, authenticated;
grant execute on function public.lia_web_qr_trocar(text, text, text, text)
  to service_role;

-- 10) VALIDAR SESSAO WEB (perfil/saldo/lives pelo site)
create or replace function public.lia_web_sessao_validar(p_sessao text)
returns jsonb
language plpgsql security definer
set search_path = public, extensions
as $$
declare v public.lia_web_sessoes%rowtype;
begin
  select * into v from public.lia_web_sessoes
  where token_hash = public.lia_web_hash(p_sessao);
  if not found or v.revogada_em is not null or v.expira_em <= now() then
    return jsonb_build_object('ok', false, 'erro', 'Sessao invalida');
  end if;
  -- carimba o uso no maximo a cada 5 minutos (sem escrever a toa)
  if v.ultimo_uso_em is null
     or v.ultimo_uso_em < now() - interval '5 minutes' then
    update public.lia_web_sessoes set ultimo_uso_em = now()
    where id = v.id;
  end if;
  return jsonb_build_object('ok', true, 'user_id', v.user_id,
    'sessao_expira_em', v.expira_em);
end $$;
revoke all on function public.lia_web_sessao_validar(text)
  from public, anon, authenticated;
grant execute on function public.lia_web_sessao_validar(text)
  to service_role;

-- 11) SAIR (revoga so esta sessao web)
create or replace function public.lia_web_sessao_sair(p_sessao text)
returns jsonb
language plpgsql security definer
set search_path = public, extensions
as $$
begin
  update public.lia_web_sessoes set revogada_em = now()
  where token_hash = public.lia_web_hash(p_sessao)
    and revogada_em is null;
  return jsonb_build_object('ok', true);
end $$;
revoke all on function public.lia_web_sessao_sair(text)
  from public, anon, authenticated;
grant execute on function public.lia_web_sessao_sair(text)
  to service_role;

-- 12) SAIR DE TODOS OS APARELHOS (revoga todas as sessoes web
--     da conta; chamado pelo app logado ou pela propria web)
create or replace function public.lia_web_sessoes_sair_todos(
  p_user_id uuid)
returns jsonb
language plpgsql security definer
set search_path = public, extensions
as $$
declare v_n int;
begin
  if p_user_id is null then
    return jsonb_build_object('ok', false, 'erro', 'Conta nao identificada');
  end if;
  update public.lia_web_sessoes set revogada_em = now()
  where user_id = p_user_id and revogada_em is null;
  get diagnostics v_n = row_count;
  return jsonb_build_object('ok', true, 'sessoes_revogadas', v_n);
end $$;
revoke all on function public.lia_web_sessoes_sair_todos(uuid)
  from public, anon, authenticated;
grant execute on function public.lia_web_sessoes_sair_todos(uuid)
  to service_role;

commit;

-- Conferencia final (somente leitura)
select 'lia_live_web_qr_pronto' as resultado,
       to_regclass('public.lia_web_qr_codigos') as codigos,
       to_regclass('public.lia_web_sessoes') as sessoes,
       (select relrowsecurity from pg_class
        where oid = 'public.lia_web_qr_codigos'::regclass) as rls_codigos,
       (select relrowsecurity from pg_class
        where oid = 'public.lia_web_sessoes'::regclass) as rls_sessoes;
