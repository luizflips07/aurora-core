import re
from datetime import datetime, timezone

import extract_job
import pytest
from common import ROOT, load_tables
from load_data import statements

ARGS = {
    "connection_name": "aurora-core-core", "source_schema": "public", "source_table": "clientes",
    "load_type": "incremental", "bookmark_keys": '["atualizado_em"]', "partition_column": "id", "partitions": "4", "columns": "{}",
}


def test_incremental_options():
    options = extract_job.connection_options(ARGS)
    assert options["dbtable"] == "public.clientes"
    assert options["jobBookmarkKeys"] == ["atualizado_em"]
    assert (options["hashfield"], options["hashpartitions"]) == ("id", "4")
    assert extract_job.write_mode("incremental") == "append"


def test_full_without_parallelism():
    options = extract_job.connection_options({**ARGS, "load_type": "full", "partition_column": "none"})
    assert "hashfield" not in options and "jobBookmarkKeys" not in options
    assert extract_job.write_mode("full") == "overwrite"


def test_partition_path_uses_brasilia():
    now = datetime(2027, 1, 1, 1, 0, tzinfo=timezone.utc)
    assert extract_job.partition_path(now) == "dl_year=2026/dl_month=12/dl_date=2026-12-31"


def test_columns_default_to_string():
    assert extract_job.column_types(["id", "novo"], {"id": "bigint"}) == [("id", "bigint"), ("novo", "string")]


def test_sql_split():
    schema = statements((ROOT / "mock/sql/01_schema.sql").read_text(encoding="utf-8"))
    assert any(s.startswith("CREATE OR REPLACE FUNCTION") and "RETURN NEW; END'" in s for s in schema)


@pytest.mark.parametrize("key", sorted(load_tables()))
def test_mock_table(key):
    """Só confere tabelas que o mock cria; as demais passam (mock é opcional)."""
    table = load_tables()[key]
    path = ROOT / "mock/sql/01_schema.sql"
    ddl = path.read_text(encoding="utf-8") if path.exists() else ""
    name = f"{table['schema']}.{table['table_name']}"
    block = re.search(rf"CREATE TABLE IF NOT EXISTS {re.escape(name)} \((.*?)\n\);", ddl, re.S)
    if not block:
        return
    for column in table["columns"]:
        assert re.search(rf"^\s*{column['name']}\s", block.group(1), re.M), column["name"]
