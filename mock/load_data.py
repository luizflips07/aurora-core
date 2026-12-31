"""MOCK (uso MANUAL): cria o database, as tabelas e os dados no Aurora pela RDS Data API.

A Data API dispensa acesso de rede à subnet privada. Reexecutar não duplica linhas.
  python mock/load_data.py                 # database + tabelas + dados
  python mock/load_data.py --changes       # altera e inclui linhas, para testar o incremental
"""
import argparse
import sys
import time
from pathlib import Path

import boto3

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from common import load_clusters, load_config  # noqa: E402

SQL_DIR = Path(__file__).parent / "sql"


def statements(sql):
    """Uma instrução por ';' no fim da linha (a Data API aceita uma por chamada)."""
    blocks, current = [], []
    for line in sql.splitlines():
        line = line.split("--", 1)[0].rstrip()
        if not line:
            continue
        current.append(line)
        # o corpo da função fica entre aspas na mesma linha, então o ';' interno não termina a linha
        if line.endswith(";"):
            blocks.append("\n".join(current)[:-1])
            current = []
    return blocks + (["\n".join(current)] if current else [])


def execute(data, params, sql, database):
    for _ in range(30):
        try:
            return data.execute_statement(**params, database=database, sql=sql)
        except data.exceptions.DatabaseResumingException:
            time.sleep(5)  # cluster com auto-pause acordando
    raise RuntimeError("cluster não saiu do auto-pause")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cluster", default="core", help="arquivo de clusters/ (padrão: core)")
    parser.add_argument("--changes", action="store_true", help="só gera alterações e inclusões")
    args = parser.parse_args()

    cluster = load_clusters()[args.cluster]
    region = load_config()["region"]
    rds = boto3.client("rds", region_name=region)
    info = rds.describe_db_clusters(DBClusterIdentifier=cluster["cluster_identifier"])["DBClusters"][0]
    secret = cluster.get("secret_arn") or info["MasterUserSecret"]["SecretArn"]
    params = {"resourceArn": info["DBClusterArn"], "secretArn": secret}
    data = boto3.client("rds-data", region_name=region)
    database = cluster["database"]

    exists = execute(data, params, f"SELECT 1 FROM pg_database WHERE datname = '{database}'", "postgres")
    if not exists["records"]:
        execute(data, params, f'CREATE DATABASE "{database}"', "postgres")

    files = ["03_changes.sql"] if args.changes else ["01_schema.sql", "02_seed.sql"]
    for name in files:
        for sql in statements((SQL_DIR / name).read_text(encoding="utf-8")):
            result = execute(data, params, sql, database)
            print(f"{name}: {sql.splitlines()[0][:70]}  ({result.get('numberOfRecordsUpdated', 0)} linhas)")

    for table in ("clientes", "produtos", "pedidos", "faturamento"):
        count = execute(data, params, f"SELECT count(*) FROM public.{table}", database)
        print(f"public.{table}: {count['records'][0][0]['longValue']}")


if __name__ == "__main__":
    main()
