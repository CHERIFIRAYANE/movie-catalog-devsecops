<#
Unseal OpenBao after a restart (PC reboot, Docker Desktop restart, openbao-0 deleted).
It reads the unseal keys from the init file and never prints them.

Run it from the project root:
  powershell -ExecutionPolicy Bypass -File k8s\openbao\unseal.ps1
#>
param(
    [string]$InitFile  = "$HOME\Desktop\openbao-lab\init.json",
    [string]$Namespace = "openbao",
    [string]$Pod       = "openbao-0"
)

# Ask OpenBao for its status, as an object (null if the pod doesn't answer yet).
# "bao status" exits with code 2 when sealed: that's expected, only the JSON matters.
function Get-BaoStatus {
    $json = kubectl exec -n $Namespace $Pod -- bao status -format=json 2>$null | Out-String
    if (-not $json.Trim()) { return $null }
    return $json | ConvertFrom-Json
}

# 1. The init file must exist (it holds the unseal keys)
if (-not (Test-Path $InitFile)) {
    Write-Host "Init file not found: $InitFile" -ForegroundColor Red
    exit 1
}

# 2. Wait for the API server (Docker Desktop and kind can take a minute after a reboot)
Write-Host "Waiting for the Kubernetes API server..."
$ready = $false
for ($i = 0; $i -lt 60; $i++) {
    kubectl get --raw /readyz 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) { $ready = $true; break }
    Start-Sleep -Seconds 5
}
if (-not $ready) {
    Write-Host "The API server didn't answer within 5 minutes. Is Docker Desktop running?" -ForegroundColor Red
    exit 1
}

# 3. Wait until the OpenBao server answers inside its pod
Write-Host "Waiting for $Pod to answer..."
$status = $null
for ($i = 0; $i -lt 60; $i++) {
    $status = Get-BaoStatus
    if ($status) { break }
    Start-Sleep -Seconds 5
}
if (-not $status) {
    Write-Host "$Pod didn't answer within 5 minutes. Check: kubectl get pods -n $Namespace" -ForegroundColor Red
    exit 1
}

# 4. Decide what to do from the status
if (-not $status.initialized) {
    Write-Host "OpenBao is not initialized: run 'bao operator init' first (only once in its life)." -ForegroundColor Red
    exit 1
}
if (-not $status.sealed) {
    Write-Host "OpenBao is already unsealed. Nothing to do." -ForegroundColor Green
    exit 0
}

# 5. Unseal: give keys until the threshold is reached (2 of 3 here)
Write-Host "OpenBao is sealed. Unsealing (threshold: $($status.t) of $($status.n) keys)..."
$keys = (Get-Content $InitFile -Raw | ConvertFrom-Json).unseal_keys_b64
foreach ($key in $keys) {
    $result = kubectl exec -n $Namespace $Pod -- bao operator unseal -format=json $key 2>$null | Out-String | ConvertFrom-Json
    Write-Host "  progress: $($result.progress)/$($result.t), sealed: $($result.sealed)"
    if (-not $result.sealed) { break }
}
Remove-Variable keys, key   # don't keep the keys in memory

$status = Get-BaoStatus
if ($status.sealed) {
    Write-Host "Still sealed: check the keys in $InitFile" -ForegroundColor Red
    exit 1
}
Write-Host "OpenBao is unsealed." -ForegroundColor Green

# 6. The pod becomes Ready once unsealed (its readiness probe checks the seal)
kubectl wait --for=condition=Ready pod/$Pod -n $Namespace --timeout=60s

# 7. Restart the backend if it's stuck waiting for its secret (Agent init in a long retry delay)
$backendReady = kubectl get deployment backend-deployment -n devsecops -o jsonpath="{.status.readyReplicas}" 2>$null
if (-not $backendReady) {
    Write-Host "Backend not ready: restarting it so the Agent retries now..."
    kubectl rollout restart deployment/backend-deployment -n devsecops
    kubectl rollout status deployment/backend-deployment -n devsecops --timeout=180s
} else {
    Write-Host "Backend is ready ($backendReady pod)." -ForegroundColor Green
}
