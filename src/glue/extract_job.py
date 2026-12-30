"""Glue Job genérico: lê uma tabela do Aurora PostgreSQL (JDBC, em paralelo) e grava Parquet no RAW.

Um job por arquivo de tables/<cluster>/. O Terraform passa o YAML como argumentos do job.
  incremental: job bookmark sobre `bookmark_keys`; só linhas novas/alteradas, acrescentadas em dt=<hoje>
  full:        tabela inteira; substitui o conteúdo de dt=<hoje>
"""
import json
import sys
from datetime import datetime, timedelta, timezone

REQUIRED_ARGS = [
    "JOB_NAME", "connection_name", "source_schema", "source_table", "load_type",
    "bookmark_keys", "partition_column", "partitions", "target_path",
]
# Brasil não tem horário de verão desde 2019: deslocamento fixo dispensa base de fusos
BRT = timezone(timedelta(hours=-3))


def run_date(now=None):
    """Data da partição dt= no horário de Brasília."""
    return (now or datetime.now(timezone.utc)).astimezone(BRT).strftime("%Y-%m-%d")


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
    frame = glue.create_dynamic_frame.from_options(**read).toDF()

    target = f'{args["target_path"].rstrip("/")}/dt={run_date()}/'
    if frame.rdd.isEmpty() and args["load_type"] == "incremental":
        print(f"sem linhas novas; nada gravado em {target}")
    else:
        frame.write.mode(write_mode(args["load_type"])).parquet(target)
        print(f"gravado em {target}")

    job.commit()  # só aqui o bookmark avança


if __name__ == "__main__":
    main(sys.argv)
