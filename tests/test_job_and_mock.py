from datetime import datetime, timezone

import extract_job
from common import ROOT, load_tables
from load_data import statements

ARGS = {
    "connection_name": "aurora-core-core", "source_schema": "public", "source_table": "clientes",
    "load_type": "incremental", "bookmark_keys": '["atualizado_em"]', "partition_column": "id", "partitions": "4",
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


def test_run_date_uses_brasilia():
    assert extract_job.run_date(datetime(2026, 12, 30, 1, 0, tzinfo=timezone.utc)) == "2026-12-29"


def test_sql_split_and_mock_covers_tables():
    schema = statements((ROOT / "mock/sql/01_schema.sql").read_text(encoding="utf-8"))
    assert len(schema) == 6
    assert "RETURN NEW; END'" in schema[4]
    ddl = "\n".join(schema)
    for table in load_tables().values():
        assert f"{table['schema']}.{table['table_name']}" in ddl
        for column in [c["name"] for c in table["columns"]]:
            assert column in ddl
