# Mock — Aurora PostgreSQL para testar o pipeline (execução MANUAL)

Não faz parte do GitHub Actions. Cria VPC com 2 subnets privadas, endpoints (S3, Secrets Manager, Glue,
Logs, Monitoring), o cluster `aurora-core` (Serverless v2, auto-pause) com o database `core` e a senha no
Secrets Manager.

**Custo:** os endpoints de interface cobram por hora enquanto existirem, mesmo com o banco pausado.
Destrua quando terminar.

```powershell
terraform -chdir=mock/terraform init
```
```powershell
terraform -chdir=mock/terraform apply
```
Cria o database (se faltar), as tabelas `clientes`, `produtos`, `pedidos`, `faturamento` e os dados (500 / 100 / 100.000 / 1.000),
pela RDS Data API — não precisa de acesso à VPC:
```powershell
pip install -r requirements-dev.txt
```
```powershell
python mock/load_data.py
```
Para testar a carga incremental (altera 10 clientes e 5 produtos, inclui 50 pedidos e 20 faturas):
```powershell
python mock/load_data.py --changes
```
Limpeza — destrua **antes** o pipeline (`terraform -chdir=infra/pipeline destroy`), que põe um security
group na VPC:
```powershell
terraform -chdir=mock/terraform destroy
```
