-- =====================================================================
-- Lia Live -- VIDEOS DE TODOS OS HOSTS NA ABA VIDEOS
-- (usuario 3.23.161 / Admin 3.10.121)
-- PREPARADO, NAO EXECUTADO. Executar so com autorizacao do Marcio
-- ("Pode rodar o SQL"), depois de conferir a secao 0. Nao rerodar
-- sem conferir o estado atual.
--
-- Pedido do Marcio (2026-12-26 18:50): "Pode preparar os videos
-- de todos os hosts na aba Videos" (excluir so quem postou).
--
-- App 267: a aba Videos le os slugs youtube_videos_<id> de todo
-- mundo em announcements (slug like 'youtube_videos_%', active),
-- junta com os meus videos locais, mostra o nome do host
-- (profiles_public) e so mostra "Excluir video" no meu card.
-- Postar/excluir continua gravando so no meu slug
-- (youtube_videos_<meu id>), como na 266.
--
-- Este SQL so garante a LEITURA dos slugs de videos por qualquer
-- conta logada (e anon), caso a RLS de announcements hoje so
-- deixe cada um ler o proprio slug. Nao muda escrita: ninguem
-- ganha permissao de alterar/apagar o slug de outro host.
-- SEM ESTE SQL: se announcements ja for legivel (configs do app
-- sao lidas assim), a 267 ja mostra todos; se a RLS barrar,
-- a aba segue mostrando so os meus ate autorizar.
-- =====================================================================
-- =====================================================================
-- 0) CONFERIR ANTES DE EXECUTAR (rodar e comparar)
-- =====================================================================
-- 0.1 Colunas de announcements (esperado: slug, body, active):
--   select column_name, data_type from information_schema.columns
--   where table_schema = 'public' and table_name = 'announcements'
--   order by ordinal_position;
--
-- 0.2 RLS ligada? e policies atuais de announcements:
--   select relname, relrowsecurity from pg_class
--   where relname = 'announcements';
--   select policyname, cmd, roles, qual, with_check
--   from pg_policies
--   where schemaname = 'public' and tablename = 'announcements';
--
-- 0.3 Quantos slugs de videos existem hoje (hosts com video):
--   select count(*) as slugs_videos from public.announcements
--   where slug like 'youtube_videos\_%' escape '\' and active;
-- =====================================================================

begin;

-- 1) Leitura dos slugs de videos do YouTube para todo mundo.
--    Policy aditiva (OR com as existentes): so SELECT, so nos
--    slugs youtube_videos_<id> ativos. Idempotente.
do $$
begin
    if not exists (
        select 1 from pg_policies
        where schemaname = 'public'
          and tablename = 'announcements'
          and policyname = 'videos_youtube_todos_leem'
    ) then
        create policy videos_youtube_todos_leem
            on public.announcements
            for select
            to anon, authenticated
            using (
                active
                and slug like 'youtube_videos\_%' escape '\'
            );
    end if;
end
$$;

commit;

-- =====================================================================
-- 2) CONFERIR DEPOIS (opcional, leitura)
-- =====================================================================
--   select policyname, cmd, roles, qual from pg_policies
--   where schemaname = 'public' and tablename = 'announcements'
--     and policyname = 'videos_youtube_todos_leem';
--   -- como conta comum (nao Admin), a aba Videos deve listar
--   -- videos postados por outra conta, sem botao Excluir neles.
--
-- 3) ROLLBACK (so se precisar desfazer):
--   drop policy if exists videos_youtube_todos_leem
--       on public.announcements;
-- =====================================================================
