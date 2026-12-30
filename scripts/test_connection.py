"""Teste de conexão do PR (só leitura): cluster, secret, rede e, com a Data API, tabelas e colunas.

O banco fica em subnet privada, inalcançável pelo runner do GitHub; por isso a conferência das
colunas usa a RDS Data API. Sem ela no cluster, o script avisa e confere só a infraestrutura.
"""
import sys

import boto3

from common import load_clusters, load_config, load_tables

# tipo no PostgreSQL -> tipo no catálogo Glue; os demais não são conferidos
GLUE_TYPES = {
    "bigint": "bigint", "integer": "int", "smallint": "smallint", "boolean": "boolean", "date": "date",
    "text": "string", "character": "string", "character varying": "string", "uuid": "string",
    "timestamp without time zone": "timestamp", "timestamp with time zone": "timestamp",
    "double precision": "double", "real": "float",
}

SQL_COLUMNS = (
    "SELECT column_name, data_type, numeric_precision, numeric_scale FROM information_schema.columns "
    "WHERE table_schema = :schema AND table_name = :table"
)


def glue_type(data_type, precision=None, scale=None):
    if data_type == "numeric" and precision is not None:
        return f"decimal({precision},{scale})"
    return GLUE_TYPES.get(data_type)


def column_errors(table, columns):
    """Diferenças entre `columns` do YAML e o banco. `columns` = {nome: tipo Glue ou None}."""
    declared = {c["name"]: c["type"] for c in table["columns"]}
    errors = []
    if missing := sorted(declared.keys() - columns.keys()):
        errors.append(f"colunas inexistentes no banco: {', '.join(missing)}")
    if extra := sorted(columns.keys() - declared.keys()):
        errors.append(f"colunas do banco sem metadados: {', '.join(extra)}")
    errors += [f"coluna {n}: tipo {t} no arquivo, {columns[n]} no banco"
               for n, t in declared.items() if columns.get(n) and columns[n] != t]
    return errors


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
    for service in ("s3", "secretsmanager", "glue"):
        if service not in services:
            warnings.append(f"{key}: VPC sem endpoint de {service}; o job precisa dele ou de um NAT Gateway")

    if not info.get("HttpEndpointEnabled"):
        warnings.append(f"{key}: Data API desligada; tabelas e colunas não foram conferidas")
        return errors, warnings
    data = session.client("rds-data")
    for name, table in tables.items():
        result = data.execute_statement(
            resourceArn=info["DBClusterArn"], secretArn=secret, database=cluster["database"], sql=SQL_COLUMNS,
            parameters=[{"name": "schema", "value": {"stringValue": table["schema"]}},
                        {"name": "table", "value": {"stringValue": table["table_name"]}}],
        )
        columns = {
            row[0]["stringValue"]: glue_type(row[1]["stringValue"], row[2].get("longValue"), row[3].get("longValue"))
            for row in result["records"]
        }
        if not columns:
            errors.append(f"tables/{name}.yaml: tabela {table['schema']}.{table['table_name']} não encontrada")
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
