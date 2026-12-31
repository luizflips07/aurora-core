import re
from datetime import datetime, timezone

import extract_job
import pytest
import run_workflow
from common import ROOT, load_tables
from load_data import statements

TABLE = {
    "schema": "public", "table_name": "pedidos", "load_type": "incremental", "bookmark_keys": ["id"],
    "partition_column": "id", "partitions": 8, "columns": [{"name": "id"}],
}


def test_first_load_reads_whole_table():
    options = extract_job.connection_options("conn", TABLE)
    assert options["dbtable"] == "public.pedidos"
    assert (options["hashfield"], options["hashpartitions"]) == ("id", "8")
    assert "sampleQuery" not in options


def test_incremental_filters_in_the_database():
    options = extract_job.connection_options("conn", TABLE, "100")
    assert options["sampleQuery"] == "select * from public.pedidos where id > '100' and"
    assert options["enablePartitioningForSampleQuery"] is True
    single = extract_job.connection_options("conn", {**TABLE, "partitions": 1}, "o'x")
    assert single["sampleQuery"] == "select * from public.pedidos where id > 'o''x'"
    assert "hashfield" not in single


def test_full_ignores_watermark():
    options = extract_job.connection_options("conn", {**TABLE, "load_type": "full"}, "100")
    assert "sampleQuery" not in options
    assert extract_job.write_mode("full") == "overwrite"


class FakeFrame:
    def __init__(self, rows):
        self.rows = rows

    def count(self):
        return self.rows

    def max_as_string(self, column):
        return f"max-{column}"


def process(table, rows, fail_write=False):
    saved, written = [], []

    def write(table, frame):
        if fail_write:
            raise RuntimeError("s3")
        written.append(frame)

    extract_job.process_table(table, lambda t, w: FakeFrame(rows), write, "1", saved.append)
    return saved, written


def test_watermark_advances_only_after_writing():
    assert process(TABLE, 5)[0] == ["max-id"]
    with pytest.raises(RuntimeError):
        process(TABLE, 5, fail_write=True)


def test_nothing_new_keeps_watermark_and_full_has_none():
    assert process(TABLE, 0) == ([], [])
    saved, written = process({**TABLE, "load_type": "full"}, 0)
    assert saved == [] and len(written) == 1


def test_one_failure_does_not_stop_the_others():
    done = []

    def run(key, table):
        if key == "b":
            raise ValueError("x")
        done.append(key)
        return "ok"

    with pytest.raises(RuntimeError, match="b"):
        extract_job.run_all([("a", {}), ("b", {}), ("c", {})], run)
    assert sorted(done) == ["a", "c"]


def test_partition_path_uses_brasilia():
    now = datetime(2027, 1, 1, 1, 0, tzinfo=timezone.utc)
    assert extract_job.partition_path(now) == "dl_year=2026/dl_month=12/dl_date=2026-12-31"


def test_columns_default_to_string():
    assert extract_job.column_types(["id", "novo"], {"id": "bigint"}) == [("id", "bigint"), ("novo", "string")]


def flaky(failures, message):
    calls = []

    def read():
        calls.append(1)
        if len(calls) <= failures:
            raise RuntimeError(message)
        return "ok"

    return read, calls


def test_retry_while_database_wakes_up():
    read, calls = flaky(2, "The connection attempt failed.")
    assert extract_job.with_retry(read, sleep=lambda _: None) == "ok"
    assert len(calls) == 3


@pytest.mark.parametrize("message, expected_calls", [("The connection attempt failed.", 6), ("syntax error", 1)])
def test_retry_gives_up(message, expected_calls):
    read, calls = flaky(99, message)
    with pytest.raises(RuntimeError):
        extract_job.with_retry(read, sleep=lambda _: None)
    assert len(calls) == expected_calls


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


def test_workflow_only_succeeds_when_every_action_does():
    def run(status, ok):
        return {"Status": status, "Statistics": {"TotalActions": 2, "SucceededActions": ok}}

    assert run_workflow.succeeded(run("COMPLETED", 2))
    assert not run_workflow.succeeded(run("COMPLETED", 0))
    assert not run_workflow.succeeded(run("STOPPED", 2))
