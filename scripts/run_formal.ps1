param(
    [string]$VeloFormal = "J:\dev\veloformal\VeloFormal\target\release\veloformal.exe",
    [string]$OssCadBin  = "J:\dev\veloformal\.tools\oss-cad-suite\bin",
    [string]$OssCadLib  = "J:\dev\veloformal\.tools\oss-cad-suite\lib",
    [string]$Solver     = "bitwuzla"
)
$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$Rtl  = Join-Path $Root "rtl"
$Form = Join-Path $Root "formal"

if (Test-Path $OssCadBin) { $env:Path = "$OssCadBin;$OssCadLib;" + $env:Path }

Write-Host "=== 1. VeloFormal AutoCheck (Zero-SVA Bug Hunting) ===" -ForegroundColor Cyan
& $VeloFormal autocheck "$Rtl\rng_ca90_150.sv" --top rng_ca90_150
if ($LASTEXITCODE -ne 0) { throw "autocheck failed: rng_ca90_150" }
& $VeloFormal autocheck "$Rtl\rng_clz32.sv" "$Rtl\rng_gauss_lut.sv" "$Rtl\rng_dist_gaussian.sv" --top rng_dist_gaussian
if ($LASTEXITCODE -ne 0) { throw "autocheck failed: rng_dist_gaussian" }
& $VeloFormal autocheck "$Rtl\rng_clz32.sv" "$Rtl\rng_exp_lut.sv" "$Rtl\rng_dist_exp.sv" --top rng_dist_exp
if ($LASTEXITCODE -ne 0) { throw "autocheck failed: rng_dist_exp" }
& $VeloFormal autocheck -I $Rtl "$Rtl\rng_clz32.sv" "$Rtl\rng_gauss_lut.sv" "$Rtl\rng_exp_lut.sv" "$Rtl\rng_ca90_150.sv" "$Rtl\rng_dist_gaussian.sv" "$Rtl\rng_dist_exp.sv" "$Rtl\rng_dist_engine.sv" "$Rtl\rng_axi_top.sv" --top rng_axi_top
if ($LASTEXITCODE -ne 0) { throw "autocheck failed: rng_axi_top" }

Write-Host "`n=== 2. VeloFormal SLEC Equivalence Check (Balanced Tree CLZ == Behavioral Reference) ===" -ForegroundColor Cyan
& $VeloFormal equiv --gold "$Form\rng_clz32_ref.sv" --gold-top rng_clz32_ref --gate "$Rtl\rng_clz32.sv" --gate-top rng_clz32 --solver $Solver
if ($LASTEXITCODE -ne 0) { throw "SLEC equiv failed: rng_clz32" }

Write-Host "`n=== 3. VeloFormal Unbounded Contract Proofs + Vacuity ===" -ForegroundColor Cyan
& $VeloFormal contract "$Rtl\rng_ca90_150.sv" --spec "$Form\rng_ca90_150.vfc" --top rng_ca90_150 --vacuity --solver $Solver
if ($LASTEXITCODE -ne 0) { throw "contract failed: rng_ca90_150" }

& $VeloFormal contract "$Rtl\rng_clz32.sv" "$Rtl\rng_gauss_lut.sv" "$Rtl\rng_dist_gaussian.sv" --spec "$Form\rng_dist_gaussian.vfc" --top rng_dist_gaussian --vacuity --solver $Solver
if ($LASTEXITCODE -ne 0) { throw "contract failed: rng_dist_gaussian" }

& $VeloFormal contract "$Rtl\rng_clz32.sv" "$Rtl\rng_exp_lut.sv" "$Rtl\rng_dist_exp.sv" --spec "$Form\rng_dist_exp.vfc" --top rng_dist_exp --vacuity --solver $Solver
if ($LASTEXITCODE -ne 0) { throw "contract failed: rng_dist_exp" }

& $VeloFormal contract -I $Rtl "$Rtl\rng_clz32.sv" "$Rtl\rng_gauss_lut.sv" "$Rtl\rng_exp_lut.sv" "$Rtl\rng_dist_gaussian.sv" "$Rtl\rng_dist_exp.sv" "$Rtl\rng_dist_engine.sv" --spec "$Form\rng_dist_engine.vfc" --top rng_dist_engine --engine kind --depth 5 --vacuity --solver $Solver
if ($LASTEXITCODE -ne 0) { throw "contract failed: rng_dist_engine" }

& $VeloFormal contract -I $Rtl "$Rtl\rng_clz32.sv" "$Rtl\rng_gauss_lut.sv" "$Rtl\rng_exp_lut.sv" "$Rtl\rng_ca90_150.sv" "$Rtl\rng_dist_gaussian.sv" "$Rtl\rng_dist_exp.sv" "$Rtl\rng_dist_engine.sv" "$Rtl\rng_axi_top.sv" --spec "$Form\rng_axi_top.vfc" --top rng_axi_top --engine kind --depth 8 --vacuity --solver $Solver
if ($LASTEXITCODE -ne 0) { throw "contract failed: rng_axi_top" }

Write-Host "`n=== 4. 4-Gate Anti-Cheating Trust Audit (rng_ca90_150) ===" -ForegroundColor Cyan
& $VeloFormal audit "$Rtl\rng_ca90_150.sv" --spec "$Form\rng_ca90_150.vfc" --top rng_ca90_150 --solver $Solver
if ($LASTEXITCODE -ne 0) { throw "audit failed: rng_ca90_150" }

Write-Host "`n=== 5. Export Portable IEEE 1800 SVA Bind Files ===" -ForegroundColor Cyan
New-Item -ItemType Directory -Force -Path "$Form\sva" | Out-Null
foreach ($name in @('rng_ca90_150','rng_dist_gaussian','rng_dist_exp','rng_dist_engine','rng_axi_top')) {
    & $VeloFormal emit-sva "$Form\$name.vfc" -o "$Form\sva\${name}_sva.sv"
    if ($LASTEXITCODE -ne 0) { throw "emit-sva failed: $name" }
}

Write-Host "`nALL FORMAL VERIFICATION GATES PASSED!" -ForegroundColor Green
