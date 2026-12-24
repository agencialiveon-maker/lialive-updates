-- =====================================================================
-- Lia Live — presente da sorte BVC CRUZ, 20 moedas (3.23.98 / 204)
-- PREPARADO, NAO EXECUTADO. Executar so com autorizacao do Marcio,
-- no SQL Editor do Supabase (projeto LiaLive).
--
-- Pedido do Marcio (2026-12-23 20:51): adicionar um presente da
-- sorte com a foto BVC CRUZ por 20 moedas, primeiro da grade,
-- selo NOVO (previa luxo aprovada 20:56). Arte embutida no APK
-- (assets/lialive/sorte-luxo/bvc-cruz-20.webp); este SQL so cria/
-- ajusta a LINHA do presente no catalogo (debito usa o preco do
-- banco). Sem ele, o app mostra o presente e oferece "Ativar
-- agora" (cria a linha pelo app, se o servidor permitir).
--
-- NAO mexe no exclusivo BVC CRUZ de 3.888 (category='exclusivo',
-- is_luck=false): todas as condicoes abaixo exigem presente da
-- sorte (is_luck=true ou category='sorte'/'megasorte').
-- Idempotente: rodar de novo nao duplica nem muda o preco.
-- =====================================================================

-- 0) CONFERIR ANTES (opcional): linhas BVC CRUZ atuais.
--   select id, name, price_coins, points, is_luck, category,
--          sort_order, active
--   from public.gifts where name = 'BVC CRUZ' order by sort_order;
-- Esperado antes: so o exclusivo (3888, exclusivo) ou nada.

-- 1) Ajusta a linha da sorte se ja existir (preco 20, ativa,
--    primeiro da grade da sorte: sort_order 100).
update public.gifts
   set price_coins = 20,
       points = 20,
       is_luck = true,
       active = true,
       sort_order = 100,
       category = 'sorte',
       tag = '🍀 SORTE'
 where name = 'BVC CRUZ'
   and (is_luck = true or category in ('sorte', 'megasorte'));

-- 2) Cria a linha da sorte se ainda nao existir.
insert into public.gifts
  (name, emoji, icon_url, price_coins, points, is_luck, active,
   sort_order, category, tag)
select 'BVC CRUZ', '👑', null, 20, 20, true, true, 100,
       'sorte', '🍀 SORTE'
where not exists (
  select 1 from public.gifts
   where name = 'BVC CRUZ'
     and (is_luck = true or category in ('sorte', 'megasorte'))
);

-- 3) VERIFICACAO (conferir o resultado): esperado 1 linha da
--    sorte (20, sorte, sort 100, ativa) + o exclusivo intacto
--    (3888, exclusivo), se ele ja tiver linha.
select id, name, price_coins, points, is_luck, category,
       sort_order, active
  from public.gifts
 where name = 'BVC CRUZ'
 order by sort_order;

-- =====================================================================
-- ROLLBACK (so se precisar desfazer; nao rodar junto):
--   update public.gifts set active = false
--    where name = 'BVC CRUZ'
--      and (is_luck = true or category in ('sorte', 'megasorte'));
-- O exclusivo BVC CRUZ nao e afetado pelo rollback.
-- =====================================================================
