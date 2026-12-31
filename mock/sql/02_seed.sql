INSERT INTO public.clientes (id, nome, email, uf, ativo)
SELECT n, 'Cliente ' || n, 'cliente' || n || '@exemplo.com.br',
       (ARRAY['SP','RJ','MG','PR','RS','BA'])[1 + n % 6], n % 10 <> 0
FROM generate_series(1, 500) AS n
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.produtos (id, nome, categoria, preco)
SELECT n, 'Produto ' || n, (ARRAY['Casa','Esporte','Livros','Beleza'])[1 + n % 4], 10 + n
FROM generate_series(1, 100) AS n
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.pedidos (id, cliente_id, produto_id, quantidade, valor_total)
SELECT n, 1 + n % 500, 1 + n % 100, 1 + n % 5, (1 + n % 5) * (11 + n % 100)
FROM generate_series(1, 100000) AS n
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.faturamento (fatura_id, cliente_id, valor)
SELECT n, 1 + n % 500, 50 + n % 200
FROM generate_series(1, 1000) AS n
ON CONFLICT (fatura_id) DO NOTHING;
