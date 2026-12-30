import shutil

import pytest

from common import ROOT
from test_connection import column_errors, glue_type
from validate import validate


@pytest.fixture
def repo(tmp_path):
    for name in ("clusters", "tables", "schemas"):
        shutil.copytree(ROOT / name, tmp_path / name)
    shutil.copy(ROOT / "config.yaml", tmp_path)
    return tmp_path


def test_repository_is_valid():
    assert validate() == []


def change(repo, old, new):
    path = repo / "tables" / "clientes.yaml"
    text = path.read_text(encoding="utf-8")
    assert old in text
    path.write_text(text.replace(old, new, 1), encoding="utf-8")


@pytest.mark.parametrize("old, new, expected", [
    ("bookmark_keys: [atualizado_em]", "", "bookmark_keys"),
    ("load_type: incremental", "load_type: cdc", "load_type"),
    ("partition_column: id", "partition_colum: id", "partition_colum"),
    ("glue_table: public_clientes", "glue_table: clientes", "public_clientes"),
    ("keys: [id]", "keys: [codigo]", "codigo"),
    ("source: core", "source: outro", "clusters/outro.yaml"),
    ("classification: confidential", "classification: secreta", "classification"),
    (", personal_data: true }", " }", "personal_data"),
])
def test_invalid_table(repo, old, new, expected):
    change(repo, old, new)
    assert any(expected in e for e in validate(repo))


def test_duplicated_table(repo):
    shutil.copy(repo / "tables" / "clientes.yaml", repo / "tables" / "core_clientes.yaml")
    errors = validate(repo)
    assert any("mesma tabela" in e for e in errors) and any("glue_table repetido" in e for e in errors)


def test_column_errors():
    table = {"columns": [{"name": "id", "type": "bigint"}, {"name": "nome", "type": "string"}]}
    assert column_errors(table, {"id": "bigint", "nome": "string"}) == []
    assert len(column_errors(table, {"id": "int", "email": "string"})) == 3
    assert glue_type("numeric", 12, 2) == "decimal(12,2)"
