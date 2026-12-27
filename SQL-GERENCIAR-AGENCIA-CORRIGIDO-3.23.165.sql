-- ============================================================
-- Lia Live — GERENCIAR AGENCIA CORRIGIDO 3.23.165 (271)
-- Substitui o SQL-GERENCIAR-AGENCIA-3.23.112.sql (291 linhas),
-- NUNCA executado. Correcao de 2026-12-27: o original, na
-- secao 2, preenchia lia_code de toda agencia existente com
-- uma sequencia nova (a partir de 100001). Como o app prefere
-- o lia_code gravado, isso TROCARIA o ID publico ja divulgado
-- (AGENCIA LIVEON 276375, derivado estavel/marcador na
-- descricao) por outro numero. Esta versao NAO atribui ID
-- novo a nenhuma agencia existente: so copia pra coluna o ID
-- que ja esta no marcador da descricao, quando houver, e
-- deixa o resto como esta (o app mostra o derivado e o dono,
-- ao abrir Gerenciar, grava esse mesmo numero na coluna).
-- Mantem o resto do original: colunas do formulario, pedidos
-- do painel, mensagens Admin <-> agencia, adicionar/remover
-- host pelo dono e a porcentagem da agencia (padrao 10%
-- sorte + 10% exclusivo, controlada no Admin pelo slug
-- agencias_config) creditada nos cristais (diamonds) do dono.
-- Idempotente. Executar SOMENTE com autorizacao do Marcio
-- ("Pode rodar o SQL corrigido"), arquivo exato, uma vez.
-- Sem ele, adicionar/remover host pelo RPC e o credito dos
-- 10% da agencia nao estao garantidos.
-- ============================================================

begin;

-- 1) Colunas do formulario de criacao (3.23.111)
alter table public.agencies
    add column if not exists lia_code bigint,
    add column if not exists logo_url text,
    add column if not exists contact_type text,
    add column if not exists contact_phone text,
    add column if not exists hosts_count integer default 0,
    add column if not exists invite_code text,
    add column if not exists experience text,
    add column if not exists proof_url text;

-- 2) ID da agencia: PRESERVAR o ID publico atual.
-- Nada de sequencia/default: nenhuma agencia existente ganha
-- numero novo. So copia pra coluna o ID de 6 numeros que ja
-- esta gravado no marcador da descricao (o mesmo que o app
-- mostra hoje, ex.: AGENCIA LIVEON 276375). Agencia sem
-- marcador fica com lia_code nulo e o app continua mostrando
-- o derivado estavel do UUID, gravando esse mesmo numero na
-- coluna quando o dono abrir Gerenciar Agencia.
update public.agencies
   set lia_code = (regexp_match(description,
       'ID agência: ([0-9]{6})'))[1]::bigint
 where (lia_code is null or lia_code < 100000
        or lia_code > 999999)
   and description ~ 'ID agência: [0-9]{6}';
-- Indice unico so se nao houver ID repetido; com repetido,
-- indice comum (o SQL nao pode falhar nem trocar ID de
-- ninguem por causa de duplicidade antiga).
do $$
begin
    if exists (select 1 from public.agencies
                where lia_code is not null
                group by lia_code having count(*) > 1) then
        execute 'create index if not exists '
            || 'agencies_lia_code_idx '
            || 'on public.agencies (lia_code)';
    else
        execute 'create unique index if not exists '
            || 'agencies_lia_code_unique '
            || 'on public.agencies (lia_code)';
    end if;
end $$;

-- 3) Porcentagem controlada no Admin (padrao 10 + 10)
insert into public.announcements (slug, title, body, active)
values ('agencias_config', 'Agências — porcentagem',
        '{"version":1,"enabled":true,"percent":10,'
        || '"sorte_pct":10,"exclusivo_pct":10}', true)
on conflict (slug) do nothing;

-- 4) Pedidos do painel da agencia
create table if not exists public.agency_panel_requests (
    id uuid primary key default gen_random_uuid(),
    agency_id uuid not null references public.agencies(id),
    host_id uuid,
    type text not null check (type in
        ('banir','destaque','trafego')),
    reason text not null default '',
    status text not null default 'pending'
        check (status in ('pending','accepted','rejected')),
    created_by uuid default auth.uid(),
    created_at timestamptz not null default now()
);
create index if not exists agency_panel_requests_idx
    on public.agency_panel_requests (status, created_at);
alter table public.agency_panel_requests
    enable row level security;
revoke all on public.agency_panel_requests from anon;
grant select, insert, update
    on public.agency_panel_requests to authenticated;
drop policy if exists "lia_agency_panel_owner_insert"
    on public.agency_panel_requests;
create policy "lia_agency_panel_owner_insert"
    on public.agency_panel_requests for insert
    to authenticated
    with check (exists (select 1 from public.agencies a
        where a.id = agency_id and a.owner_id = auth.uid()));
drop policy if exists "lia_agency_panel_owner_select"
    on public.agency_panel_requests;
create policy "lia_agency_panel_owner_select"
    on public.agency_panel_requests for select
    to authenticated
    using (exists (select 1 from public.agencies a
        where a.id = agency_id and a.owner_id = auth.uid())
        or exists (select 1 from public.profiles p
            where p.id = auth.uid() and p.role = 'admin'));
drop policy if exists "lia_agency_panel_admin_update"
    on public.agency_panel_requests;
create policy "lia_agency_panel_admin_update"
    on public.agency_panel_requests for update
    to authenticated
    using (exists (select 1 from public.profiles p
        where p.id = auth.uid() and p.role = 'admin'))
    with check (exists (select 1 from public.profiles p
        where p.id = auth.uid() and p.role = 'admin'));

-- 5) Mensagens Admin <-> painel da agencia
create table if not exists public.agency_messages (
    id uuid primary key default gen_random_uuid(),
    agency_id uuid not null references public.agencies(id),
    sender text not null default 'admin'
        check (sender in ('admin','agencia')),
    title text not null default 'Administrativo',
    body text not null check (length(btrim(body)) > 0),
    created_by uuid default auth.uid(),
    created_at timestamptz not null default now()
);
create index if not exists agency_messages_idx
    on public.agency_messages (agency_id, created_at desc);
alter table public.agency_messages enable row level security;
revoke all on public.agency_messages from anon;
grant select, insert on public.agency_messages
    to authenticated;
drop policy if exists "lia_agency_msg_select"
    on public.agency_messages;
create policy "lia_agency_msg_select"
    on public.agency_messages for select to authenticated
    using (exists (select 1 from public.agencies a
        where a.id = agency_id and a.owner_id = auth.uid())
        or exists (select 1 from public.profiles p
            where p.id = auth.uid()
              and (p.role = 'admin' or p.agency_id = agency_id)));
drop policy if exists "lia_agency_msg_insert"
    on public.agency_messages;
create policy "lia_agency_msg_insert"
    on public.agency_messages for insert to authenticated
    with check (
        (sender = 'admin' and exists
            (select 1 from public.profiles p
              where p.id = auth.uid() and p.role = 'admin'))
        or (sender = 'agencia' and exists
            (select 1 from public.agencies a
              where a.id = agency_id and a.owner_id = auth.uid())));

-- 6) Adicionar / remover host pelo dono da agencia
create or replace function public.lia_agencia_adicionar_host(
    p_agency_id uuid, p_host_id uuid)
returns jsonb language plpgsql security definer
set search_path = public as $$
begin
    if not exists (select 1 from public.agencies
        where id = p_agency_id and owner_id = auth.uid()
          and status = 'active') then
        raise exception 'Só o dono da agência ativa adiciona hosts.';
    end if;
    update public.profiles set agency_id = p_agency_id
     where id = p_host_id;
    if not found then raise exception 'Host não encontrado.'; end if;
    return jsonb_build_object('ok', true);
end; $$;
revoke all on function
    public.lia_agencia_adicionar_host(uuid, uuid)
    from public, anon;
grant execute on function
    public.lia_agencia_adicionar_host(uuid, uuid)
    to authenticated;

create or replace function public.lia_agencia_remover_host(
    p_agency_id uuid, p_host_id uuid)
returns jsonb language plpgsql security definer
set search_path = public as $$
begin
    if not exists (select 1 from public.agencies
        where id = p_agency_id and owner_id = auth.uid()) then
        raise exception 'Só o dono da agência remove hosts.';
    end if;
    if p_host_id = auth.uid() then
        raise exception 'O dono não se remove da própria agência.';
    end if;
    update public.profiles set agency_id = null
     where id = p_host_id and agency_id = p_agency_id;
    return jsonb_build_object('ok', true);
end; $$;
revoke all on function
    public.lia_agencia_remover_host(uuid, uuid)
    from public, anon;
grant execute on function
    public.lia_agencia_remover_host(uuid, uuid)
    to authenticated;

-- 7) Porcentagem da agencia nos cristais do dono.
-- Fonte do ganho do host: lia_host_task_gift_events.credited
-- (cristais que o host ganhou: sorte 5%, exclusivo 70%).
-- Agencia recebe sorte_pct/exclusivo_pct desse ganho, uma
-- unica vez por evento (delta guardado no ledger).
create table if not exists public.agency_crystal_ledger (
    tx_key text primary key,
    agency_id uuid not null,
    owner_id uuid not null,
    host_id uuid not null,
    kind text not null,
    host_crystals bigint not null default 0,
    agency_crystals bigint not null default 0,
    created_at timestamptz not null default now()
);
alter table public.agency_crystal_ledger
    enable row level security;
revoke all on public.agency_crystal_ledger
    from anon, authenticated;

create or replace function public.lia_agencia_credita_pct()
returns trigger language plpgsql security definer
set search_path = public as $$
declare
    v_cfg jsonb := '{}'::jsonb;
    v_body text;
    v_pct numeric := 10;
    v_agency uuid;
    v_owner uuid;
    v_novo bigint := 0;
    v_antigo bigint := 0;
    v_delta bigint := 0;
begin
    begin
        select p.agency_id, a.owner_id into v_agency, v_owner
          from public.profiles p
          join public.agencies a on a.id = p.agency_id
         where p.id = new.receiver_id and a.status = 'active';
        if v_agency is null or v_owner is null
           or v_owner = new.receiver_id then
            return new;
        end if;
        select body into v_body from public.announcements
         where slug = 'agencias_config' and active = true
         limit 1;
        if v_body is not null and btrim(v_body) <> '' then
            begin
                v_cfg := v_body::jsonb;
                if jsonb_typeof(v_cfg) = 'string' then
                    v_cfg := (v_cfg #>> '{}')::jsonb;
                end if;
            exception when others then v_cfg := '{}'::jsonb;
            end;
        end if;
        if coalesce((v_cfg ->> 'enabled')::boolean, true)
           = false then
            return new;
        end if;
        v_pct := greatest(0, coalesce(
            (v_cfg ->> case when new.kind = 'exclusivo'
                then 'exclusivo_pct' else 'sorte_pct' end)::numeric,
            (v_cfg ->> 'percent')::numeric, 10));
        v_novo := floor(coalesce(new.credited, 0)
                        * v_pct / 100)::bigint;
        select agency_crystals into v_antigo
          from public.agency_crystal_ledger
         where tx_key = new.tx_key for update;
        if not found then
            insert into public.agency_crystal_ledger
                (tx_key, agency_id, owner_id, host_id, kind,
                 host_crystals, agency_crystals)
            values (new.tx_key, v_agency, v_owner,
                    new.receiver_id, new.kind,
                    coalesce(new.credited, 0), v_novo);
            v_delta := v_novo;
        else
            update public.agency_crystal_ledger
               set agency_crystals = v_novo,
                   host_crystals = coalesce(new.credited, 0)
             where tx_key = new.tx_key;
            v_delta := v_novo - coalesce(v_antigo, 0);
        end if;
        if v_delta <> 0 then
            update public.profiles
               set diamonds = greatest(0,
                   coalesce(diamonds, 0) + v_delta)
             where id = v_owner;
        end if;
    exception when others then
        null; -- nunca quebra o presente/meta do host
    end;
    return new;
end; $$;
revoke all on function public.lia_agencia_credita_pct()
    from public, anon, authenticated;
drop trigger if exists lia_agencia_pct_trg
    on public.lia_host_task_gift_events;
create trigger lia_agencia_pct_trg
    after insert or update of credited
    on public.lia_host_task_gift_events
    for each row execute function public.lia_agencia_credita_pct();

commit;

-- Conferencia (opcional):
-- select lia_code, name, status from public.agencies
--  order by lia_code;  -- todos com 6 numeros
-- select slug, body from public.announcements
--  where slug = 'agencias_config';
-- select * from public.agency_crystal_ledger
--  order by created_at desc limit 10;
