-- Lia Live 3.23.66 (172) + Admin 3.10.35 (98)
-- Foto facial privada no Admin: bucket saque-facial (privado),
-- caminho <user_id>/facial.jpg. Usuario envia/atualiza so a sua;
-- Admin le (signed URL) e apaga ao desvincular. Idempotente.
begin;
insert into storage.buckets (id, name, public)
values ('saque-facial','saque-facial',false)
on conflict (id) do update set public=false;
drop policy if exists "saque_facial_foto_insert" on storage.objects;
create policy "saque_facial_foto_insert" on storage.objects
  for insert to authenticated
  with check (bucket_id='saque-facial'
    and (storage.foldername(name))[1]=auth.uid()::text);
drop policy if exists "saque_facial_foto_update" on storage.objects;
create policy "saque_facial_foto_update" on storage.objects
  for update to authenticated
  using (bucket_id='saque-facial'
    and (storage.foldername(name))[1]=auth.uid()::text)
  with check (bucket_id='saque-facial'
    and (storage.foldername(name))[1]=auth.uid()::text);
drop policy if exists "saque_facial_foto_select" on storage.objects;
create policy "saque_facial_foto_select" on storage.objects
  for select to authenticated
  using (bucket_id='saque-facial'
    and (public.lia_is_admin()
      or (storage.foldername(name))[1]=auth.uid()::text));
drop policy if exists "saque_facial_foto_delete" on storage.objects;
create policy "saque_facial_foto_delete" on storage.objects
  for delete to authenticated
  using (bucket_id='saque-facial'
    and (public.lia_is_admin()
      or (storage.foldername(name))[1]=auth.uid()::text));
-- Garante facial guiada do sistema ligada, sem provedor.
update public.saque_facial_provider_private
   set guided_allowed=true, exigir_facial_saque=true,
       require_provider=false
 where id=1;
commit;
-- Embedding proprio (MobileFaceNet sob demanda): mesma facial
-- em 2a conta bloqueia automatico por cosine >= 0.60.
alter table public.saque_facial_vinculos
  add column if not exists embedding jsonb;
create or replace function public.lia_saque_facial_enviar_emb(
    p_pix_name text, p_pix_key text, p_embedding jsonb)
returns jsonb language plpgsql security definer
set search_path = public as $$
declare
    v_user uuid := auth.uid();
    v public.saque_facial_vinculos%rowtype;
    r record; v_sim double precision; v_best double precision := -1;
    i integer; v_dot double precision; v_na double precision;
    v_nb double precision; v_a double precision; v_b double precision;
begin
    if v_user is null then raise exception 'Entre com sua conta para sacar.'; end if;
    if length(trim(coalesce(p_pix_name,'')))<3
       or length(trim(coalesce(p_pix_key,'')))<3 then
        raise exception 'Preencha nome completo e chave Pix.'; end if;
    if p_embedding is null or jsonb_typeof(p_embedding)<>'array'
       or jsonb_array_length(p_embedding)<>128 then
        raise exception 'Facial nao reconhecida. Tente de novo.'; end if;
    insert into public.saque_facial_vinculos (user_id)
    values (v_user) on conflict (user_id) do nothing;
    select * into v from public.saque_facial_vinculos
     where user_id=v_user for update;
    if v.facial_status='bloqueada' then
        return jsonb_build_object('ok',false,'code','facial_bloqueada',
          'message','Facial bloqueada pelo administrativo. Solicite ao administrativo.');
    end if;
    for r in select user_id, embedding from public.saque_facial_vinculos
              where user_id<>v_user and embedding is not null
                and facial_status in ('vinculada','vinculada_guiada') loop
        v_dot:=0; v_na:=0; v_nb:=0;
        for i in 0..127 loop
            v_a:=(p_embedding->>i)::double precision;
            v_b:=(r.embedding->>i)::double precision;
            v_dot:=v_dot+v_a*v_b; v_na:=v_na+v_a*v_a; v_nb:=v_nb+v_b*v_b;
        end loop;
        if v_na>0 and v_nb>0 then
            v_sim:=v_dot/sqrt(v_na*v_nb);
            if v_sim>v_best then v_best:=v_sim; end if;
        end if;
    end loop;
    if v_best>=0.60 then
        update public.saque_facial_vinculos
           set last_attempt_at=now(), updated_at=now() where user_id=v_user;
        perform public.lia_saque_facial_hist(v_user,v_user,
          'facial_segunda_conta_bloqueada',
          jsonb_build_object('similaridade',round(v_best::numeric,3)));
        return jsonb_build_object('ok',false,'code','facial_outra_conta',
          'message','Facial já vinculada a outra conta. Só uma facial por conta; solicite ao administrativo.');
    end if;
    update public.saque_facial_vinculos set
        provider='sistema', embedding=p_embedding,
        facial_status='vinculada_guiada', linked_at=coalesce(linked_at,now()),
        pix_name=trim(p_pix_name), pix_key=trim(p_pix_key),
        method_status='approved', method_approved_at=now(), updated_at=now()
     where user_id=v_user;
    perform public.lia_saque_facial_hist(v_user,v_user,
      'facial_guiada_metodo_aprovado',
      jsonb_build_object('similaridade_max',round(greatest(v_best,0)::numeric,3)));
    return jsonb_build_object('ok',true,'method_status','approved','linked',true,
      'message','Facial vinculada e método aprovado automaticamente.');
end; $$;
revoke all on function public.lia_saque_facial_enviar_emb(text,text,jsonb)
    from public, anon;
grant execute on function public.lia_saque_facial_enviar_emb(text,text,jsonb)
    to authenticated;
create or replace function public.lia_saque_facial_limpa_emb()
returns trigger language plpgsql as $$
begin
    if new.facial_status='sem_facial' then new.embedding:=null; end if;
    return new;
end; $$;
drop trigger if exists lia_saque_facial_limpa_emb_trg
    on public.saque_facial_vinculos;
create trigger lia_saque_facial_limpa_emb_trg
    before update on public.saque_facial_vinculos
    for each row execute function public.lia_saque_facial_limpa_emb();
