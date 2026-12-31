# aurora-core — Aurora PostgreSQL → S3 RAW com Glue (batch agendado)

Implementação de `solucao.png`, no modelo de autosserviço do `extract_dynamodb2`: a tabela é declarada em
YAML, o PR valida e o merge aplica.

```
Glue Workflow (cron 02h) → Glue Job Spark (1 por tabela, JDBC paralelo na VPC)
  → s3://<bucket>/aurora/core/public/clientes/dl_year=AAAA/dl_month=MM/dl_date=AAAA-MM-DD/*.parquet
  → Glue Crawler → raw_core.public_clientes → Athena
```

| Pasta | Conteúdo | Quem executa |
|---|---|---|
| `config.yaml`, `clusters/`, `tables/` | O que extrair | você edita e abre PR |
| `infra/pipeline/` | Connection, jobs, crawlers, workflow, buckets, KMS, IAM, alarmes | GitHub Actions |
| `src/glue/extract_job.py` | Job único, que lê os parâmetros do DynamoDB | GitHub Actions publica |
| `.github/workflows/` | `validate.yml` (PR) e `deploy.yml` (merge) | GitHub Actions |
| `mock/` | Aurora de teste, database, tabelas e dados | **à mão** ([mock/README.md](mock/README.md)) |
| `infra/github_oidc/` | Roles que o GitHub assume | **à mão, uma vez** |

## Incluir uma tabela
Crie `tables/<tabela>.yaml` e abra um PR. O deploy grava o arquivo como item na tabela DynamoDB
`aurora-core-tables`, que o job lê a cada execução (não edite o item à mão). O formato é o mesmo do `extract_dynamodb2` (metadados para o
DataZone) com os campos de carga do Aurora:
```yaml
source: core                   # cluster: clusters/core.yaml
schema: public
table_name: clientes
glue_table: public_clientes    # <schema>_<table_name>
metadata:
  description: "Cadastro de clientes"
  owner: squad-dados
  domain: comercial
  classification: confidential # public | internal | confidential | restricted
  update_frequency: diaria     # tempo_real | horaria | diaria | semanal | mensal | sob_demanda
load_type: incremental         # incremental | full
bookmark_keys: [atualizado_em] # obrigatório no incremental
partition_column: id           # leitura paralela
partitions: 4
keys: [id]
columns:                       # todas as colunas; type é opcional (padrão string)
  - { name: id, type: string, description: "Identificador único do cliente", personal_data: true }
  - { name: atualizado_em, type: string, description: "Data e hora da última alteração", personal_data: false }
```
Outro cluster: `clusters/<nome>.yaml` e `source: <nome>` nos arquivos das tabelas. O cluster precisa existir;
subnet, secret e security group são descobertos a partir dele (ou informados no YAML).

## Publicar no DataZone
Quem publica é o repositório `datazone`: copie [docs/datazone-cadastro.yaml](docs/datazone-cadastro.yaml)
para `cadastrados/aurora.yaml` nele e informe o repositório deste projeto. O DataZone lê um database por
cadastro; com mais de um cluster, cada um cria o seu (`raw_<cluster>`) e isso precisa ser tratado lá.

## Primeira implantação
1. Ter o cluster (ou criar o mock) e um bucket S3 para o state do Terraform, em `us-east-1`.
2. Criar o repositório no GitHub e enviar esta pasta.
3. Criar as roles (uma vez). Em repositório com *subject imutável*
   (`gh api repos/<dono>/<repo>/actions/oidc/customization/sub`), acrescente
   `-var="github_subject_prefix=<sub_claim_prefix>"` ao `apply`.

```powershell
terraform -chdir=infra/github_oidc init -backend-config="bucket=<BUCKET_STATE>" -backend-config="key=aurora-core/oidc.tfstate" -backend-config="region=us-east-1"
```
```powershell
terraform -chdir=infra/github_oidc apply -var="github_repository=<dono>/<repo>" -var="state_bucket=<BUCKET_STATE>"
```
4. Cadastrar environments, variável e secrets:
```powershell
./scripts/setup_github.ps1 -Repo "<dono>/<repo>" -StateBucket "<BUCKET_STATE>" -PlanRoleArn "<plan_role_arn>" -DeployRoleArn "<deploy_role_arn>" -AlarmEmails "<email>"
```
5. *Actions → deploy → Run workflow*. Os environments não pedem aprovação; `aws-prod` aceita só a `main`.

## Workflows
- **validate** (PR): schema JSON, lint, testes, `terraform validate`/`test`, Checkov. Depois,
  teste de conexão e `terraform plan`. O teste confere cluster, secret, IPs e endpoints; as
  tabelas, colunas e tipos só são conferidos se o cluster tiver a **Data API** ligada.
- **deploy** (merge na `main`): testes, `terraform apply` e execução do Glue Workflow, sem aprovações. O merge do PR
  é a única liberação: o que entra na `main` vai para a AWS e roda.

## Executar e acompanhar
```powershell
aws glue start-workflow-run --name aurora-core-core --region us-east-1
```
Logs em CloudWatch (`/aws-glue/`). Falha de job ou crawler gera e-mail (EventBridge → SNS; confirme a
assinatura). Depois do crawler: `SELECT * FROM raw_core.public_clientes WHERE dl_date = 'AAAA-MM-DD'`.

## Comportamento a conhecer
- **Um job por cluster** (`<projeto>-<cluster>-extract`) processa todas as tabelas, até 4 ao mesmo tempo. O tamanho
  é o maior `number_of_workers`/`worker_type` entre elas. Se uma falhar, as outras terminam e o job fica com erro.
- **Incremental:** o último valor lido de `bookmark_keys` fica em `<projeto>-state` (DynamoDB). Apague o item da
  tabela para recarregá-la do zero.
- A VPC precisa de Gateway Endpoint do **DynamoDB** (sem cobrança), além do S3.
- **Sem DELETE no incremental.** Só `load_type: full` reflete exclusões (no snapshot do dia).
- **Alterações** geram nova linha no RAW; a deduplicação por chave é da camada seguinte.
- **Coluna do incremental** (`bookmark_keys`, uma só) precisa crescer sempre. Transação que confirma tarde com valor
  anterior ao já lido é perdida; em tabela crítica, faça um `full` periódico.
- **Reprocessar uma tabela:** apague o item dela em `aurora-core-state` (chave `table_key`, ex.: `core/clientes`).
- O crawler só roda se **todas** as tabelas do cluster terminarem com sucesso.
- **Rede:** a VPC precisa de endpoints S3 e DynamoDB e, sem NAT, também de Secrets Manager e Glue.
- **Lake Formation:** as permissões de consulta (passo 5 do diagrama) não são criadas aqui.
