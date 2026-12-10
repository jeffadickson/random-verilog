$ErrorActionPreference = "Stop"
& (Join-Path $PSScriptRoot "run_formal.ps1")
& (Join-Path $PSScriptRoot "run_sim.ps1")
Write-Host "`nALL FORMAL, SHARPTESTBENCH, AND STATISTICAL VERIFICATION PIPELINES PASSED!" -ForegroundColor Green
