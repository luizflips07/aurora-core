"""Glue Job único: extrai todas as tabelas de um cluster Aurora PostgreSQL e grava Parquet no RAW.

Os parâmetros de cada tabela vêm da tabela de configuração no DynamoDB, que o Terraform grava a partir de
tables/*.yaml. O ponto onde o incremental parou fica na tabela de controle, que só o job escreve.
  incremental: só linhas com `bookmark_keys` maior que o último valor lido; acrescenta na partição de hoje
  full:        tabela inteira; substitui o conteúdo da partição de hoje
As colunas saem como string, salvo `type` diferente no YAML. Partições (string): dl_year, dl_month, dl_date
com a data da inserção no lake.
"""
import json
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone

REQUIRED_ARGS = ["JOB_NAME", "connection_name", "cluster", "config_table", "state_table", "target_root", "region"]
PARALLEL_TABLES = 4
# Brasil não tem horário de verão desde 2019: deslocamento fixo dispensa base de fusos
BRT = timezone(timedelta(hours=-3))


def partition_path(now=None):
    """Caminho das partições com a data da inserção no lake, no horário de Brasília."""
    day = (now or datetime.now(timezone.utc)).astimezone(BRT)
    return f"dl_year={day:%Y}/dl_month={day:%m}/dl_date={day:%Y-%m-%d}"


def column_types(names, declared):
    """Tipo de saída de cada coluna lida: o do YAML, ou string (inclusive coluna que o YAML não cita)."""
    return [(name, declared.get(name, "string")) for name in names]


def connection_options(connection_name, table, watermark=None):
    """Opções do JDBC. Com `watermark`, o banco devolve só o que passou dele."""
    source = f'{table["schema"]}.{table["table_name"]}'
    options = {"useConnectionProperties": "true", "connectionName": connection_name, "dbtable": source}
    partitions = int(table.get("partitions", 1))
    parallel = bool(table.get("partition_column")) and partitions > 1
    if parallel:
        options["hashfield"] = table["partition_column"]
        options["hashpartitions"] = str(partitions)
    if table["load_type"] == "incremental" and watermark is not None:
        value = watermark.replace("'", "''")
        query = f"select * from {source} where {table['bookmark_keys'][0]} > '{value}'"
        if parallel:
            # o Glue acrescenta a condição de partição depois do "and"
            query += " and"
            options["enablePartitioningForSampleQuery"] = True  # o Glue exige booleano; texto quebra o job
        options["sampleQuery"] = query
    return options


def write_mode(load_type):
    # incremental acrescenta: uma reexecução no mesmo dia não pode apagar o que já foi lido
    return "append" if load_type == "incremental" else "overwrite"


def with_retry(read, attempts=6, wait=20, sleep=time.sleep):
    """Aurora com auto-pause recusa a primeira conexão enquanto acorda: tenta de novo antes de falhar."""
    for attempt in range(1, attempts + 1):
        try:
            return read()
        except Exception as exc:
            if attempt == attempts or "connection attempt failed" not in str(exc).lower():
                raise
            print(f"banco indisponível (tentativa {attempt}/{attempts}); aguardando {wait}s")
            sleep(wait)


def process_table(table, read, write, watermark, save_watermark):
    """Uma tabela: lê, grava e só então avança o controle. Devolve o resumo para o log."""
    incremental = table["load_type"] == "incremental"
    frame = with_retry(lambda: read(table, watermark))
    rows = frame.count()
    if incremental and rows == 0:
        return "sem linhas novas; nada gravado"
    # o novo ponto é calculado antes da conversão para string, sobre as mesmas linhas que serão gravadas
    newest = frame.max_as_string(table["bookmark_keys"][0]) if incremental else None
    write(table, frame)
    if incremental:
        save_watermark(newest)
    return f"{rows} linhas gravadas"


def run_all(tables, process, workers=PARALLEL_TABLES):
    """Processa todas, mesmo que alguma falhe, e falha no fim para o crawler não rodar sobre carga parcial."""
    failed = []

    def one(item):
        key, table = item
        try:
            print(f"{key}: {process(key, table)}")
        except Exception as exc:
            print(f"{key}: FALHOU: {exc}")
            failed.append(key)

    with ThreadPoolExecutor(max_workers=workers) as pool:
        list(pool.map(one, tables))
    if failed:
        raise RuntimeError(f"tabelas com falha: {', '.join(sorted(failed))}")


def load_tables(dynamodb, config_table, cluster):
    """[(chave, definição)] das tabelas do cluster."""
    items = []
    for page in dynamodb.get_paginator("scan").paginate(TableName=config_table, ConsistentRead=True):
        items += page["Items"]
    tables = [(i["table_key"]["S"], json.loads(i["config"]["S"])) for i in items if i["cluster"]["S"] == cluster]
    if not tables:
        raise RuntimeError(f"nenhuma tabela do cluster {cluster} em {config_table}")
    return sorted(tables)


class Frame:
    """O que process_table precisa de um DataFrame."""

    def __init__(self, data):
        from pyspark import StorageLevel

        # persistido: contagem, máximo e gravação enxergam as mesmas linhas
        self.data = data.persist(StorageLevel.MEMORY_AND_DISK)

    def count(self):
        return self.data.count()

    def max_as_string(self, column):
        from pyspark.sql import functions as F

        return self.data.agg(F.max(F.col(f"`{column}`")).cast("string")).first()[0]


def main(argv):
    import boto3
    from awsglue.context import GlueContext
    from awsglue.job import Job
    from awsglue.utils import getResolvedOptions
    from pyspark.context import SparkContext

    args = getResolvedOptions(argv, REQUIRED_ARGS)
    glue = GlueContext(SparkContext.getOrCreate())
    job = Job(glue)
    job.init(args["JOB_NAME"], args)
    dynamodb = boto3.client("dynamodb", region_name=args["region"])
    partition = partition_path()

    def read(table, watermark):
        options = connection_options(args["connection_name"], table, watermark)
        return Frame(glue.create_dynamic_frame.from_options(
            connection_type="postgresql", connection_options=options).toDF())

    def write(table, frame):
        data = frame.data
        declared = {c["name"]: c.get("type", "string") for c in table["columns"]}
        data = data.select([data[f"`{n}`"].cast(t).alias(n) for n, t in column_types(data.columns, declared)])
        root = args["target_root"].rstrip("/")
        target = f'{root}/{args["cluster"]}/{table["schema"]}/{table["table_name"]}/{partition}/'
        data.write.mode(write_mode(table["load_type"])).parquet(target)

    def process(key, table):
        item = dynamodb.get_item(TableName=args["state_table"], Key={"table_key": {"S": key}},
                                 ConsistentRead=True).get("Item")

        def save(value):
            dynamodb.put_item(TableName=args["state_table"], Item={
                "table_key": {"S": key}, "watermark": {"S": value},
                "updated_at": {"S": datetime.now(timezone.utc).isoformat()}})

        return process_table(table, read, write, item["watermark"]["S"] if item else None, save)

    run_all(load_tables(dynamodb, args["config_table"], args["cluster"]), process)
    job.commit()


if __name__ == "__main__":
    main(sys.argv)
