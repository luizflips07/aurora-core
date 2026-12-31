CREATE TABLE IF NOT EXISTS public.clientes (
  id            bigint PRIMARY KEY,
  nome          text NOT NULL,
  email         text NOT NULL,
  uf            char(2) NOT NULL,
  ativo         boolean NOT NULL DEFAULT true,
  criado_em     timestamp NOT NULL DEFAULT clock_timestamp(),
  atualizado_em timestamp NOT NULL DEFAULT clock_timestamp()
);
CREATE TABLE IF NOT EXISTS public.produtos (
  id        bigint PRIMARY KEY,
  nome      text NOT NULL,
  categoria text NOT NULL,
  preco     numeric(12,2) NOT NULL,
  ativo     boolean NOT NULL DEFAULT true
);
CREATE TABLE IF NOT EXISTS public.pedidos (
  id          bigint PRIMARY KEY,
  cliente_id  bigint NOT NULL REFERENCES public.clientes (id),
  produto_id  bigint NOT NULL REFERENCES public.produtos (id),
  quantidade  int NOT NULL,
  valor_total numeric(12,2) NOT NULL,
  criado_em   timestamp NOT NULL DEFAULT clock_timestamp()
);
CREATE TABLE IF NOT EXISTS public.faturamento (
  fatura_id    bigint PRIMARY KEY,
  cliente_id   bigint NOT NULL REFERENCES public.clientes (id),
  valor        numeric(12,2) NOT NULL,
  data_emissao timestamp NOT NULL DEFAULT clock_timestamp()
);
CREATE OR REPLACE FUNCTION public.set_atualizado_em() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN NEW.atualizado_em := clock_timestamp(); RETURN NEW; END';
CREATE OR REPLACE TRIGGER clientes_atualizado_em BEFORE UPDATE ON public.clientes FOR EACH ROW EXECUTE FUNCTION public.set_atualizado_em();
