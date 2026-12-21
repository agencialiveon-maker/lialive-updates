-- Lia Live 3.23.69 (175) + Admin 3.10.36 (99)
-- Metodo de saque com Pais/Canal/Nome/Chave pix/CPF-CNPJ.
-- Idempotente. NAO executado ainda: depende da autorizacao
-- do Marcio. Sem ele, o app aprova pelo caminho atual e
-- avisa que Pais/CPF ficam so no aparelho.
begin;

alter table public.saque_facial_vinculos
  add column if not exists pais text not null default 'Brasil';
alter table public.saque_facial_vinculos
  add column if not exists canal text not null default 'PIX';
alter table public.saque_facial_vinculos
  add column if not exists cpf_cnpj text not null default '';

-- Status do proprio usuario passa a devolver os campos.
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
        'pais', coalesce(nullif(trim(v.pais), ''), 'Brasil'),
        'canal', coalesce(nullif(trim(v.canal), ''), 'PIX'),
        'cpf_cnpj', coalesce(v.cpf_cnpj, ''),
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

-- Enviar metodo (ja vinculada) com os campos novos.
create or replace function public.lia_saque_facial_enviar_campos(
    p_pix_name text, p_pix_key text,
    p_pais text, p_canal text, p_cpf_cnpj text,
    p_provider_ref text default '', p_modo text default 'guiado')
returns jsonb language plpgsql security definer
set search_path = public as $$
declare
    v_user uuid := auth.uid();
    v_doc text := regexp_replace(coalesce(p_cpf_cnpj, ''),
                                 '[^0-9]', '', 'g');
    v_out jsonb;
begin
    if v_user is null then
        raise exception 'Entre com sua conta para sacar.';
    end if;
    if length(v_doc) not in (11, 14) then
        raise exception 'Confira o CPF/CNPJ.';
    end if;
    v_out := public.lia_saque_facial_enviar(
        p_pix_name, p_pix_key, p_provider_ref, p_modo);
    if coalesce((v_out->>'ok')::boolean, false) then
        update public.saque_facial_vinculos set
            pais = coalesce(nullif(trim(p_pais), ''), 'Brasil'),
            canal = coalesce(nullif(trim(p_canal), ''), 'PIX'),
            cpf_cnpj = v_doc,
            updated_at = now()
         where user_id = v_user;
    end if;
    return v_out;
end; $$;
revoke all on function public.lia_saque_facial_enviar_campos(
    text, text, text, text, text, text, text) from public, anon;
grant execute on function public.lia_saque_facial_enviar_campos(
    text, text, text, text, text, text, text) to authenticated;

-- Enviar metodo com facial nova (embedding) + campos novos.
create or replace function public.lia_saque_facial_enviar_emb_campos(
    p_pix_name text, p_pix_key text,
    p_pais text, p_canal text, p_cpf_cnpj text,
    p_embedding jsonb)
returns jsonb language plpgsql security definer
set search_path = public as $$
declare
    v_user uuid := auth.uid();
    v_doc text := regexp_replace(coalesce(p_cpf_cnpj, ''),
                                 '[^0-9]', '', 'g');
    v_out jsonb;
    v_old jsonb; v_sim double precision;
    i integer; v_dot double precision := 0;
    v_na double precision := 0; v_nb double precision := 0;
    v_a double precision; v_b double precision;
begin
    if v_user is null then
        raise exception 'Entre com sua conta para sacar.';
    end if;
    if length(v_doc) not in (11, 14) then
        raise exception 'Confira o CPF/CNPJ.';
    end if;
    -- Facial toda vez que modificar: se ja ha facial vinculada,
    -- o rosto novo precisa ser o mesmo (cosine >= 0.60); rosto
    -- diferente nao aprova a troca nem troca foto/embedding.
    select embedding into v_old from public.saque_facial_vinculos
     where user_id = v_user
       and facial_status in ('vinculada','vinculada_guiada');
    if v_old is not null and p_embedding is not null
       and jsonb_typeof(p_embedding) = 'array'
       and jsonb_array_length(p_embedding) = 128 then
        for i in 0..127 loop
            v_a := (p_embedding->>i)::double precision;
            v_b := (v_old->>i)::double precision;
            v_dot := v_dot + v_a*v_b;
            v_na := v_na + v_a*v_a;
            v_nb := v_nb + v_b*v_b;
        end loop;
        if v_na > 0 and v_nb > 0 then
            v_sim := v_dot / sqrt(v_na * v_nb);
            if v_sim < 0.60 then
                perform public.lia_saque_facial_hist(v_user, v_user,
                  'facial_diferente_modificar',
                  jsonb_build_object('similaridade',
                      round(v_sim::numeric, 3)));
                return jsonb_build_object('ok', false,
                  'code', 'facial_diferente',
                  'message', 'Rosto diferente da facial vinculada a esta conta. Método não alterado; solicite ao administrativo.');
            end if;
        end if;
    end if;
    v_out := public.lia_saque_facial_enviar_emb(
        p_pix_name, p_pix_key, p_embedding);
    if coalesce((v_out->>'ok')::boolean, false) then
        update public.saque_facial_vinculos set
            pais = coalesce(nullif(trim(p_pais), ''), 'Brasil'),
            canal = coalesce(nullif(trim(p_canal), ''), 'PIX'),
            cpf_cnpj = v_doc,
            updated_at = now()
         where user_id = v_user;
    end if;
    return v_out;
end; $$;
revoke all on function public.lia_saque_facial_enviar_emb_campos(
    text, text, text, text, text, jsonb) from public, anon;
grant execute on function public.lia_saque_facial_enviar_emb_campos(
    text, text, text, text, text, jsonb) to authenticated;

-- Admin ve pais/canal/CPF-CNPJ completos na lista facial.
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
                       coalesce(nullif(trim(v.pais),''),'Brasil')
                           as pais,
                       coalesce(nullif(trim(v.canal),''),'PIX')
                           as canal,
                       coalesce(v.cpf_cnpj,'') as cpf_cnpj,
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


-- Pedido de saque no Admin mostra o metodo completo.
create or replace function public.lia_admin_crystal_requests(
    p_limit integer default 50)
returns jsonb language plpgsql stable security definer
set search_path = public as $$
begin
    if auth.uid() is null or not public.lia_is_admin() then
        raise exception 'Só o administrador pode ver pedidos de saque.';
    end if;
    return coalesce((
        select jsonb_agg(to_jsonb(x) order by x.requested_at desc)
          from (select r.id, r.user_id, r.crystals, r.amount_cents,
                       r.pix_name, r.pix_key, r.status, r.admin_note,
                       r.requested_at, r.decided_at, r.paid_at,
                       coalesce(p.display_name, '') as display_name,
                       coalesce(p.username, '') as username,
                       coalesce(p.lia_id, 0) as lia_id,
                       coalesce(nullif(trim(v.pais),''),'Brasil')
                           as pais,
                       coalesce(nullif(trim(v.canal),''),'PIX')
                           as canal,
                       coalesce(v.cpf_cnpj, '') as cpf_cnpj,
                       coalesce(v.method_status,'sem_metodo')
                           as method_status,
                       coalesce(v.facial_status,'sem_facial')
                           as facial_status
                  from public.crystal_withdraw_requests r
                  left join public.profiles p on p.id = r.user_id
                  left join public.saque_facial_vinculos v
                    on v.user_id = r.user_id
                 order by r.requested_at desc
                 limit greatest(1, least(coalesce(p_limit, 50), 200))) x),
        '[]'::jsonb);
end; $$;
revoke all on function public.lia_admin_crystal_requests(integer)
    from public, anon;
grant execute on function public.lia_admin_crystal_requests(integer)
    to authenticated;


-- Saque emitido automaticamente (sistema) com metodo aprovado.
create or replace function public.lia_crystal_withdraw_request(
    p_crystals bigint,
    p_pix_name text,
    p_pix_key text,
    p_idempotency_key text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
    v_user uuid := auth.uid();
    v_cfg jsonb := public.lia_saldo_config();
    v_per_unit bigint;
    v_cents_unit bigint;
    v_min bigint;
    v_max bigint;
    v_daily bigint;
    v_today bigint;
    v_amount bigint;
    v_crystal_balance bigint;
    v_existing public.crystal_withdraw_requests%rowtype;
    v_id uuid;
    v_auto boolean;
    v_metodo text;
    v_status text;
begin
    if v_user is null then
        raise exception 'Entre com sua conta para sacar.';
    end if;
    if not coalesce((v_cfg ->> 'enabled')::boolean, true)
       or not coalesce((v_cfg ->> 'crystals_enabled')::boolean, true)
       or not coalesce((v_cfg ->> 'withdraw_enabled')::boolean, true) then
        raise exception 'Saque desativado pelo administrativo.';
    end if;
    if length(trim(coalesce(p_pix_name, ''))) = 0
       or length(trim(coalesce(p_pix_key, ''))) = 0 then
        raise exception 'Preencha nome completo e chave Pix.';
    end if;
    v_per_unit := coalesce((v_cfg ->> 'withdraw_crystals_per_unit')::bigint, 50000);
    v_cents_unit := coalesce((v_cfg ->> 'withdraw_brl_cents_per_unit')::bigint, 2750);
    v_min := coalesce((v_cfg ->> 'withdraw_min_crystals')::bigint, 50000);
    v_max := coalesce((v_cfg ->> 'withdraw_max_crystals')::bigint, 10000000);
    v_daily := coalesce((v_cfg ->> 'withdraw_daily_max_crystals')::bigint, 10000000);
    if v_per_unit <= 0 then v_per_unit := 50000; end if;
    if coalesce(p_crystals, 0) < v_min then
        raise exception 'Saque mínimo de % cristais.', v_min;
    end if;
    if p_crystals > v_max then
        raise exception 'Saque máximo de % cristais por pedido.', v_max;
    end if;

    if nullif(trim(coalesce(p_idempotency_key, '')), '') is not null then
        select * into v_existing
          from public.crystal_withdraw_requests
         where user_id = v_user
           and idempotency_key = trim(p_idempotency_key);
        if found then
            select coalesce(diamonds,0)::bigint into v_crystal_balance
              from public.profiles where id = v_user;
            return jsonb_build_object('ok', true, 'already_done', true,
                'request_id', v_existing.id,
                'crystals', v_existing.crystals,
                'amount_cents', v_existing.amount_cents,
                'status', v_existing.status,
                'crystal_balance', v_crystal_balance);
        end if;
    end if;

    select coalesce(sum(crystals), 0) into v_today
      from public.crystal_withdraw_requests
     where user_id = v_user
       and status in ('pending','approved','paid')
       and (requested_at at time zone 'America/Sao_Paulo')::date
           = (now() at time zone 'America/Sao_Paulo')::date;
    if v_today + p_crystals > v_daily then
        raise exception 'Limite diário de saque de % cristais atingido.', v_daily;
    end if;

    perform set_config('app.internal_update', 'on', true);
    update public.profiles
       set diamonds = coalesce(diamonds, 0) - p_crystals
     where id = v_user
       and coalesce(diamonds, 0) >= p_crystals
     returning coalesce(diamonds,0)::bigint into v_crystal_balance;
    if v_crystal_balance is null then
        raise exception 'Cristais insuficientes.';
    end if;

    -- Emissao automatica no sistema (sem pagamento Pix
    -- automatico): metodo aprovado pela facial + interruptor
    -- withdraw_auto_emit no saldo_config (padrao ligado) =>
    -- pedido nasce 'approved' = Emitido, aguardando o Admin
    -- pagar e marcar Pago. Desligado => 'pending' (auditoria).
    v_auto := coalesce((v_cfg ->> 'withdraw_auto_emit')::boolean, true);
    select method_status into v_metodo
      from public.saque_facial_vinculos where user_id = v_user;
    v_status := case when v_auto
                      and coalesce(v_metodo, '') in
                          ('approved', 'manual_approved')
                     then 'approved' else 'pending' end;

    v_amount := (p_crystals * v_cents_unit) / v_per_unit;
    insert into public.crystal_withdraw_requests
        (user_id, crystals, amount_cents, crystals_per_unit,
         brl_cents_per_unit, pix_name, pix_key, status,
         decided_at, idempotency_key)
    values
        (v_user, p_crystals, v_amount, v_per_unit, v_cents_unit,
         trim(p_pix_name), trim(p_pix_key), v_status,
         case when v_status = 'approved' then now() else null end,
         nullif(trim(coalesce(p_idempotency_key, '')), ''))
    returning id into v_id;

    return jsonb_build_object('ok', true, 'already_done', false,
        'request_id', v_id, 'crystals', p_crystals,
        'amount_cents', v_amount, 'status', v_status,
        'emitido_automatico', v_status = 'approved',
        'crystal_balance', v_crystal_balance);
end;
$$;
revoke all on function public.lia_crystal_withdraw_request(bigint, text, text, text)
    from public, anon;
grant execute on function public.lia_crystal_withdraw_request(bigint, text, text, text)
    to authenticated;


-- Historico do cliente acompanha o saque (metodo mascarado).
create or replace function public.lia_crystal_history()
returns jsonb language plpgsql stable security definer
set search_path = public as $$
begin
    if auth.uid() is null then
        raise exception 'Entre com sua conta.';
    end if;
    return jsonb_build_object('ok', true,
        'exchanges', coalesce((
            select jsonb_agg(to_jsonb(x) order by x.created_at desc)
              from (select id, crystals, coins, rate, status, created_at
                      from public.crystal_exchange_orders
                     where user_id = auth.uid()
                     order by created_at desc limit 30) x),
            '[]'::jsonb),
        'withdrawals', coalesce((
            select jsonb_agg(to_jsonb(x) order by x.requested_at desc)
              from (select r.id, r.crystals, r.amount_cents, r.status,
                           r.requested_at, r.decided_at, r.paid_at,
                           coalesce(nullif(trim(v.pais),''),'Brasil')
                               || ' • '
                               || coalesce(nullif(trim(v.canal),''),'PIX')
                               || ' • ' || r.pix_name
                               || ' • chave ' || left(r.pix_key, 3)
                               || '***'
                               || case when length(coalesce(v.cpf_cnpj,'')) = 11
                                       then ' • CPF ***.***.***-'
                                            || right(v.cpf_cnpj, 2)
                                       when length(coalesce(v.cpf_cnpj,'')) = 14
                                       then ' • CNPJ **.***.***/****-'
                                            || right(v.cpf_cnpj, 2)
                                       else '' end
                               as metodo_mascarado
                      from public.crystal_withdraw_requests r
                      left join public.saque_facial_vinculos v
                        on v.user_id = r.user_id
                     where r.user_id = auth.uid()
                     order by r.requested_at desc limit 30) x),
            '[]'::jsonb));
end; $$;
revoke all on function public.lia_crystal_history() from public, anon;
grant execute on function public.lia_crystal_history() to authenticated;

commit;
