-- Lia Live 3.23.64 (170) + Admin 3.10.32 (95)
-- Saque facial luxo: Modificar 1a vez pede autenticacao facial
-- (modelo da foto), metodo Pix aprovado AUTOMATICAMENTE no
-- servidor apos a verificacao, facial vinculada a UMA conta
-- (mesma facial em segunda conta = bloqueada), Admin (APK +
-- link) ve tudo e desvincula/troca. Provedor de prova de vida
-- configurado por campo no Admin; chave em tabela privada,
-- nunca devolvida a app nenhum. SEM foto crua: guarda so
-- hash da referencia do provedor + resultado + data/hora.
-- Idempotente. Rodar UMA vez, com autorizacao do Marcio.
-- Nao debita/credita nada ao rodar.

begin;

create extension if not exists pgcrypto;

-- ------------------------------------------------------------
-- Vinculo facial + metodo de saque aprovado (1 linha/conta)
-- ------------------------------------------------------------
create table if not exists public.saque_facial_vinculos (
    user_id uuid primary key,
    provider text not null default '',
    provider_ref_hash text,
    facial_status text not null default 'sem_facial'
        check (facial_status in
            ('sem_facial','vinculada','vinculada_guiada','bloqueada')),
    linked_at timestamptz,
    pix_name text not null default '',
    pix_key text not null default '',
    method_status text not null default 'sem_metodo'
        check (method_status in
            ('sem_metodo','pending_provider','approved',
             'manual_approved','rejected')),
    method_approved_at timestamptz,
    last_attempt_at timestamptz,
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now()
);
-- Uma facial por conta E a mesma facial nao entra em 2a conta.
create unique index if not exists saque_facial_ref_unica
    on public.saque_facial_vinculos (provider_ref_hash)
    where provider_ref_hash is not null;

create table if not exists public.saque_facial_historico (
    id uuid primary key default gen_random_uuid(),
    user_id uuid not null,
    actor_id uuid,
    action text not null,
    detail jsonb not null default '{}'::jsonb,
    created_at timestamptz not null default now()
);
create index if not exists saque_facial_hist_user_idx
    on public.saque_facial_historico (user_id, created_at desc);

-- Provedor (privado: chave nunca sai do servidor)
create table if not exists public.saque_facial_provider_private (
    id integer primary key check (id = 1),
    provider_name text not null default '',
    verify_url text not null default '',
    api_key text not null default '',
    guided_allowed boolean not null default false,
    require_provider boolean not null default true,
    exigir_facial_saque boolean not null default true,
    updated_by uuid,
    updated_at timestamptz not null default now()
);
insert into public.saque_facial_provider_private (id)
values (1) on conflict (id) do nothing;

alter table public.saque_facial_vinculos enable row level security;
alter table public.saque_facial_historico enable row level security;
alter table public.saque_facial_provider_private
    enable row level security;
revoke all on public.saque_facial_vinculos
    from public, anon, authenticated;
revoke all on public.saque_facial_historico
    from public, anon, authenticated;
revoke all on public.saque_facial_provider_private
    from public, anon, authenticated;
grant select on public.saque_facial_historico to authenticated;
drop policy if exists "lia_saque_facial_hist_select"
    on public.saque_facial_historico;
create policy "lia_saque_facial_hist_select"
    on public.saque_facial_historico for select to authenticated
    using (public.lia_is_admin() or user_id = auth.uid());

create or replace function public.lia_saque_facial_hist(
    p_user uuid, p_actor uuid, p_action text, p_detail jsonb)
returns void language sql security definer set search_path = public
as $$
    insert into public.saque_facial_historico
        (user_id, actor_id, action, detail)
    values (p_user, p_actor, p_action, coalesce(p_detail, '{}'::jsonb));
$$;
revoke all on function public.lia_saque_facial_hist(uuid, uuid, text, jsonb)
    from public, anon, authenticated;

-- Status para o proprio usuario (sem chave, sem hash).
create or replace function public.lia_saque_facial_status()
returns jsonb language plpgsql stable security definer
set search_path = public as $$
declare
    v_user uuid := auth.uid();
    v public.saque_facial_vinculos%rowtype;
    p public.saque_facial_provider_private%rowtype;
begin
    if v_user is null then
        raise exception 'Entre com sua conta para sacar.';
    end if;
    select * into v from public.saque_facial_vinculos
     where user_id = v_user;
    select * into p from public.saque_facial_provider_private
     where id = 1;
    return jsonb_build_object(
        'ok', true,
        'linked', coalesce(v.facial_status in
            ('vinculada','vinculada_guiada'), false),
        'facial_status', coalesce(v.facial_status, 'sem_facial'),
        'linked_at', v.linked_at,
        'method_status', coalesce(v.method_status, 'sem_metodo'),
        'pix_name', coalesce(v.pix_name, ''),
        'pix_key', coalesce(v.pix_key, ''),
        'provider_configured',
            coalesce(length(trim(p.provider_name)) > 0
                     and length(trim(p.api_key)) > 0, false),
        'provider_name', coalesce(p.provider_name, ''),
        'guided_allowed', coalesce(p.guided_allowed, false),
        'require_provider', coalesce(p.require_provider, true),
        'exigir_facial_saque', coalesce(p.exigir_facial_saque, true));
end; $$;
revoke all on function public.lia_saque_facial_status()
    from public, anon;
grant execute on function public.lia_saque_facial_status()
    to authenticated;

-- Enviar metodo apos a facial. Aprovacao AUTOMATICA no servidor
-- quando a verificacao vale (provedor ou guiada liberada no
-- Admin, ou facial ja vinculada). Sem provedor: metodo fica
-- pending_provider, visivel no Admin, sem aprovar sozinho.
create or replace function public.lia_saque_facial_enviar(
    p_pix_name text, p_pix_key text,
    p_provider_ref text default '', p_modo text default 'sem_provedor')
returns jsonb language plpgsql security definer
set search_path = public as $$
declare
    v_user uuid := auth.uid();
    v public.saque_facial_vinculos%rowtype;
    p public.saque_facial_provider_private%rowtype;
    v_hash text;
    v_outro uuid;
begin
    if v_user is null then
        raise exception 'Entre com sua conta para sacar.';
    end if;
    if length(trim(coalesce(p_pix_name, ''))) < 3
       or length(trim(coalesce(p_pix_key, ''))) < 3 then
        raise exception 'Preencha nome completo e chave Pix.';
    end if;
    select * into p from public.saque_facial_provider_private
     where id = 1 for update;
    insert into public.saque_facial_vinculos (user_id)
    values (v_user) on conflict (user_id) do nothing;
    select * into v from public.saque_facial_vinculos
     where user_id = v_user for update;

    if v.facial_status = 'bloqueada' then
        perform public.lia_saque_facial_hist(v_user, v_user,
            'tentativa_bloqueada', '{}'::jsonb);
        return jsonb_build_object('ok', false,
            'code', 'facial_bloqueada',
            'message', 'Facial bloqueada pelo administrativo. '
                       || 'Solicite ao administrativo.');
    end if;

    -- Ja vinculada: trocar metodo aprova na hora, sem facial nova.
    if v.facial_status in ('vinculada','vinculada_guiada') then
        update public.saque_facial_vinculos set
            pix_name = trim(p_pix_name), pix_key = trim(p_pix_key),
            method_status = 'approved',
            method_approved_at = now(), updated_at = now()
         where user_id = v_user;
        perform public.lia_saque_facial_hist(v_user, v_user,
            'metodo_aprovado_automatico',
            jsonb_build_object('ja_vinculada', true));
        return jsonb_build_object('ok', true,
            'method_status', 'approved', 'linked', true,
            'message', 'Método de saque aprovado automaticamente.');
    end if;

    if p_modo = 'provider' then
        if coalesce(length(trim(p.provider_name)), 0) = 0
           or coalesce(length(trim(p.api_key)), 0) = 0 then
            raise exception 'Provedor facial não configurado no Admin.';
        end if;
        if length(trim(coalesce(p_provider_ref, ''))) < 8 then
            raise exception 'Verificação facial incompleta.';
        end if;
        v_hash := encode(digest(trim(p_provider_ref), 'sha256'), 'hex');
        select user_id into v_outro
          from public.saque_facial_vinculos
         where provider_ref_hash = v_hash and user_id <> v_user;
        if v_outro is not null then
            update public.saque_facial_vinculos
               set last_attempt_at = now(), updated_at = now()
             where user_id = v_user;
            perform public.lia_saque_facial_hist(v_user, v_user,
                'facial_segunda_conta_bloqueada',
                jsonb_build_object('provider', p.provider_name));
            return jsonb_build_object('ok', false,
                'code', 'facial_outra_conta',
                'message', 'Facial já vinculada a outra conta. '
                           || 'Só uma facial por conta; solicite '
                           || 'ao administrativo.');
        end if;
        update public.saque_facial_vinculos set
            provider = p.provider_name, provider_ref_hash = v_hash,
            facial_status = 'vinculada', linked_at = now(),
            pix_name = trim(p_pix_name), pix_key = trim(p_pix_key),
            method_status = 'approved',
            method_approved_at = now(), updated_at = now()
         where user_id = v_user;
        perform public.lia_saque_facial_hist(v_user, v_user,
            'facial_vinculada_metodo_aprovado',
            jsonb_build_object('provider', p.provider_name));
        return jsonb_build_object('ok', true,
            'method_status', 'approved', 'linked', true,
            'message', 'Facial vinculada e método aprovado '
                       || 'automaticamente.');
    end if;

    if p_modo = 'guiado' then
        if not coalesce(p.guided_allowed, false) then
            raise exception 'Verificação guiada não liberada no Admin.';
        end if;
        v_hash := encode(digest('guiado:' || v_user::text, 'sha256'),
                         'hex');
        update public.saque_facial_vinculos set
            provider = 'guiada-aparelho', provider_ref_hash = v_hash,
            facial_status = 'vinculada_guiada', linked_at = now(),
            pix_name = trim(p_pix_name), pix_key = trim(p_pix_key),
            method_status = 'approved',
            method_approved_at = now(), updated_at = now()
         where user_id = v_user;
        perform public.lia_saque_facial_hist(v_user, v_user,
            'facial_guiada_metodo_aprovado', '{}'::jsonb);
        return jsonb_build_object('ok', true,
            'method_status', 'approved', 'linked', true,
            'message', 'Facial vinculada e método aprovado '
                       || 'automaticamente.');
    end if;

    -- Sem provedor: guarda o metodo para o Admin ver, sem aprovar.
    update public.saque_facial_vinculos set
        pix_name = trim(p_pix_name), pix_key = trim(p_pix_key),
        method_status = 'pending_provider',
        last_attempt_at = now(), updated_at = now()
     where user_id = v_user;
    perform public.lia_saque_facial_hist(v_user, v_user,
        'metodo_aguardando_provedor', '{}'::jsonb);
    return jsonb_build_object('ok', true,
        'method_status', 'pending_provider', 'linked', false,
        'message', 'Método enviado ao administrativo. Falta o '
                   || 'provedor facial para aprovar automaticamente.');
end; $$;
revoke all on function public.lia_saque_facial_enviar(text, text, text, text)
    from public, anon;
grant execute on function public.lia_saque_facial_enviar(text, text, text, text)
    to authenticated;

-- Admin ve tudo (APK + link, mesmo servidor).
create or replace function public.lia_admin_saque_facial_list(
    p_search text default '', p_limit integer default 30)
returns jsonb language plpgsql stable security definer
set search_path = public as $$
declare v_search text := trim(coalesce(p_search, ''));
begin
    if auth.uid() is null or not public.lia_is_admin() then
        raise exception 'Só o administrador pode ver o saque facial.';
    end if;
    if left(v_search, 1) = '@' then
        v_search := trim(substring(v_search from 2));
    end if;
    return coalesce((
        select jsonb_agg(to_jsonb(x) order by x.updated_at desc nulls last)
          from (select p.id as user_id,
                       coalesce(p.display_name,'') as display_name,
                       coalesce(p.username,'') as username,
                       coalesce(p.avatar_url,'') as avatar_url,
                       coalesce(p.lia_id,0) as lia_id,
                       coalesce(p.vip_level,0) as vip_level,
                       coalesce(p.coins,0) as coins,
                       coalesce(p.diamonds,0) as diamonds,
                       coalesce(v.facial_status,'sem_facial')
                           as facial_status,
                       coalesce(v.provider,'') as provider,
                       v.linked_at,
                       coalesce(v.pix_name,'') as pix_name,
                       coalesce(v.pix_key,'') as pix_key,
                       coalesce(v.method_status,'sem_metodo')
                           as method_status,
                       v.method_approved_at, v.last_attempt_at,
                       v.updated_at,
                       (select max(r.requested_at)
                          from public.crystal_withdraw_requests r
                         where r.user_id = p.id) as last_withdraw_at,
                       (select count(*) from public.saque_facial_historico h
                         where h.user_id = p.id
                           and h.action =
                               'facial_segunda_conta_bloqueada')
                           as blocked_attempts
                  from public.profiles p
                  left join public.saque_facial_vinculos v
                    on v.user_id = p.id
                 where v_search = ''
                    or position(lower(v_search)
                        in lower(coalesce(p.display_name,''))) > 0
                    or position(lower(v_search)
                        in lower(coalesce(p.username,''))) > 0
                    or position(v_search
                        in coalesce(p.lia_id::text,'')) > 0
                 order by v.updated_at desc nulls last,
                          coalesce(p.diamonds,0) desc
                 limit greatest(1, least(coalesce(p_limit,30),100))) x),
        '[]'::jsonb);
end; $$;
revoke all on function public.lia_admin_saque_facial_list(text, integer)
    from public, anon;
grant execute on function public.lia_admin_saque_facial_list(text, integer)
    to authenticated;

create or replace function public.lia_admin_saque_facial_historico(
    p_user_id uuid default null, p_limit integer default 30)
returns jsonb language plpgsql stable security definer
set search_path = public as $$
begin
    if auth.uid() is null or not public.lia_is_admin() then
        raise exception 'Só o administrador pode ver o histórico.';
    end if;
    return coalesce((
        select jsonb_agg(to_jsonb(x) order by x.created_at desc)
          from (select h.id, h.user_id, h.action, h.detail,
                       h.created_at,
                       coalesce(p.display_name,'') as display_name,
                       coalesce(p.lia_id,0) as lia_id
                  from public.saque_facial_historico h
                  left join public.profiles p on p.id = h.user_id
                 where p_user_id is null or h.user_id = p_user_id
                 order by h.created_at desc
                 limit greatest(1, least(coalesce(p_limit,30),100))) x),
        '[]'::jsonb);
end; $$;
revoke all on function
    public.lia_admin_saque_facial_historico(uuid, integer)
    from public, anon;
grant execute on function
    public.lia_admin_saque_facial_historico(uuid, integer)
    to authenticated;

-- Admin: aprovar metodo / desvincular (troca) / bloquear.
create or replace function public.lia_admin_saque_facial_action(
    p_user_id uuid, p_action text, p_reason text default '')
returns jsonb language plpgsql security definer
set search_path = public as $$
declare v public.saque_facial_vinculos%rowtype;
begin
    if auth.uid() is null or not public.lia_is_admin() then
        raise exception 'Só o administrador pode alterar a facial.';
    end if;
    if p_action not in ('aprovar_metodo','desvincular','bloquear',
                        'desbloquear','recusar_metodo') then
        raise exception 'Ação inválida.';
    end if;
    insert into public.saque_facial_vinculos (user_id)
    values (p_user_id) on conflict (user_id) do nothing;
    select * into v from public.saque_facial_vinculos
     where user_id = p_user_id for update;
    if p_action = 'aprovar_metodo' then
        if length(trim(v.pix_name)) < 3
           or length(trim(v.pix_key)) < 3 then
            raise exception 'Usuário ainda não enviou nome/chave Pix.';
        end if;
        update public.saque_facial_vinculos set
            method_status = 'manual_approved',
            method_approved_at = now(), updated_at = now()
         where user_id = p_user_id;
    elsif p_action = 'desvincular' then
        update public.saque_facial_vinculos set
            provider = '', provider_ref_hash = null,
            facial_status = 'sem_facial', linked_at = null,
            method_status = case when length(trim(pix_key)) >= 3
                                 then 'pending_provider'
                                 else 'sem_metodo' end,
            method_approved_at = null, updated_at = now()
         where user_id = p_user_id;
    elsif p_action = 'bloquear' then
        update public.saque_facial_vinculos set
            facial_status = 'bloqueada', updated_at = now()
         where user_id = p_user_id;
    elsif p_action = 'desbloquear' then
        update public.saque_facial_vinculos set
            facial_status = case when provider_ref_hash is not null
                                 then 'vinculada' else 'sem_facial' end,
            updated_at = now()
         where user_id = p_user_id;
    else
        update public.saque_facial_vinculos set
            method_status = 'rejected', updated_at = now()
         where user_id = p_user_id;
    end if;
    perform public.lia_saque_facial_hist(p_user_id, auth.uid(),
        'admin_' || p_action,
        jsonb_build_object('reason',
            left(trim(coalesce(p_reason,'')), 300)));
    select * into v from public.saque_facial_vinculos
     where user_id = p_user_id;
    return jsonb_build_object('ok', true, 'user_id', p_user_id,
        'facial_status', v.facial_status,
        'method_status', v.method_status);
end; $$;
revoke all on function
    public.lia_admin_saque_facial_action(uuid, text, text)
    from public, anon;
grant execute on function
    public.lia_admin_saque_facial_action(uuid, text, text)
    to authenticated;

-- Admin: provedor por campo (chave vazia mantem a atual;
-- a chave NUNCA volta para app nenhum, so o status).
create or replace function public.lia_admin_facial_provider_set(
    p_name text, p_url text, p_key text,
    p_guided boolean, p_require boolean, p_exigir boolean)
returns jsonb language plpgsql security definer
set search_path = public as $$
declare p public.saque_facial_provider_private%rowtype;
begin
    if auth.uid() is null or not public.lia_is_admin() then
        raise exception 'Só o administrador pode configurar o provedor.';
    end if;
    update public.saque_facial_provider_private set
        provider_name = trim(coalesce(p_name, '')),
        verify_url = trim(coalesce(p_url, '')),
        api_key = case when length(trim(coalesce(p_key,''))) > 0
                       then trim(p_key) else api_key end,
        guided_allowed = coalesce(p_guided, false),
        require_provider = coalesce(p_require, true),
        exigir_facial_saque = coalesce(p_exigir, true),
        updated_by = auth.uid(), updated_at = now()
     where id = 1
     returning * into p;
    return jsonb_build_object('ok', true,
        'provider_name', p.provider_name, 'verify_url', p.verify_url,
        'provider_configured',
            length(trim(p.provider_name)) > 0
            and length(trim(p.api_key)) > 0,
        'guided_allowed', p.guided_allowed,
        'require_provider', p.require_provider,
        'exigir_facial_saque', p.exigir_facial_saque);
end; $$;
revoke all on function public.lia_admin_facial_provider_set(
    text, text, text, boolean, boolean, boolean) from public, anon;
grant execute on function public.lia_admin_facial_provider_set(
    text, text, text, boolean, boolean, boolean) to authenticated;

create or replace function public.lia_admin_facial_provider_status()
returns jsonb language plpgsql stable security definer
set search_path = public as $$
declare p public.saque_facial_provider_private%rowtype;
begin
    if auth.uid() is null or not public.lia_is_admin() then
        raise exception 'Só o administrador pode ver o provedor.';
    end if;
    select * into p from public.saque_facial_provider_private
     where id = 1;
    return jsonb_build_object('ok', true,
        'provider_name', coalesce(p.provider_name, ''),
        'verify_url', coalesce(p.verify_url, ''),
        'provider_configured',
            coalesce(length(trim(p.provider_name)) > 0
                     and length(trim(p.api_key)) > 0, false),
        'guided_allowed', coalesce(p.guided_allowed, false),
        'require_provider', coalesce(p.require_provider, true),
        'exigir_facial_saque', coalesce(p.exigir_facial_saque, true));
end; $$;
revoke all on function public.lia_admin_facial_provider_status()
    from public, anon;
grant execute on function public.lia_admin_facial_provider_status()
    to authenticated;

-- Trava no servidor: saque so com metodo aprovado (quando o
-- Admin mantem "exigir facial" ligado). Desligar no Admin
-- libera o comportamento antigo na hora.
create or replace function public.lia_saque_facial_guard()
returns trigger language plpgsql security definer
set search_path = public as $$
declare
    v_exigir boolean;
    v_status text;
begin
    select exigir_facial_saque into v_exigir
      from public.saque_facial_provider_private where id = 1;
    if coalesce(v_exigir, true) then
        select method_status into v_status
          from public.saque_facial_vinculos
         where user_id = new.user_id;
        if coalesce(v_status, 'sem_metodo')
           not in ('approved','manual_approved') then
            raise exception 'Faça a autenticação facial e aprove o '
                'método de saque antes de sacar.';
        end if;
    end if;
    return new;
end; $$;
drop trigger if exists lia_saque_facial_guard_trg
    on public.crystal_withdraw_requests;
create trigger lia_saque_facial_guard_trg
    before insert on public.crystal_withdraw_requests
    for each row execute function public.lia_saque_facial_guard();

commit;

-- Conferencia (somente leitura):
-- select proname from pg_proc where proname like 'lia_%saque_facial%'
--    or proname like 'lia_admin_facial%';
-- select to_regclass('public.saque_facial_vinculos'),
--        to_regclass('public.saque_facial_historico'),
--        to_regclass('public.saque_facial_provider_private');
