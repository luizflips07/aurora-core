"""Valida config.yaml, clusters/ e tables/ contra schemas/*.json e as regras entre arquivos."""
import json
import sys

from jsonschema import Draft202012Validator

from common import ROOT, load_clusters, load_config, load_tables


def _schema_errors(name, data, schema_file, root):
    schema = json.loads((root / "schemas" / schema_file).read_text(encoding="utf-8"))
    return [
        f"{name}: {'.'.join(map(str, e.path)) or '(raiz)'}: {e.message}"
        for e in Draft202012Validator(schema).iter_errors(data)
    ]


def _table_errors(name, stem, table):
    """Regras que o schema não cobre."""
    errors = []
    expected = f"{table['schema']}_{table['table_name']}"
    if table["glue_table"] != expected:
        errors.append(f"{name}: glue_table deve ser {expected} (nome criado pelo crawler)")
    if stem not in (table["table_name"], f"{table['source']}_{table['table_name']}"):
        errors.append(f"{name}: o arquivo deve se chamar <table_name>.yaml ou <source>_<table_name>.yaml")
    columns = [c["name"] for c in table["columns"]]
    errors += [f"{name}: coluna duplicada: {c}" for c in sorted({c for c in columns if columns.count(c) > 1})]
    for field in ("keys", "bookmark_keys", "partition_column"):
        value = table.get(field, [])
        for column in [value] if isinstance(value, str) else value:
            if column not in columns:
                errors.append(f"{name}: {field} cita coluna que não está em columns: {column}")
    return errors


def validate(root=ROOT):
    errors = _schema_errors("config.yaml", load_config(root), "config.schema.json", root)
    clusters = load_clusters(root)
    for key, cluster in clusters.items():
        errors += _schema_errors(f"clusters/{key}.yaml", cluster, "cluster.schema.json", root)

    seen = {}
    glue_tables = {}
    used = set()
    for (source, stem), table in load_tables(root).items():
        name = f"tables/{stem}.yaml"
        invalid = _schema_errors(name, table, "table.schema.json", root)
        errors += invalid
        used.add(source)
        if source and source not in clusters:
            errors.append(f"{name}: não existe clusters/{source}.yaml")
        if not invalid:
            errors += _table_errors(name, stem, table)
        origin = (source, table.get("schema"), table.get("table_name"))
        if origin in seen:
            errors.append(f"{name}: mesma tabela de origem de {seen[origin]}")
        seen[origin] = name
        glue_table = table.get("glue_table")
        if glue_table and glue_table in glue_tables:
            errors.append(f"{name}: glue_table repetido ({glue_tables[glue_table]}); o DataZone exige nomes únicos")
        glue_tables[glue_table] = name
    errors += [f"clusters/{c}.yaml: nenhum arquivo em tables/ com source: {c}" for c in clusters if c not in used]
    return errors


if __name__ == "__main__":
    found = validate()
    for error in found:
        print(f"::error::{error}")
    print("configuração válida" if not found else f"{len(found)} erro(s)")
    sys.exit(1 if found else 0)
