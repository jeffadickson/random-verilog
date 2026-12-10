using System.Text.Json;
using RandomVerilog.Stats;

string samplesPath = args.Length > 0 ? args[0] : Path.GetFullPath("build/sim_samples.json");
string docsDir = args.Length > 1 ? args[1] : Path.GetFullPath("docs");
string chartsDir = Path.Combine(docsDir, "charts");
Directory.CreateDirectory(chartsDir);

var opts = new JsonSerializerOptions { PropertyNameCaseInsensitive = true };
var payload = JsonSerializer.Deserialize<SimPayload>(File.ReadAllText(samplesPath), opts)
    ?? throw new InvalidDataException("Could not parse " + samplesPath);

var ds = payload.Datasets;

// Evaluate CA-90/150 PRNG core modes + weak seed 64'h1 (warmed)
var ca1        = StatEvaluator.EvaluatePrngCore("CA-90/150 1-step raw [31:0]", ds["ca_1step_raw"]);
var ca4        = StatEvaluator.EvaluatePrngCore("CA-90/150 4-step site-spaced", ds["ca_4step_raw"]);
var unif       = StatEvaluator.EvaluatePrngCore("CA-90/150 4-step ARX-whitened", ds["uniform_u32"]);
var weakWarmed = StatEvaluator.EvaluatePrngCore("CA-90/150 seed=64'h1 (warmed)", ds["weak_seed_warmed"]);

// Full NIST SP 800-22 + Dieharder + Ljung-Box Battery
var nistDefault    = NistBattery.Run(ds["uniform_u32"], unif);
var nistWeakWarmed = NistBattery.Run(ds["weak_seed_warmed"], weakWarmed);

// Evaluate Continuous Distributions
var ranged   = StatEvaluator.EvaluateUniformRanged("Uniform [100,1100)", ds["uniform_ranged"], 100U, 1000U);
var gaussStd = StatEvaluator.EvaluateGaussian("Gaussian N(0, 1)", ds["gaussian_std"], 0.0, 1.0);
var gaussAff = StatEvaluator.EvaluateGaussian("Gaussian N(10, 2.5)", ds["gaussian_affine"], 10.0, 2.5);
var expM     = StatEvaluator.EvaluateExponential("Exponential(lambda=1)", ds["exponential"], 1.0);
var lapM     = StatEvaluator.EvaluateLaplace("Laplace(0, b=1)", ds["laplace"], 0.0, 1.0);

// Evaluate Discrete Distributions (+ exact zero-bias Uniform [0, 3))
var span3M = StatEvaluator.EvaluateDiscrete("Zero-Bias Uniform [0,3)", ds["uniform_span3"],
    k => (k >= 0 && k < 3) ? 1.0 / 3.0 : 0.0, 2, 1.0, Math.Sqrt(2.0 / 3.0), 0.0, -1.5);
var bernM  = StatEvaluator.EvaluateDiscrete("Bernoulli(0.3)", ds["bernoulli"],
    k => k == 1 ? 0.3 : (k == 0 ? 0.7 : 0.0), 1, 0.3, Math.Sqrt(0.21), (1 - 0.6) / Math.Sqrt(0.21), (1 - 6 * 0.21) / 0.21);
var binomM = StatEvaluator.EvaluateDiscrete("Binomial(20, 0.4)", ds["binomial"],
    k => StatMath.BinomialPmf(k, 20, 0.4), 20, 8.0, Math.Sqrt(4.8), (1 - 0.8) / Math.Sqrt(4.8), (1 - 6 * 0.24) / 4.8);
var poisM  = StatEvaluator.EvaluateDiscrete("Poisson(4.5)", ds["poisson"],
    k => StatMath.PoissonPmf(k, 4.5), 15, 4.5, Math.Sqrt(4.5), 1.0 / Math.Sqrt(4.5), 1.0 / 4.5);
var geomM  = StatEvaluator.EvaluateDiscrete("Geometric(0.25)", ds["geometric"],
    k => StatMath.GeometricPmf(k, 0.25), 18, 3.0, Math.Sqrt(12.0), (2 - 0.25) / Math.Sqrt(0.75), 6.0 + 0.0625 / 0.75);

// Print crisp console scorecard
Console.WriteLine("=====================================================================================================");
Console.WriteLine($" random-verilog Statistical Evaluation ({payload.TotalCycles:N0} RTL cycles, {payload.AxisStallsVerified:N0} AXI-Stream stalls)");
Console.WriteLine("=====================================================================================================");
void PrintPrng(PrngCoreMetrics m) =>
    Console.WriteLine($" {m.Name,-30} N={m.Count,5} | 1D-χ²p={m.Chi2_1D_P:F3} 2D-χ²={m.Chi2_2D,7:F1}(p={m.Chi2_2D_P:F3}) KS-p={m.KsP:F3} Mono-p={m.MonobitP:F3} Runs-p={m.RunsP:F3} H={m.ByteEntropyBits:F4} | {(m.Passed ? "PASS" : "BASELINE-FAIL")}");

PrintPrng(ca1);
PrintPrng(ca4);
PrintPrng(unif);
PrintPrng(weakWarmed);
Console.WriteLine("-----------------------------------------------------------------------------------------------------");
void PrintNist(string label, NistBatteryResult r) =>
    Console.WriteLine($" NIST/Diehard {label,-18} | Blk={r.BlockFreqP:F3} Lng={r.LongestRunP:F3} CF={r.CusumFwdP:F3} CB={r.CusumBwdP:F3} ApEn={r.ApEnP:F3} 3D={r.Serial3DP:F3} Bday={r.BirthdayP:F3} LB20={r.LjungBoxP:F3} | {(r.AllPassed ? "11/11 PASS" : "FAIL")}");

PrintNist("Default Seed", nistDefault);
PrintNist("Weak Seed 64'h1", nistWeakWarmed);
Console.WriteLine("-----------------------------------------------------------------------------------------------------");
void PrintCont(ContinuousMetrics m) =>
    Console.WriteLine($" {m.Name,-24} N={m.Moments.Count,5} | μ={m.Moments.Mean,7:F3}({m.Moments.ExpectedMean,5:F2}) σ={m.Moments.StdDev,6:F3}({m.Moments.ExpectedStdDev,5:F2}) KS-p={m.KsPValue:F3} χ²-p={m.Chi2PValue:F3}" +
        (m.AndersonDarlingPValue is double adp ? $" AD-p={adp:F3} JB-p={m.JarqueBeraPValue:F3} LB-p={m.Extra["ljung_box_p"]:F3}" : "") + $" | {(m.Passed ? "PASS" : "FAIL")}");

PrintCont(ranged);
PrintCont(gaussStd);
PrintCont(gaussAff);
PrintCont(expM);
PrintCont(lapM);
Console.WriteLine("-----------------------------------------------------------------------------------------------------");
void PrintDisc(DiscreteMetrics m) =>
    Console.WriteLine($" {m.Name,-24} N={m.Moments.Count,5} | μ={m.Moments.Mean,7:F3}({m.Moments.ExpectedMean,5:F2}) σ={m.Moments.StdDev,6:F3}({m.Moments.ExpectedStdDev,5:F2}) χ²({m.Chi2Df,2})={m.Chi2Stat,5:F2} p={m.Chi2PValue:F3} TVD={m.TotalVariationDist:F4} KL={m.KlDivergence:F5} | {(m.Passed ? "PASS" : "FAIL")}");

PrintDisc(span3M);
PrintDisc(bernM);
PrintDisc(binomM);
PrintDisc(poisM);
PrintDisc(geomM);
Console.WriteLine("=====================================================================================================");

double[] ToUnif(uint[] a) => a.Select(v => v / 4294967296.0).ToArray();
double[] ToQ16S(uint[] a) => a.Select(v => unchecked((int)v) / 65536.0).ToArray();
double[] ToQ16U(uint[] a) => a.Select(v => v / 65536.0).ToArray();

var unifD = ToUnif(ds["uniform_u32"]);
var gStdD = ToQ16S(ds["gaussian_std"]);
var gAffD = ToQ16S(ds["gaussian_affine"]);
var expD  = ToQ16U(ds["exponential"]);
var lapD  = ToQ16S(ds["laplace"]);

string svgAll   = ChartRenderer.RenderAllDistributionsSvg(unifD, unif, gStdD, gaussStd, expD, expM, lapD, lapM, bernM, binomM, poisM, geomM);
string svgGauss = ChartRenderer.RenderGaussianDiagnosticsSvg(gStdD, gaussStd, gAffD, gaussAff);
string svgCa    = ChartRenderer.RenderCaComparisonSvg(ds["ca_1step_raw"], ca1, ds["ca_4step_raw"], ca4, ds["uniform_u32"], unif);
string svgUnif  = ChartRenderer.RenderUniformDiagnosticsSvg(unifD, unif, ranged);
string svgNist  = ChartRenderer.RenderNistAndWeakSeedSvg(nistDefault, nistWeakWarmed, ds["weak_seed_unwarmed"], ds["weak_seed_warmed"], span3M);

File.WriteAllText(Path.Combine(chartsDir, "all_distributions.svg"), svgAll);
File.WriteAllText(Path.Combine(chartsDir, "gaussian_awgn_diagnostics.svg"), svgGauss);
File.WriteAllText(Path.Combine(chartsDir, "ca90_150_comparison.svg"), svgCa);
File.WriteAllText(Path.Combine(chartsDir, "uniform_diagnostics.svg"), svgUnif);
File.WriteAllText(Path.Combine(chartsDir, "nist_and_weak_seed.svg"), svgNist);

string html = ChartRenderer.RenderHtmlReport(
    payload.TotalCycles, payload.AxisStallsVerified,
    ca1, ca4, unif, nistDefault, nistWeakWarmed, ranged, span3M, gaussStd, gaussAff, expM, lapM,
    bernM, binomM, poisM, geomM, svgAll, svgGauss, svgCa, svgUnif, svgNist);
File.WriteAllText(Path.Combine(docsDir, "report.html"), html);

var summary = new
{
    payload.GeneratedUtc,
    payload.TotalCycles,
    payload.AxisStallsVerified,
    prngCore = new[] { ca1, ca4, unif, weakWarmed },
    nistBattery = new { defaultSeed = nistDefault, weakSeed64h1Warmed = nistWeakWarmed },
    continuous = new[] { ranged, gaussStd, gaussAff, expM, lapM },
    discrete = new[] { span3M, bernM, binomM, poisM, geomM }
};
File.WriteAllText(Path.Combine(docsDir, "metrics_summary.json"),
    JsonSerializer.Serialize(summary, new JsonSerializerOptions { WriteIndented = true }));

Console.WriteLine($"Wrote 5 SVG charts to {chartsDir}");
Console.WriteLine($"Wrote HTML report to  {Path.Combine(docsDir, "report.html")}");

bool allOk = ca4.Passed && unif.Passed && weakWarmed.Passed
          && nistDefault.AllPassed && nistWeakWarmed.AllPassed
          && ranged.Passed && span3M.Passed && gaussStd.Passed && gaussAff.Passed
          && expM.Passed && lapM.Passed && bernM.Passed && binomM.Passed && poisM.Passed && geomM.Passed;
if (!allOk)
{
    Console.Error.WriteLine("ERROR: One or more distribution or NIST SP 800-22 quality gates FAILED!");
    Environment.Exit(1);
}
Console.WriteLine("ALL STATISTICAL, NIST SP 800-22, DIEHARDER, AND WEAK-SEED QUALITY GATES PASSED!");

sealed record SimPayload(string GeneratedUtc, long TotalCycles, long AxisStallsVerified, Dictionary<string, uint[]> Datasets);
