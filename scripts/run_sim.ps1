param(
    [string]$SharpTestBenchDir = "J:\dev\SharpTestBench",
    [string]$MsysBin           = "J:\dev\tools\msys64\ucrt64\bin",
    [string]$MsysRoot          = "J:\dev\tools\msys64\ucrt64",
    [int]$SampleScale          = 2
)
$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$Rtl  = Join-Path $Root "rtl"
$Build = Join-Path $Root "build"
$HostDir = Join-Path $Build "stb-host"
$WorkDir = Join-Path $Build "stb-work"
$HostVpi = Join-Path $HostDir "sharptestbench_host.vpi"

New-Item -ItemType Directory -Force -Path $HostDir, $WorkDir | Out-Null
$env:Path = "$MsysBin;C:\Program Files\dotnet;" + $env:Path

# 1. Build SharpTestBench native VPI host if missing
if (-not (Test-Path $HostVpi)) {
    Write-Host "=== Building SharpTestBench Native VPI Host ===" -ForegroundColor Cyan
    $stbNative = Join-Path $SharpTestBenchDir "native"
    $vpiInc = Join-Path $MsysRoot "include\iverilog"
    $vpiLib = Join-Path $MsysRoot "lib"
    $dotnetHeaders = (Get-ChildItem 'C:\Program Files\dotnet\packs\Microsoft.NETCore.App.Host.win-x64' | Sort-Object Name | Select-Object -Last 1).FullName + '\runtimes\win-x64\native'
    & g++ -shared -static -std=c++20 -O3 -flto -g -DNDEBUG -DSTB_HOST_BUILD -fvisibility=hidden `
        -ftree-loop-vectorize -ftree-slp-vectorize -Wall -Wextra -Werror `
        "$stbNative\host.cpp" "$stbNative\abi.cpp" "$stbNative\vpi_callbacks.cpp" "$stbNative\vpi_bootstrap.cpp" `
        -I $vpiInc -I $dotnetHeaders -L $vpiLib -lvpi -o $HostVpi
    if ($LASTEXITCODE -ne 0) { throw "Failed to build SharpTestBench native VPI host" }
}

# 2. Build SharpTestBench C# test assembly
Write-Host "=== Building SharpTestBench Test Assembly ===" -ForegroundColor Cyan
& dotnet build "$Root\tb\RandomVerilog.Tests\RandomVerilog.Tests.csproj" -c Release "-p:SharpTestBenchDir=$SharpTestBenchDir" --nologo -v minimal
if ($LASTEXITCODE -ne 0) { throw "Failed to build RandomVerilog.Tests" }

# 3. Elaborate RTL with Icarus Verilog
Write-Host "=== Compiling SystemVerilog RTL (Icarus Verilog -g2012) ===" -ForegroundColor Cyan
& iverilog -g2012 -Wall -I $Rtl -s rng_axi_top -o "$WorkDir\top.vvp" `
    "$Rtl\rng_clz32.sv" "$Rtl\rng_gauss_lut.sv" "$Rtl\rng_exp_lut.sv" "$Rtl\rng_ca90_150.sv" `
    "$Rtl\rng_dist_gaussian.sv" "$Rtl\rng_dist_exp.sv" "$Rtl\rng_dist_engine.sv" "$Rtl\rng_axi_top.sv"
if ($LASTEXITCODE -ne 0) { throw "iverilog compilation failed" }

# 4. Run SharpTestBench simulation
Write-Host "=== Running SharpTestBench Simulation (RNG_SAMPLE_SCALE=$SampleScale) ===" -ForegroundColor Cyan
$fxr = (Get-ChildItem 'C:\Program Files\dotnet\host\fxr' | Sort-Object Name | Select-Object -Last 1).FullName + '\hostfxr.dll'
$asm = "$Root\tb\RandomVerilog.Tests\bin\Release\net11.0\RandomVerilog.Tests.dll"
$cfg = "$Root\tb\RandomVerilog.Tests\bin\Release\net11.0\RandomVerilog.Tests.runtimeconfig.json"
$samplesOut = Join-Path $Build "sim_samples.json"

$env:CS_HOSTFXR = $fxr
$env:CS_CONFIG = $cfg
$env:CS_ASSEMBLY = $asm
$env:CS_TOPLEVEL = 'rng_axi_top'
$env:CS_ENTRY_TYPE = 'Entry, RandomVerilog.Tests'
$env:CS_RESULTS = "$WorkDir\rng-results.json"
$env:CS_TRACE = "$WorkDir\rng-trace.txt"
$env:CS_NATIVE_HOST = $HostVpi
$env:DOTNET_ROOT = 'C:\Program Files\dotnet'
$env:RNG_SAMPLES_OUT = $samplesOut
$env:RNG_SAMPLE_SCALE = "$SampleScale"

& vvp -m $HostVpi "$WorkDir\top.vvp"
if ($LASTEXITCODE -ne 0) { throw "SharpTestBench simulation failed (exit $LASTEXITCODE)" }

# 5. Evaluate standard statistical metrics & render SVG/HTML distribution graphs
Write-Host "`n=== Evaluating Statistical Metrics & Rendering Distribution Charts ===" -ForegroundColor Cyan
& dotnet run --project "$Root\tb\RandomVerilog.Stats\RandomVerilog.Stats.csproj" -c Release -- $samplesOut "$Root\docs"
if ($LASTEXITCODE -ne 0) { throw "Statistical quality gates failed" }
