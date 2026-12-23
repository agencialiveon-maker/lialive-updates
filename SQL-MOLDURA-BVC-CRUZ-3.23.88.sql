-- Moldura exclusiva BVC CRUZ (3.23.88): trava por ID no servidor.
-- Rodar UMA vez no Supabase com autorizacao do Marcio. Nao apaga
-- dados: cria a config padrao (ID vazio = ninguem compra, preco
-- 30.000) sem sobrescrever config ja salva, e substitui o
-- buy_accessory pelo mesmo de antes + trava da BVC CRUZ (so o
-- Lia ID liberado no Admin compra, preco/ativo da config).
-- O item na vitrine e gerado no Admin (botao Gerar a moldura
-- BVC CRUZ na aba Presentes > Loja de acessorios VIP).
begin;

insert into public.announcements (slug, title, body, active)
values ('accessory_shop_bvc_config', 'Moldura exclusiva BVC CRUZ',
        '{"lia_id":"","price_coins":30000,"enabled":true}', true)
on conflict (slug) do nothing;

-- Compra atomica: valida catalogo/VIP/saldo no servidor, debita uma vez,
-- grava inventario e equipa. Tocar duas vezes nao cobra duas vezes.
create or replace function public.buy_accessory(p_item_key text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
    v_user_id uuid := auth.uid();
    v_item jsonb;
    v_category text;
    v_price bigint;
    v_vip_required integer;
    v_coins bigint;
    v_vip_level integer;
    v_vip_until timestamptz;
    v_already boolean;
begin
    if v_user_id is null then
        raise exception 'Sessão expirada. Entre novamente.';
    end if;

    v_item := public.accessory_catalog_item(p_item_key);
    if v_item is null or coalesce((v_item ->> 'active')::boolean, true) = false then
        raise exception 'Item não encontrado ou inativo na loja.';
    end if;

    v_category := coalesce(v_item ->> 'category', 'frame');
    if v_category not in ('frame', 'vehicle', 'bubble') then
        raise exception 'Categoria inválida do item.';
    end if;
    v_price := greatest(0,
        coalesce((v_item ->> 'price_coins')::numeric, 0)::bigint);
    v_vip_required := greatest(0,
        coalesce((v_item ->> 'vip_level')::integer, 0));

    select coalesce(coins, 0)::bigint,
           coalesce(vip_level, 0),
           vip_until
    into v_coins, v_vip_level, v_vip_until
    from public.profiles
    where id = v_user_id
    for update;

    if not found then
        raise exception 'Perfil não encontrado.';
    end if;

    if v_vip_until is not null and v_vip_until <= now() then
        v_vip_level := 0;
    end if;
    if v_vip_level < v_vip_required then
        raise exception 'Item exclusivo VIP %. Seu VIP atual é %.',
            v_vip_required, v_vip_level;
    end if;

    -- Moldura exclusiva BVC CRUZ (3.23.88): so o Lia ID liberado
    -- no Admin (announcements slug=accessory_shop_bvc_config) compra;
    -- preco e ativo tambem vem da config. ID vazio = ninguem compra.
    if p_item_key = 'frame-bvc-cruz' then
        declare
            v_cfg jsonb;
            v_allowed text;
            v_my_lia bigint;
        begin
            select case when jsonb_typeof(to_jsonb(body)) = 'string'
                        then (to_jsonb(body) #>> '{}')::jsonb
                        else to_jsonb(body) end
            into v_cfg
            from public.announcements
            where slug = 'accessory_shop_bvc_config' and active = true
            limit 1;
            if v_cfg is not null
               and coalesce((v_cfg ->> 'enabled')::boolean, true) = false then
                raise exception 'Moldura BVC CRUZ desativada no administrativo.';
            end if;
            v_allowed := ltrim(coalesce(v_cfg ->> 'lia_id', ''), '0');
            select lia_id into v_my_lia
            from public.profiles where id = v_user_id;
            if v_allowed = '' or v_my_lia is null
               or v_my_lia::text <> v_allowed then
                raise exception 'Moldura exclusiva BVC CRUZ: só o ID liberado no administrativo pode comprar.';
            end if;
            if v_cfg is not null and v_cfg ? 'price_coins' then
                v_price := greatest(0,
                    coalesce((v_cfg ->> 'price_coins')::numeric, v_price)::bigint);
            end if;
        end;
    end if;

    select exists (
        select 1 from public.user_accessories
        where user_id = v_user_id and item_key = p_item_key
          and (expires_at is null or expires_at > now())
    ) into v_already;

    if v_already then
        update public.user_accessories
        set equipped = false
        where user_id = v_user_id and category = v_category and equipped;
        update public.user_accessories
        set equipped = true
        where user_id = v_user_id and item_key = p_item_key;
        return public.accessory_state(v_user_id)
            || jsonb_build_object('already_owned', true);
    end if;

    if v_coins < v_price then
        raise exception 'Saldo insuficiente: você tem % moedas e o item custa %.',
            v_coins, v_price;
    end if;

    update public.profiles
    set coins = coins - v_price
    where id = v_user_id and coins >= v_price;

    if not found then
        raise exception 'Saldo insuficiente para este item.';
    end if;

    update public.user_accessories
    set equipped = false
    where user_id = v_user_id and category = v_category and equipped;

    insert into public.user_accessories
        (user_id, item_key, category, price_paid, expires_at, equipped)
    values
        (v_user_id, p_item_key, v_category, v_price, null, true)
    on conflict (user_id, item_key) do update
        set category = excluded.category,
            price_paid = excluded.price_paid,
            acquired_at = now(),
            expires_at = null,
            equipped = true;

    return public.accessory_state(v_user_id)
        || jsonb_build_object('already_owned', false, 'price_paid', v_price);
end;
$$;

revoke all on function public.buy_accessory(text) from public;
revoke all on function public.buy_accessory(text) from anon;
grant execute on function public.buy_accessory(text) to authenticated;


commit;
