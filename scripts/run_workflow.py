"""Executa o Glue Workflow de cada cluster e espera terminar. Falha se qualquer job ou crawler falhar."""
import sys
import time

from common import load_clusters, load_config


def succeeded(run):
    """Um run COMPLETED pode ter ações com falha, ou que nem rodaram (crawler depois de job com erro)."""
    stats = run["Statistics"]
    return run["Status"] == "COMPLETED" and stats["SucceededActions"] == stats["TotalActions"]


def start(glue, name, attempts=60, wait=30, sleep=time.sleep):
    """Se o agendamento (ou outro deploy) já estiver rodando, espera a vez."""
    for attempt in range(1, attempts + 1):
        try:
            return glue.start_workflow_run(Name=name)["RunId"]
        except glue.exceptions.ConcurrentRunsExceededException:
            if attempt == attempts:
                raise
            print(f"{name}: já há uma execução em andamento; aguardando {wait}s", flush=True)
            sleep(wait)


def run_workflow(glue, name, wait=30, sleep=time.sleep):
    run_id = start(glue, name, wait=wait, sleep=sleep)
    print(f"{name}: execução {run_id}", flush=True)
    while True:
        run = glue.get_workflow_run(Name=name, RunId=run_id)["Run"]
        if run["Status"] not in ("RUNNING", "STOPPING"):
            break
        sleep(wait)
    print(f"{name}: {run['Status']} {run['Statistics']}", flush=True)
    return succeeded(run)


def main():
    import boto3

    config = load_config()
    glue = boto3.client("glue", region_name=config["region"])
    failed = [n for n in (f"{config['project']}-{c}" for c in load_clusters()) if not run_workflow(glue, n)]
    if failed:
        sys.exit(f"workflow com falha: {', '.join(failed)} (veja os logs do job em /aws-glue/)")


if __name__ == "__main__":
    main()
