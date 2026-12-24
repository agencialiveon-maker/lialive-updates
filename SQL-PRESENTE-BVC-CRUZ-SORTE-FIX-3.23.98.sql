-- =====================================================================
-- Lia Live — FIX presente da sorte BVC CRUZ, 20 moedas (3.23.98 / 204)
-- Autorizado pelo Marcio em 2026-12-23 21:48 ("Sim").
-- Executar no SQL Editor do Supabase (projeto LiaLive), uma vez.
--
-- Por que o SQL anterior falhou: a tabela public.gifts tem
-- unique no nome (gift_catalog_name_key) e ja existe o EXCLUSIVO
-- "BVC CRUZ" de 3.888 moedas. Inserir outro presente com o mesmo
-- nome viola a constraint (erro 23505) e nada foi cadastrado.
--
-- Correcao (caminho mais seguro, sem mexer no exclusivo e sem
-- remover/alterar a constraint de nome):
--   * a linha da sorte entra com nome INTERNO distinto,
--     'BVC CRUZ (Sorte)', so no banco;
--   * ela e identificada pela chave lia_key='sorte-bvc-cruz-20',
--     que e exatamente o que o app 204 procura
--     (NatalGift.luckDefForGift / catalogo: casa por
--     lia_key='sorte-'+key, e exibe nome/preco do catalogo novo:
--     "BVC CRUZ", 20 moedas, primeiro da grade, selo NOVO);
--   * a coluna lia_key e criada SE ainda nao existir
--     (aditiva, nullable, nao afeta nenhuma linha atual).
--
-- NAO mexe no exclusivo BVC CRUZ de 3.888: nenhuma instrucao
-- abaixo alcanca linha com category='exclusivo' / is_luck=false
-- sem a lia_key da sorte. Idempotente: rodar de novo nao duplica
-- nem muda o preco.
-- =====================================================================

-- 1) Coluna de chave interna (aditiva; no-op se ja existir).
alter table public.gifts
  add column if not exists lia_key text;

-- 2) Ajusta a linha da sorte se ela ja existir (por lia_key ou
--    pelo nome interno), garantindo preco 20 e primeiro lugar.
update public.gifts
   set name = 'BVC CRUZ (Sorte)',
       emoji = '👑',
       price_coins = 20,
       points = 20,
       is_luck = true,
       active = true,
       sort_order = 100,
       category = 'sorte',
       tag = '🍀 SORTE',
       lia_key = 'sorte-bvc-cruz-20'
 where lia_key = 'sorte-bvc-cruz-20'
    or (name = 'BVC CRUZ (Sorte)'
        and (is_luck = true or category in ('sorte', 'megasorte')));

-- 3) Cria a linha da sorte se ainda nao existir. O nome interno
--    distinto nao colide com o exclusivo "BVC CRUZ" (3.888).
insert into public.gifts
  (name, emoji, icon_url, price_coins, points, is_luck, active,
   sort_order, category, tag, lia_key)
select 'BVC CRUZ (Sorte)', '👑', null, 20, 20, true, true, 100,
       'sorte', '🍀 SORTE', 'sorte-bvc-cruz-20'
where not exists (
  select 1 from public.gifts
   where lia_key = 'sorte-bvc-cruz-20'
      or (name = 'BVC CRUZ (Sorte)'
          and (is_luck = true or category in ('sorte', 'megasorte')))
);

-- 4) Recarrega o cache de schema da API (coluna nova visivel
--    para o app ler lia_key no select=* do catalogo).
notify pgrst, 'reload schema';

-- 5) VERIFICACAO (conferir o resultado): esperado 2 linhas —
--    a da sorte (BVC CRUZ (Sorte), 20, sorte, sort 100, ativa,
--    lia_key sorte-bvc-cruz-20) e o exclusivo intacto
--    (BVC CRUZ, 3888, exclusivo).
select id, name, price_coins, points, is_luck, category,
       sort_order, active, lia_key
  from public.gifts
 where name like 'BVC CRUZ%'
    or lia_key = 'sorte-bvc-cruz-20'
 order by sort_order;

-- =====================================================================
-- ROLLBACK (so se precisar desfazer; nao rodar junto):
--   update public.gifts set active = false
--    where lia_key = 'sorte-bvc-cruz-20';
-- A coluna lia_key pode ficar (aditiva, sem efeito nas outras
-- linhas). O exclusivo BVC CRUZ nao e afetado pelo rollback.
-- =====================================================================
