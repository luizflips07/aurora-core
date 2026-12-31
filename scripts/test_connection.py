"""Teste de conexão do PR (só leitura): cluster, secret, rede e, com a Data API, tabelas e colunas.

O banco fica em subnet privada, inalcançável pelo runner do GitHub; por isso a conferência das
colunas usa a RDS Data API. Sem ela no cluster, o script avisa e confere só a infraestrutura.
"""
import sys
import time

import boto3

from common import load_clusters, load_config, load_tables

SQL_COLUMNS = (
    "SELECT column_name FROM information_schema.columns "
    "WHERE table_schema = :schema AND table_name = :table"
)


def column_errors(table, columns):
    """Diferenças entre os nomes em `columns` do YAML e os do banco."""
    declared = {c["name"] for c in table["columns"]}
    errors = []
    if missing := sorted(declared - set(columns)):
        errors.append(f"colunas inexistentes no banco: {', '.join(missing)}")
    if extra := sorted(set(columns) - declared):
        errors.append(f"colunas do banco sem metadados: {', '.join(extra)}")
    return errors


def execute(data, attempts=30, sleep=time.sleep, **params):
    """Espera o cluster com auto-pause acordar antes de desistir."""
    for attempt in range(attempts):
        try:
            return data.execute_statement(**params)
        except data.exceptions.DatabaseResumingException:
            if attempt == attempts - 1:
                raise
            sleep(5)


def check_cluster(key, cluster, tables, session):
    errors, warnings = [], []
    rds = session.client("rds")
    ec2 = session.client("ec2")
    info = rds.describe_db_clusters(DBClusterIdentifier=cluster["cluster_identifier"])["DBClusters"][0]
    if info["Engine"] != "aurora-postgresql":
        errors.append(f"{key}: engine {info['Engine']} não é aurora-postgresql")
    if info["Status"] != "available":
        errors.append(f"{key}: cluster em estado {info['Status']}")

    secret = cluster.get("secret_arn") or info.get("MasterUserSecret", {}).get("SecretArn")
    if not secret:
        return errors + [f"{key}: informe secret_arn (o cluster não tem senha gerenciada)"], warnings
    session.client("secretsmanager").describe_secret(SecretId=secret)

    subnet_ids = cluster.get("subnet_ids") or [
        s["SubnetIdentifier"]
        for s in rds.describe_db_subnet_groups(DBSubnetGroupName=info["DBSubnetGroup"])["DBSubnetGroups"][0]["Subnets"]
    ]
    subnets = ec2.describe_subnets(SubnetIds=subnet_ids)["Subnets"]
    first = next(s for s in subnets if s["SubnetId"] == sorted(subnet_ids)[0])
    if first["AvailableIpAddressCount"] < 10:
        errors.append(f"{key}: subnet {first['SubnetId']} com poucos IPs livres para as ENIs do Glue")

    services = {
        e["ServiceName"].rsplit(".", 1)[-1]
        for e in ec2.describe_vpc_endpoints(Filters=[{"Name": "vpc-id", "Values": [first["VpcId"]]}])["VpcEndpoints"]
    }
    for service in ("s3", "dynamodb", "secretsmanager", "glue"):
        if service not in services:
            warnings.append(f"{key}: VPC sem endpoint de {service}; o job precisa dele ou de um NAT Gateway")

    if not info.get("HttpEndpointEnabled"):
        warnings.append(f"{key}: Data API desligada; tabelas e colunas não foram conferidas")
        return errors, warnings
    data = session.client("rds-data")
    for name, table in tables.items():
        result = execute(
            data,
            resourceArn=info["DBClusterArn"], secretArn=secret, database=cluster["database"], sql=SQL_COLUMNS,
            parameters=[{"name": "schema", "value": {"stringValue": table["schema"]}},
                        {"name": "table", "value": {"stringValue": table["table_name"]}}],
        )
        columns = [row[0]["stringValue"] for row in result["records"]]
        if not columns:
            warnings.append(f"tables/{name}.yaml: tabela {table['schema']}.{table['table_name']} "
                            "não encontrada; conferência ignorada")
        else:
            errors += [f"tables/{name}.yaml: {e}" for e in column_errors(table, columns)]
    return errors, warnings


def main():
    session = boto3.Session(region_name=load_config()["region"])
    all_tables = load_tables()
    failed = 0
    for key, cluster in load_clusters().items():
        tables = {stem: t for (c, stem), t in all_tables.items() if c == key}
        try:
            errors, warnings = check_cluster(key, cluster, tables, session)
        except Exception as exc:  # erro da AWS vira falha do cluster, sem esconder os demais
            errors, warnings = [f"{key}: {exc}"], []
        for warning in warnings:
            print(f"::warning::{warning}")
        for error in errors:
            print(f"::error::{error}")
        failed += len(errors)
        if not errors:
            print(f"{key}: conexão ok")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
