-- =====================================================================
-- Lia Live -- SOLICITAR TRAFEGO PRO HOST FUNCIONANDO
-- (usuario 3.23.164 / Admin 3.10.124)
-- PREPARADO, NAO EXECUTADO. Executar so com autorizacao do Marcio
-- ("Pode rodar o SQL"), depois de conferir a secao 0. Nao rerodar
-- sem conferir o estado atual.
--
-- Pedido do Marcio (2026-12-27 04:09): "Solicitar trafego pro
-- host nao ta funcionando".
--
-- Causas achadas no app (corrigidas na 270, sem SQL): a leitura
-- do slug trafego_agencia_<host> ia anonima (announcements nao
-- le anonimo = vazio, mesma causa do banner de destaque na 230),
-- a sala conferia uma vez so ao entrar (ativar com a live aberta
-- nunca aparecia) e a gravacao falhava em silencio com aviso de
-- sucesso. A 270 le com token, reconfere a cada 20s, grava com
-- reserva na descricao da agencia e le de volta antes de avisar.
--
-- Este SQL garante a gravacao no servidor: RPC
-- lia_agencia_trafego(p_host_id) security definer que so o dono
-- da agencia do host (ou Admin) pode chamar, gravando o slug
-- trafego_agencia_<host> com inicio agora, expira em 6h e
-- publico 3000, mais a leitura do slug por conta logada/anon.
-- SEM ESTE SQL: a 270 ja funciona pelo slug direto + reserva;
-- com ele, a gravacao nao depende da permissao de escrita em
-- announcements da conta do dono.
-- =====================================================================
-- =====================================================================
-- 0) CONFERIR ANTES DE EXECUTAR (rodar e comparar)
-- =====================================================================
-- 0.1 Colunas esperadas (announcements: slug, title, body,
--     active; agencies: id, owner_id, description; profiles:
--     id, agency_id, role, display_name, username):
--   select table_name, column_name, data_type
--   from information_schema.columns
--   where table_schema = 'public'
--     and table_name in ('announcements','agencies','profiles')
--   order by table_name, ordinal_position;
--
-- 0.2 Policies atuais de announcements:
--   select policyname, cmd, roles, qual, with_check
--   from pg_policies
--   where schemaname = 'public' and tablename = 'announcements';
--
-- 0.3 Funcao ja existe? (esperado: nenhuma linha na 1a vez)
--   select proname, pg_get_function_identity_arguments(oid)
--   from pg_proc where proname = 'lia_agencia_trafego';
--
-- 0.4 Trafegos gravados hoje:
--   select slug, active, left(body, 120) as body
--   from public.announcements
--   where slug like 'trafego_agencia\_%' escape '\';
-- =====================================================================

begin;

-- 1) RPC do dono: grava/renova o trafego do host da agencia.
create or replace function public.lia_agencia_trafego(p_host_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
    v_uid uuid := auth.uid();
    v_agency uuid;
    v_owner uuid;
    v_nome text;
    v_role text;
    v_inicio bigint;
    v_cfg jsonb;
begin
    if v_uid is null then
        raise exception 'nao logado';
    end if;
    select p.agency_id,
           coalesce(nullif(p.display_name, ''), p.username, 'Host')
      into v_agency, v_nome
      from public.profiles p
     where p.id = p_host_id;
    if v_agency is null then
        raise exception 'host sem agencia';
    end if;
    select a.owner_id into v_owner
      from public.agencies a
     where a.id = v_agency;
    select p.role into v_role
      from public.profiles p
     where p.id = v_uid;
    if v_owner is distinct from v_uid
       and coalesce(v_role, '') <> 'admin' then
        raise exception 'so o dono da agencia pode solicitar trafego';
    end if;
    v_inicio := (extract(epoch from clock_timestamp()) * 1000)::bigint;
    v_cfg := jsonb_build_object(
        'host_id', p_host_id::text,
        'host_nome', v_nome,
        'agencia_id', v_agency::text,
        'publico', 3000,
        'inicio', v_inicio,
        'expira', v_inicio + 6 * 60 * 60 * 1000);
    insert into public.announcements (slug, title, body, active)
    values ('trafego_agencia_' || p_host_id::text,
            'Tráfego da agência', v_cfg::text, true)
    on conflict (slug) do update
        set title = excluded.title,
            body = excluded.body,
            active = true;
    return jsonb_build_object('ok', true, 'trafego', v_cfg);
end;
$$;

revoke all on function public.lia_agencia_trafego(uuid) from public;
revoke all on function public.lia_agencia_trafego(uuid) from anon;
grant execute on function public.lia_agencia_trafego(uuid)
    to authenticated;

-- 2) Leitura dos slugs de trafego (capa/For You/sala leem com
--    token; anon tambem, pra capa fora de login). So SELECT,
--    so nos slugs trafego_agencia_<host> ativos. Idempotente.
do $$
begin
    if not exists (
        select 1 from pg_policies
        where schemaname = 'public'
          and tablename = 'announcements'
          and policyname = 'trafego_agencia_todos_leem'
    ) then
        create policy trafego_agencia_todos_leem
            on public.announcements
            for select
            to anon, authenticated
            using (active and slug like 'trafego_agencia\_%' escape '\');
    end if;
end $$;

commit;
