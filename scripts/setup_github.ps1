# Cadastra no GitHub o que os workflows usam: environments, variavel e secrets.
# Pre-requisitos: gh auth login e a stack infra/github_oidc aplicada.
param(
    [Parameter(Mandatory)] [string] $Repo,           # dono/repositorio
    [Parameter(Mandatory)] [string] $StateBucket,
    [Parameter(Mandatory)] [string] $PlanRoleArn,    # output plan_role_arn
    [Parameter(Mandatory)] [string] $DeployRoleArn,  # output deploy_role_arn
    [string] $AlarmEmails = ""                       # e-mails separados por virgula
)
$ErrorActionPreference = "Stop"

function Invoke-Gh {
    & gh @args
    if ($LASTEXITCODE -ne 0) { throw "falhou: gh $($args[0]) $($args[1])" }
}

$me = (& gh api user | ConvertFrom-Json).id
foreach ($name in "aws-plan", "aws-prod") {
    $body = @{ reviewers = @(@{ type = "User"; id = $me }) }
    if ($name -eq "aws-prod") { $body.deployment_branch_policy = @{ protected_branches = $false; custom_branch_policies = $true } }
    # arquivo ASCII: o pipe do PowerShell 5.1 pode acrescentar BOM e o GitHub recusa o JSON
    $json = New-TemporaryFile
    $body | ConvertTo-Json -Depth 5 -Compress | Set-Content -Path $json -Encoding ascii
    Invoke-Gh api --method PUT "repos/$Repo/environments/$name" --input $json.FullName | Out-Null
    Remove-Item $json
    Write-Host "environment $name ok"
}
$policies = & gh api "repos/$Repo/environments/aws-prod/deployment-branch-policies" | ConvertFrom-Json
if ($policies.branch_policies.name -notcontains "main") {
    Invoke-Gh api --method POST "repos/$Repo/environments/aws-prod/deployment-branch-policies" -f name=main | Out-Null
}

Invoke-Gh variable set TFSTATE_BUCKET --repo $Repo --body $StateBucket
Invoke-Gh secret set AWS_PLAN_ROLE_ARN --repo $Repo --env aws-plan --body $PlanRoleArn
Invoke-Gh secret set AWS_DEPLOY_ROLE_ARN --repo $Repo --env aws-prod --body $DeployRoleArn
if ($AlarmEmails) { Invoke-Gh secret set ALARM_EMAILS --repo $Repo --body $AlarmEmails }
Write-Host "GitHub configurado. Dispare o deploy em Actions > deploy > Run workflow."
