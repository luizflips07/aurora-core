"""Leitura dos YAMLs do repositório (mesmas convenções do Terraform em infra/pipeline)."""
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]


def load_yaml(path):
    return yaml.safe_load(Path(path).read_text(encoding="utf-8")) or {}


def load_config(root=ROOT):
    return load_yaml(root / "config.yaml")


def load_clusters(root=ROOT):
    return {p.stem: load_yaml(p) for p in sorted((root / "clusters").glob("*.yaml"))}


def load_tables(root=ROOT):
    """{(cluster, arquivo): definição}. O cluster é o `source` do arquivo (mesma convenção do datazone)."""
    tables = {p.stem: load_yaml(p) for p in sorted((root / "tables").glob("*.yaml"))}
    return {(str(t.get("source", "")), stem): t for stem, t in tables.items()}
