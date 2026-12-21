-- Lia Live 3.23.65 (171) + Admin 3.10.34 (97)
-- Luxand (gratis, sem CPF/CNPJ) na Edge Function
-- saque-facial-luxand: app captura 1 frame com consentimento
-- e envia a Edge Function; ela le a chave privada guardada
-- pelo Admin (saque_facial_provider_private), chama Luxand
-- (liveness + search 1:N + enroll) e finaliza aqui.
-- Chave NUNCA vai ao app: funcoes abaixo so service_role.
-- Idempotente. Rodar UMA vez, com autorizacao do Marcio,
-- DEPOIS do SQL-SAQUE-FACIAL-3.23.64.sql (ja aplicado).
-- Nao debita/credita nada ao rodar.

begin;

-- Preset Luxand sem apagar token/toggles ja salvos.
update public.saque_facial_provider_private set
    provider_name = case when length(trim(provider_name)) = 0
                         then 'Luxand' else provider_name end,
    verify_url = case when length(trim(verify_url)) = 0
                      then 'https://api.luxand.cloud'
                      else verify_url end,
    updated_at = now()
 where id = 1;

-- Contexto para a Edge Function (inclui a chave: service_role
-- somente; anon/authenticated nao executam).
create or replace function public.lia_saque_facial_luxand_context(
    p_user uuid)
returns jsonb language plpgsql stable security definer
set search_path = public as $$
declare
    v public.saque_facial_vinculos%rowtype;
    p public.saque_facial_provider_private%rowtype;
begin
    select * into v from public.saque_facial_vinculos
     where user_id = p_user;
    select * into p from public.saque_facial_provider_private
     where id = 1;
    return jsonb_build_object(
        'facial_status', coalesce(v.facial_status, 'sem_facial'),
        'method_status', coalesce(v.method_status, 'sem_metodo'),
        'provider_name', coalesce(p.provider_name, ''),
        'verify_url', coalesce(p.verify_url, ''),
        'api_key', coalesce(p.api_key, ''),
        'guided_allowed', coalesce(p.guided_allowed, false),
        'require_provider', coalesce(p.require_provider, true),
        'exigir_facial_saque', coalesce(p.exigir_facial_saque, true));
end; $$;
revoke all on function
    public.lia_saque_facial_luxand_context(uuid)
    from public, anon, authenticated;
grant execute on function
    public.lia_saque_facial_luxand_context(uuid)
    to service_role;

-- Finaliza o resultado Luxand numa transacao.
-- p_outcome: 'aprovado' (person_uuid do enroll/reuso),
-- 'segunda_conta' (search achou outra conta), 'bloqueada'.
create or replace function public.lia_saque_facial_luxand_finalizar(
    p_user uuid, p_outcome text, p_person_uuid text,
    p_pix_name text, p_pix_key text, p_detail jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer
set search_path = public as $$
declare
    v public.saque_facial_vinculos%rowtype;
    v_hash text;
    v_outro uuid;
begin
    if length(trim(coalesce(p_pix_name, ''))) < 3
       or length(trim(coalesce(p_pix_key, ''))) < 3 then
        raise exception 'Preencha nome completo e chave Pix.';
    end if;
    insert into public.saque_facial_vinculos (user_id)
    values (p_user) on conflict (user_id) do nothing;
    select * into v from public.saque_facial_vinculos
     where user_id = p_user for update;

    if v.facial_status = 'bloqueada' then
        perform public.lia_saque_facial_hist(p_user, p_user,
            'tentativa_bloqueada', coalesce(p_detail, '{}'::jsonb));
        return jsonb_build_object('ok', false,
            'code', 'facial_bloqueada',
            'message', 'Facial bloqueada pelo administrativo. '
                       || 'Solicite ao administrativo.');
    end if;

    if p_outcome = 'segunda_conta' then
        update public.saque_facial_vinculos
           set last_attempt_at = now(), updated_at = now()
         where user_id = p_user;
        perform public.lia_saque_facial_hist(p_user, p_user,
            'facial_segunda_conta_bloqueada',
            coalesce(p_detail, '{}'::jsonb)
                || jsonb_build_object('provider', 'Luxand'));
        return jsonb_build_object('ok', false,
            'code', 'facial_outra_conta',
            'message', 'Facial já vinculada a outra conta. '
                       || 'Só uma facial por conta; solicite '
                       || 'ao administrativo.');
    end if;

    if p_outcome <> 'aprovado'
       or length(trim(coalesce(p_person_uuid, ''))) < 8 then
        raise exception 'Verificação facial incompleta.';
    end if;

    -- Ja vinculada nesta conta: aprova metodo sem trocar vinculo.
    if v.facial_status in ('vinculada','vinculada_guiada') then
        update public.saque_facial_vinculos set
            pix_name = trim(p_pix_name), pix_key = trim(p_pix_key),
            method_status = 'approved',
            method_approved_at = now(), updated_at = now()
         where user_id = p_user;
        perform public.lia_saque_facial_hist(p_user, p_user,
            'metodo_aprovado_automatico',
            jsonb_build_object('ja_vinculada', true,
                               'provider', 'Luxand'));
        return jsonb_build_object('ok', true,
            'method_status', 'approved', 'linked', true,
            'message', 'Método de saque aprovado automaticamente.');
    end if;

    v_hash := encode(digest('luxand:' || trim(p_person_uuid),
                            'sha256'), 'hex');
    select user_id into v_outro
      from public.saque_facial_vinculos
     where provider_ref_hash = v_hash and user_id <> p_user;
    if v_outro is not null then
        update public.saque_facial_vinculos
           set last_attempt_at = now(), updated_at = now()
         where user_id = p_user;
        perform public.lia_saque_facial_hist(p_user, p_user,
            'facial_segunda_conta_bloqueada',
            jsonb_build_object('provider', 'Luxand'));
        return jsonb_build_object('ok', false,
            'code', 'facial_outra_conta',
            'message', 'Facial já vinculada a outra conta. '
                       || 'Só uma facial por conta; solicite '
                       || 'ao administrativo.');
    end if;

    update public.saque_facial_vinculos set
        provider = 'Luxand', provider_ref_hash = v_hash,
        facial_status = 'vinculada', linked_at = now(),
        pix_name = trim(p_pix_name), pix_key = trim(p_pix_key),
        method_status = 'approved',
        method_approved_at = now(), updated_at = now()
     where user_id = p_user;
    perform public.lia_saque_facial_hist(p_user, p_user,
        'facial_vinculada_metodo_aprovado',
        coalesce(p_detail, '{}'::jsonb)
            || jsonb_build_object('provider', 'Luxand'));
    return jsonb_build_object('ok', true,
        'method_status', 'approved', 'linked', true,
        'message', 'Facial vinculada e método aprovado '
                   || 'automaticamente.');
end; $$;
revoke all on function public.lia_saque_facial_luxand_finalizar(
    uuid, text, text, text, text, jsonb)
    from public, anon, authenticated;
grant execute on function public.lia_saque_facial_luxand_finalizar(
    uuid, text, text, text, text, jsonb)
    to service_role;

commit;

-- Conferencia (somente leitura):
-- select proname from pg_proc
--  where proname like 'lia_saque_facial_luxand%';
-- select provider_name, verify_url,
--        length(api_key) > 0 as token_configurado
--   from public.saque_facial_provider_private where id = 1;
