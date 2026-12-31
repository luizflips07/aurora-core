import shutil

import pytest

from common import ROOT
from test_connection import column_errors
from validate import validate


# tabela própria dos testes: eles não dependem dos arquivos de tables/
SAMPLE = """source: core
schema: public
table_name: clientes
glue_table: public_clientes
metadata:
  description: "Tabela de exemplo dos testes"
  owner: squad-dados
  domain: comercial
  classification: confidential
  update_frequency: diaria
load_type: incremental
bookmark_keys: [atualizado_em]
partition_column: id
keys: [id]
columns:
  - { name: id, type: string, description: "Identificador do registro", personal_data: true }
  - { name: atualizado_em, description: "Data da última alteração", personal_data: false }
"""


@pytest.fixture
def repo(tmp_path):
    for name in ("clusters", "schemas"):
        shutil.copytree(ROOT / name, tmp_path / name)
    shutil.copy(ROOT / "config.yaml", tmp_path)
    (tmp_path / "tables").mkdir()
    (tmp_path / "tables" / "clientes.yaml").write_text(SAMPLE, encoding="utf-8")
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


def test_sample_is_valid(repo):
    assert validate(repo) == []


def test_column_errors():
    table = {"columns": [{"name": "id"}, {"name": "nome"}]}
    assert column_errors(table, ["id", "nome"]) == []
    assert len(column_errors(table, ["id", "email"])) == 2
