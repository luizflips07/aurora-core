UPDATE public.clientes SET ativo = NOT ativo WHERE id <= 10;

INSERT INTO public.pedidos (id, cliente_id, produto_id, quantidade, valor_total)
SELECT m.ultimo + n, n, n, 1, 10 + n
FROM (SELECT max(id) AS ultimo FROM public.pedidos) AS m, generate_series(1, 50) AS n;

UPDATE public.produtos SET preco = preco + 1 WHERE id <= 5;

INSERT INTO public.faturamento (fatura_id, cliente_id, valor)
SELECT m.ultimo + n, n, 100 + n
FROM (SELECT max(fatura_id) AS ultimo FROM public.faturamento) AS m, generate_series(1, 20) AS n;
