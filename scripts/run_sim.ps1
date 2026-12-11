param(
    [string]$SharpTestBenchDir = "J:\dev\SharpTestBench",
    [string]$MsysBin           = "J:\dev\tools\msys64\ucrt64\bin",
    [string]$MsysRoot          = "J:\dev\tools\msys64\ucrt64",
    [int]$SampleScale          = 2
)
$ErrorActionPreference = "Stop"
$Root    = Split-Path -Parent $PSScriptRoot
$Rtl     = Join-Path $Root "rtl"
$Build   = Join-Path $Root "build"
$HostDir = Join-Path $Build "stb-host"
$WorkDir = Join-Path $Build "stb-work"
$AwgnDir = Join-Path $Build "stb-awgn"
$CppOut  = Join-Path $Build "cpp26"
$HostVpi = Join-Path $HostDir "sharptestbench_host.vpi"
$CppDll  = Join-Path $CppOut "random_verilog_cpp26.dll"

New-Item -ItemType Directory -Force -Path $HostDir, $WorkDir, $AwgnDir, $CppOut | Out-Null
$env:Path = "$MsysBin;C:\Program Files\dotnet;" + $env:Path

# 1. Build C++26 std::simd bit-true shared library & benchmark
Write-Host "=== 1. Building C++26 std::simd Bit-True Library & Self-Test ===" -ForegroundColor Cyan
& g++ -std=c++26 -O3 -mavx2 -Wall -Wextra -Werror -shared -static -I "$Root\cpp26\include" "$Root\cpp26\src\rng_capi.cpp" -o $CppDll
if ($LASTEXITCODE -ne 0) { throw "Failed to build C++26 std::simd DLL" }
& g++ -std=c++26 -O3 -mavx2 -Wall -Wextra -Werror -static -I "$Root\cpp26\include" "$Root\cpp26\src\bench_simd.cpp" -o "$CppOut\bench_simd.exe"
if ($LASTEXITCODE -ne 0) { throw "Failed to build C++26 bench_simd.exe" }
& "$CppOut\bench_simd.exe"
if ($LASTEXITCODE -ne 0) { throw "C++26 std::simd self-test failed" }

# 2. Build SharpTestBench native VPI host if missing
if (-not (Test-Path $HostVpi)) {
    Write-Host "`n=== 2. Building SharpTestBench Native VPI Host ===" -ForegroundColor Cyan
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

# 3. Build BOTH SharpTestBench C# test assemblies
Write-Host "`n=== 3. Building SharpTestBench Test Assemblies ===" -ForegroundColor Cyan
& dotnet build "$Root\tb\RandomVerilog.Tests\RandomVerilog.Tests.csproj" -c Release "-p:SharpTestBenchDir=$SharpTestBenchDir" --nologo -v minimal
if ($LASTEXITCODE -ne 0) { throw "Failed to build RandomVerilog.Tests" }
& dotnet build "$Root\tb\RandomVerilog.AwgnTests\RandomVerilog.AwgnTests.csproj" -c Release "-p:SharpTestBenchDir=$SharpTestBenchDir" --nologo -v minimal
if ($LASTEXITCODE -ne 0) { throw "Failed to build RandomVerilog.AwgnTests" }

$fxr = (Get-ChildItem 'C:\Program Files\dotnet\host\fxr' | Sort-Object Name | Select-Object -Last 1).FullName + '\hostfxr.dll'
$env:CS_HOSTFXR     = $fxr
$env:CS_NATIVE_HOST = $HostVpi
$env:DOTNET_ROOT    = 'C:\Program Files\dotnet'
$env:RV_CPP26_DLL   = $CppDll

# 4. Run SharpTestBench on rng_axi_top (ALL 14 distributions vs C++26 std::simd!)
Write-Host "`n=== 4. Running SharpTestBench: rng_axi_top (14 Distributions vs C++26 std::simd) ===" -ForegroundColor Cyan
& iverilog -g2012 -Wall -I $Rtl -s rng_axi_top -o "$WorkDir\top.vvp" `
    "$Rtl\rng_clz32.sv" "$Rtl\rng_gauss_lut.sv" "$Rtl\rng_exp_lut.sv" `
    "$Rtl\rng_sqrt_lut.sv" "$Rtl\rng_inv_sqrt_lut.sv" "$Rtl\rng_cauchy_lut.sv" `
    "$Rtl\rng_ca90_150.sv" "$Rtl\rng_dist_gaussian.sv" "$Rtl\rng_dist_exp.sv" `
    "$Rtl\rng_dist_rayleigh.sv" "$Rtl\rng_dist_cauchy.sv" "$Rtl\rng_inv_sqrt.sv" `
    "$Rtl\rng_dist_pink.sv" "$Rtl\rng_dist_engine.sv" "$Rtl\rng_axi_top.sv"
if ($LASTEXITCODE -ne 0) { throw "iverilog failed: rng_axi_top" }

$samplesOut = Join-Path $Build "sim_samples.json"
$env:CS_CONFIG        = "$Root\tb\RandomVerilog.Tests\bin\Release\net11.0\RandomVerilog.Tests.runtimeconfig.json"
$env:CS_ASSEMBLY      = "$Root\tb\RandomVerilog.Tests\bin\Release\net11.0\RandomVerilog.Tests.dll"
$env:CS_TOPLEVEL      = 'rng_axi_top'
$env:CS_ENTRY_TYPE    = 'Entry, RandomVerilog.Tests'
$env:CS_RESULTS       = "$WorkDir\rng-results.json"
$env:CS_TRACE         = "$WorkDir\rng-trace.txt"
$env:RNG_SAMPLES_OUT  = $samplesOut
$env:RNG_SAMPLE_SCALE = "$SampleScale"
& vvp -m $HostVpi "$WorkDir\top.vvp"
if ($LASTEXITCODE -ne 0) { throw "SharpTestBench rng_axi_top failed (exit $LASTEXITCODE)" }

# 5. Run SharpTestBench on rng_awgn_channel (Real + Complex 16-QAM I/Q vs C++26 std::simd!)
Write-Host "`n=== 5. Running SharpTestBench: rng_awgn_channel (Real & 16-QAM I/Q vs C++26 std::simd) ===" -ForegroundColor Cyan
& iverilog -g2012 -Wall -I $Rtl -s rng_awgn_channel -o "$AwgnDir\awgn.vvp" `
    "$Rtl\rng_clz32.sv" "$Rtl\rng_gauss_lut.sv" "$Rtl\rng_ca90_150.sv" `
    "$Rtl\rng_dist_gaussian.sv" "$Rtl\rng_awgn_channel.sv"
if ($LASTEXITCODE -ne 0) { throw "iverilog failed: rng_awgn_channel" }

$awgnOut = Join-Path $Build "awgn_samples.json"
$env:CS_CONFIG        = "$Root\tb\RandomVerilog.AwgnTests\bin\Release\net11.0\RandomVerilog.AwgnTests.runtimeconfig.json"
$env:CS_ASSEMBLY      = "$Root\tb\RandomVerilog.AwgnTests\bin\Release\net11.0\RandomVerilog.AwgnTests.dll"
$env:CS_TOPLEVEL      = 'rng_awgn_channel'
$env:CS_ENTRY_TYPE    = 'Entry, RandomVerilog.AwgnTests'
$env:CS_RESULTS       = "$AwgnDir\awgn-results.json"
$env:CS_TRACE         = "$AwgnDir\awgn-trace.txt"
$env:AWGN_SAMPLES_OUT = $awgnOut
& vvp -m $HostVpi "$AwgnDir\awgn.vvp"
if ($LASTEXITCODE -ne 0) { throw "SharpTestBench rng_awgn_channel failed (exit $LASTEXITCODE)" }

# 6. Evaluate all statistical metrics & render 7 SVG charts + HTML dashboard
Write-Host "`n=== 6. Evaluating Statistical Metrics & Rendering 7 SVG Charts + HTML Report ===" -ForegroundColor Cyan
& dotnet run --project "$Root\tb\RandomVerilog.Stats\RandomVerilog.Stats.csproj" -c Release -- $samplesOut "$Root\docs" $awgnOut
if ($LASTEXITCODE -ne 0) { throw "Statistical quality gates failed" }
