"""Glue Job genérico: lê uma tabela do Aurora PostgreSQL (JDBC, em paralelo) e grava Parquet no RAW.

Um job por arquivo de tables/. O Terraform passa o YAML como argumentos do job.
  incremental: job bookmark sobre `bookmark_keys`; só linhas novas/alteradas, acrescentadas na partição de hoje
  full:        tabela inteira; substitui o conteúdo da partição de hoje
As colunas saem como string, salvo `type` diferente no YAML. Partições (string): dl_year, dl_month, dl_date
com a data da inserção no lake.
"""
import json
import sys
import time
from datetime import datetime, timedelta, timezone

REQUIRED_ARGS = [
    "JOB_NAME", "connection_name", "source_schema", "source_table", "load_type",
    "bookmark_keys", "partition_column", "partitions", "target_path", "columns",
]
# Brasil não tem horário de verão desde 2019: deslocamento fixo dispensa base de fusos
BRT = timezone(timedelta(hours=-3))


def partition_path(now=None):
    """Caminho das partições com a data da inserção no lake, no horário de Brasília."""
    day = (now or datetime.now(timezone.utc)).astimezone(BRT)
    return f"dl_year={day:%Y}/dl_month={day:%m}/dl_date={day:%Y-%m-%d}"


def column_types(names, declared):
    """Tipo de saída de cada coluna lida: o do YAML, ou string (inclusive coluna que o YAML não cita)."""
    return [(name, declared.get(name, "string")) for name in names]


def connection_options(args):
    options = {
        "useConnectionProperties": "true",
        "connectionName": args["connection_name"],
        "dbtable": f'{args["source_schema"]}.{args["source_table"]}',
    }
    partitions = int(args["partitions"])
    if args["partition_column"] != "none" and partitions > 1:
        options["hashfield"] = args["partition_column"]
        options["hashpartitions"] = str(partitions)
    if args["load_type"] == "incremental":
        options["jobBookmarkKeys"] = json.loads(args["bookmark_keys"])
        options["jobBookmarkKeysSortOrder"] = "asc"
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


def main(argv):
    from awsglue.context import GlueContext
    from awsglue.job import Job
    from awsglue.utils import getResolvedOptions
    from pyspark.context import SparkContext

    args = getResolvedOptions(argv, REQUIRED_ARGS)
    glue = GlueContext(SparkContext.getOrCreate())
    job = Job(glue)
    job.init(args["JOB_NAME"], args)

    read = {"connection_type": "postgresql", "connection_options": connection_options(args)}
    if args["load_type"] == "incremental":
        read["transformation_ctx"] = "source"  # sem isto o bookmark não é registrado
    frame = with_retry(lambda: glue.create_dynamic_frame.from_options(**read).toDF())

    target = f'{args["target_path"].rstrip("/")}/{partition_path()}/'
    if frame.rdd.isEmpty() and args["load_type"] == "incremental":
        print(f"sem linhas novas; nada gravado em {target}")
    else:
        declared = json.loads(args["columns"])
        frame = frame.select([frame[f"`{n}`"].cast(t).alias(n) for n, t in column_types(frame.columns, declared)])
        frame.write.mode(write_mode(args["load_type"])).parquet(target)
        print(f"gravado em {target}")

    job.commit()  # só aqui o bookmark avança


if __name__ == "__main__":
    main(sys.argv)
