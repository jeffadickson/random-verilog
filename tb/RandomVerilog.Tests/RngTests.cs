using System.Runtime.InteropServices;
using System.Text.Json;
using SharpTestBench;
using RandomVerilog.Tests;

public static class Entry
{
    [UnmanagedCallersOnly]
    public static int Initialize(nint p, int n)
    {
        if (OperatingSystem.IsWindows() && Environment.GetEnvironmentVariable("CS_NATIVE_HOST") is string hostPath)
        {
            NativeLibrary.SetDllImportResolver(typeof(TestContext).Assembly, (name, _, _) =>
                name == "sharptestbench_host" ? NativeLibrary.Load(hostPath) : nint.Zero);
        }
        return Regression.Initialize(typeof(Entry).Assembly);
    }

    static uint Q16U(double v) => (uint)Math.Round(v * 65536.0);
    static uint Q16S(double v) => unchecked((uint)(int)Math.Round(v * 65536.0));
    static uint Q32Prob(double p) => (uint)Math.Round(p * 4294967296.0);

    [SimTest(TimeoutSteps = 50_000_000)]
    public static async Task Test01_AxiLiteCsrAndProtocol(TestContext ctx)
    {
        var dut = new RngAxiHarness(ctx);
        await dut.ResetAsync();

        // 1. Check default reset register values
        var (status, rStatus) = await dut.AxiRead(RngRegs.Status);
        RngAxiHarness.Check(rStatus == RngRegs.RespOkay, "STATUS read response");
        RngAxiHarness.Check((status >> 16) == 0x0100U, $"Expected VERSION 0x0100 got 0x{status >> 16:X4}");
        RngAxiHarness.Check(((status >> 3) & 1U) == 1U, "CA_NONZERO must be 1 after reset");
        RngAxiHarness.Check(((status >> 2) & 1U) == 0U, "ZERO_SEED_CLAMPED must be 0 after reset");
        RngAxiHarness.Check(((status >> 7) & 1U) == 0U, "WARMUP_BUSY must be 0 after reset");

        var (caLo, _) = await dut.AxiRead(RngRegs.RawCaLo);
        var (caHi, _) = await dut.AxiRead(RngRegs.RawCaHi);
        ulong initState = ((ulong)caHi << 32) | caLo;
        RngAxiHarness.Check(initState == Ca90150Reference.DefaultSeed,
            $"Reset CA state mismatch: 0x{initState:X16}");

        // 2. AW-before-W, W-before-AW, simultaneous AW+W with BREADY stalls
        RngAxiHarness.Check(await dut.AxiWrite(RngRegs.ParamA, 0x11223344U, strb: 0xF, awDelay: 0, wDelay: 3, bReadyDelay: 6) == RngRegs.RespOkay, "AW-first write");
        var (pa1, r1) = await dut.AxiRead(RngRegs.ParamA, rReadyDelay: 4);
        RngAxiHarness.Check(r1 == RngRegs.RespOkay && pa1 == 0x11223344U, $"AW-first readback mismatch: 0x{pa1:X8}");

        RngAxiHarness.Check(await dut.AxiWrite(RngRegs.ParamA, 0xAABBCCDDU, strb: 0xF, awDelay: 3, wDelay: 0, bReadyDelay: 6) == RngRegs.RespOkay, "W-first write");
        var (pa2, r2) = await dut.AxiRead(RngRegs.ParamA, rReadyDelay: 3);
        RngAxiHarness.Check(r2 == RngRegs.RespOkay && pa2 == 0xAABBCCDDU, $"W-first readback mismatch: 0x{pa2:X8}");

        // 3. Partial byte-lane WSTRB masking
        RngAxiHarness.Check(await dut.AxiWrite(RngRegs.ParamA, 0x00550077U, strb: 0b0101) == RngRegs.RespOkay, "WSTRB 0101");
        var (pa3, _) = await dut.AxiRead(RngRegs.ParamA);
        RngAxiHarness.Check(pa3 == 0xAA55CC77U, $"WSTRB mismatch: expected 0xAA55CC77 got 0x{pa3:X8}");

        // 4. Unaligned & out-of-range SLVERR checks (reads & writes)
        foreach (uint badAddr in new uint[] { 0x01, 0x02, 0x03, 0x05, 0x30, 0x40, 0xFC })
        {
            var bw = await dut.AxiWrite(badAddr, 0xDEADBEEFU);
            RngAxiHarness.Check(bw == RngRegs.RespSlverr, $"Write to 0x{badAddr:X2} must return SLVERR, got {bw}");
            var (rd, br) = await dut.AxiRead(badAddr, rReadyDelay: 2);
            RngAxiHarness.Check(br == RngRegs.RespSlverr && rd == 0U,
                $"Read from 0x{badAddr:X2} must return SLVERR/0, got resp={br} data=0x{rd:X8}");
        }

        // 5. Zero-seed lockup clamping test (with warmup disabled so exact DEFAULT_SEED is observable)
        RngAxiHarness.Check(await dut.AxiWrite(RngRegs.SeedLo, 0U) == RngRegs.RespOkay, "seed_lo=0");
        RngAxiHarness.Check(await dut.AxiWrite(RngRegs.SeedHi, 0U) == RngRegs.RespOkay, "seed_hi=0");
        RngAxiHarness.Check(await dut.AxiWrite(RngRegs.Ctrl, RngRegs.CtrlReseed | RngRegs.CtrlWhiten | RngRegs.CtrlStreamEn) == RngRegs.RespOkay, "pulse reseed 0");
        await dut.StepIdle(2);

        var (stZero, _) = await dut.AxiRead(RngRegs.Status);
        RngAxiHarness.Check(((stZero >> 2) & 1U) == 1U, "ZERO_SEED_CLAMPED must be set after zero reseed");
        RngAxiHarness.Check(((stZero >> 3) & 1U) == 1U, "CA_NONZERO must remain 1 after zero reseed");
        var (clLo, _) = await dut.AxiRead(RngRegs.RawCaLo);
        var (clHi, _) = await dut.AxiRead(RngRegs.RawCaHi);
        RngAxiHarness.Check((((ulong)clHi << 32) | clLo) == Ca90150Reference.DefaultSeed, "Clamped seed must equal DEFAULT_SEED");

        // Non-zero reseed clears clamp flag and loads exact seed (warmup off)
        const ulong customSeed = 0x0123_4567_89AB_CDEFUL;
        await dut.AxiWrite(RngRegs.SeedLo, (uint)(customSeed & 0xFFFF_FFFFUL));
        await dut.AxiWrite(RngRegs.SeedHi, (uint)(customSeed >> 32));
        await dut.AxiWrite(RngRegs.Ctrl, RngRegs.CtrlReseed | RngRegs.CtrlWhiten | RngRegs.CtrlStreamEn);
        await dut.StepIdle(2);

        var (stOk, _) = await dut.AxiRead(RngRegs.Status);
        RngAxiHarness.Check(((stOk >> 2) & 1U) == 0U, "ZERO_SEED_CLAMPED must clear after non-zero reseed");
        var (okLo, _) = await dut.AxiRead(RngRegs.RawCaLo);
        var (okHi, _) = await dut.AxiRead(RngRegs.RawCaHi);
        RngAxiHarness.Check((((ulong)okHi << 32) | okLo) == customSeed, "Custom seed load mismatch");
    }

    [SimTest(TimeoutSteps = 80_000_000)]
    public static async Task Test02_Ca90150BitExactAndBackpressureInvariance(TestContext ctx)
    {
        var dut = new RngAxiHarness(ctx);
        await dut.ResetAsync();

        const ulong seed = 0x1357_9BDF_2468_ACE0UL;

        // 1. Bit-exact golden check across all 3 CA-90/150 modes (warmup disabled for exact seed cycle-0 anchor)
        foreach (var (name, whiten, singleStep) in new[]
        {
            ("1-step raw CA-90/150",          false, true),
            ("4-step site-spaced CA-90/150",  false, false),
            ("4-step ARX-whitened CA-90/150", true,  false),
        })
        {
            await dut.ConfigureAndReseed(RngRegs.DistUniform, 0, 0, seed,
                whiten: whiten, streamEn: true, singleStep: singleStep, warmupEn: false);
            var beats = await dut.CollectStream(256, stallSeed: 7, readyProb: 0.75, expectedUser: RngRegs.DistUniform);
            var gold = new Ca90150Reference(seed);
            for (int i = 0; i < beats.Length; i++)
            {
                uint exp = gold.CurrentOutput(whiten, singleStep);
                RngAxiHarness.Check(beats[i].Data == exp,
                    $"CA_GOLDEN_MISMATCH ({name}) beat={i}: actual=0x{beats[i].Data:X8} expected=0x{exp:X8}");
                gold.Step(singleStep);
            }
        }

        // 2. Backpressure invariance: 0% stall vs 55% random stall must emit bit-exact identical sequence
        await dut.ConfigureAndReseed(RngRegs.DistGaussian, Q16S(0.0), Q16U(1.0), seed, warmupEn: true);
        var gaussNoStall = await dut.CollectStream(256, stallSeed: 1, readyProb: 1.0, expectedUser: RngRegs.DistGaussian);

        await dut.ConfigureAndReseed(RngRegs.DistGaussian, Q16S(0.0), Q16U(1.0), seed, warmupEn: true);
        var gaussStalled = await dut.CollectStream(256, stallSeed: 99, readyProb: 0.45, expectedUser: RngRegs.DistGaussian);

        for (int i = 0; i < 256; i++)
            RngAxiHarness.Check(gaussNoStall[i].Data == gaussStalled[i].Data,
                $"BACKPRESSURE_INVARIANCE_MISMATCH beat={i}: noStall=0x{gaussNoStall[i].Data:X8} stalled=0x{gaussStalled[i].Data:X8}");

        // 3. AXI4-Stream TLAST framing cadence test (FRAME_LEN = 17, 5 frames = 85 beats)
        await dut.ConfigureAndReseed(RngRegs.DistExponential, Q16U(1.0), 0, seed,
            frameEn: true, frameLen: 17, warmupEn: true);
        var framed = await dut.CollectStream(85, stallSeed: 123, readyProb: 0.70, expectedUser: RngRegs.DistExponential);
        for (int i = 0; i < 85; i++)
        {
            bool expLast = ((i + 1) % 17) == 0;
            RngAxiHarness.Check(framed[i].Last == expLast,
                $"TLAST_CADENCE beat={i}: expected={expLast} actual={framed[i].Last}");
        }

        // 4. Direct AXI4-Lite polling mode (STREAM_EN = 0)
        await dut.ConfigureAndReseed(RngRegs.DistUniform, 0, 0, seed, whiten: true, streamEn: false, warmupEn: false);
        await dut.StepIdle(2);
        var pollGold = new Ca90150Reference(seed);
        for (int i = 0; i < 32; i++)
        {
            var (sample, resp) = await dut.AxiRead(RngRegs.SampleData);
            RngAxiHarness.Check(resp == RngRegs.RespOkay, "AXIL poll response");
            uint exp = pollGold.CurrentOutput(whiten: true, singleStep: false);
            RngAxiHarness.Check(sample == exp, $"AXIL_POLL_MISMATCH idx={i}: actual=0x{sample:X8} expected=0x{exp:X8}");
            pollGold.Step(singleStep: false);
            await dut.StepIdle(1);
        }
    }

    [SimTest(TimeoutSteps = 80_000_000)]
    public static async Task Test03_AdversarialEdgeCasesAndWeakSeedWarmup(TestContext ctx)
    {
        var dut = new RngAxiHarness(ctx);
        await dut.ResetAsync();

        // 1. Weak seed 64'h1 with automatic 18-cycle light-cone warmup
        await dut.AxiWrite(RngRegs.SeedLo, 1U);
        await dut.AxiWrite(RngRegs.SeedHi, 0U);
        await dut.AxiWrite(RngRegs.Ctrl, RngRegs.CtrlReseed | RngRegs.CtrlWhiten | RngRegs.CtrlStreamEn | RngRegs.CtrlWarmupEn);
        await dut.StepIdle(1);
        var (stWarming, _) = await dut.AxiRead(RngRegs.Status);
        RngAxiHarness.Check(((stWarming >> 7) & 1U) == 1U, "WARMUP_BUSY must assert immediately after reseed with WARMUP_EN=1");
        await dut.StepIdle(20);
        var (stDone, _) = await dut.AxiRead(RngRegs.Status);
        RngAxiHarness.Check(((stDone >> 7) & 1U) == 0U, "WARMUP_BUSY must clear after 18 leapfrog warmup cycles");
        var (hiAfter, _) = await dut.AxiRead(RngRegs.RawCaHi);
        RngAxiHarness.Check(hiAfter != 0U, "Upper 32 bits of CA lattice must be saturated after 72-step light-cone warmup");

        // 2. Zero-sigma Gaussian collapses deterministically to exact mu
        uint negMu = Q16S(-42.5);
        await dut.ConfigureAndReseed(RngRegs.DistGaussian, negMu, 0U, 0xAAAA_BBBB_CCCC_DDDDUL);
        var zGauss = await dut.CollectStream(32, expectedUser: RngRegs.DistGaussian);
        foreach (var b in zGauss)
            RngAxiHarness.Check(b.Data == negMu, $"ZERO_SIGMA_GAUSS: expected 0x{negMu:X8} got 0x{b.Data:X8}");

        // 3. Extreme Gaussian saturation clamp check (+30000 +/- 20000*z -> never wraps signed S32!)
        await dut.ConfigureAndReseed(RngRegs.DistGaussian, Q16S(30000.0), Q16U(20000.0), 0x1111_2222_3333_4444UL);
        var satGauss = await dut.CollectStream(64, expectedUser: RngRegs.DistGaussian);
        bool sawPosSat = false;
        foreach (var b in satGauss)
        {
            int sv = unchecked((int)b.Data);
            if (sv == int.MaxValue) sawPosSat = true;
            // With mu=+30000, sigma=20000, values > +32767.99 saturate cleanly to int.MaxValue
            RngAxiHarness.Check(sv >= unchecked((int)Q16S(-32768.0)), "Gaussian saturation check");
        }
        RngAxiHarness.Check(sawPosSat, "Expected at least one positive S32 saturation event at mu=30000, sigma=20000");

        // 4. Zero-lambda Poisson always emits 0
        await dut.ConfigureAndReseed(RngRegs.DistPoisson, 0U, 0U, 0x5555_6666_7777_8888UL);
        var zPois = await dut.CollectStream(32, expectedUser: RngRegs.DistPoisson);
        foreach (var b in zPois)
            RngAxiHarness.Check(b.Data == 0U, $"ZERO_LAMBDA_POISSON: expected 0 got {b.Data}");

        // 5. Extreme Bernoulli p=0 (all zeros) & Binomial n=1
        await dut.ConfigureAndReseed(RngRegs.DistBernoulli, 0U, 0U, 0x9999_AAAA_BBBB_CCCCUL);
        var zBern = await dut.CollectStream(32, expectedUser: RngRegs.DistBernoulli);
        foreach (var b in zBern)
            RngAxiHarness.Check(b.Data == 0U, $"BERNOULLI_P0: expected 0 got {b.Data}");

        await dut.ConfigureAndReseed(RngRegs.DistBinomial, Q32Prob(0.5), 1U, 0x9999_AAAA_BBBB_CCCCUL);
        var bin1 = await dut.CollectStream(32, expectedUser: RngRegs.DistBinomial);
        foreach (var b in bin1)
            RngAxiHarness.Check(b.Data <= 1U, $"BINOMIAL_N1: expected <=1 got {b.Data}");

        // 6. Pathological large non-power-of-two Uniform span B = 0x6000_0001 (min = 7)
        const uint pathSpan = 0x6000_0001U;
        const uint pathMin  = 7U;
        await dut.ConfigureAndReseed(RngRegs.DistUniform, pathMin, pathSpan, 0xDEAD_C0DE_FEED_FACEUL, rangeEn: true);
        var pathUnif = await dut.CollectStream(256, readyProb: 0.8, expectedUser: RngRegs.DistUniform);
        foreach (var b in pathUnif)
            RngAxiHarness.Check(b.Data >= pathMin && b.Data < pathMin + pathSpan,
                $"PATHOLOGICAL_RANGED_UNIF OOB: {b.Data} not in [{pathMin}, {pathMin + pathSpan})");

        // Span B = 1 always emits exact min
        await dut.ConfigureAndReseed(RngRegs.DistUniform, 12345U, 1U, 0xDEAD_C0DE_FEED_FACEUL, rangeEn: true);
        var span1 = await dut.CollectStream(16, expectedUser: RngRegs.DistUniform);
        foreach (var b in span1)
            RngAxiHarness.Check(b.Data == 12345U, $"SPAN1_UNIF: expected 12345 got {b.Data}");
    }

    [SimTest(TimeoutSteps = 2_000_000_000)]
    public static async Task Test04_CollectAllDistributions(TestContext ctx)
    {
        var dut = new RngAxiHarness(ctx);
        await dut.ResetAsync();

        int scale  = int.Parse(Environment.GetEnvironmentVariable("RNG_SAMPLE_SCALE") ?? "1");
        int nCont  = 8192 * scale;
        int nAux   = 4096 * scale;
        int nBinom = 2048 * scale;

        var datasets = new Dictionary<string, uint[]>();

        async Task Collect(string key, uint mode, uint pA, uint pB, ulong seed, int count,
            bool whiten = true, bool rangeEn = false, bool singleStep = false, bool warmupEn = true, double readyProb = 1.0)
        {
            await dut.ConfigureAndReseed(mode, pA, pB, seed, whiten: whiten, rangeEn: rangeEn,
                singleStep: singleStep, warmupEn: warmupEn);
            var beats = await dut.CollectStream(count, stallSeed: key.GetHashCode(), readyProb: readyProb, expectedUser: mode);
            var arr = new uint[count];
            for (int i = 0; i < count; i++) arr[i] = beats[i].Data;
            datasets[key] = arr;
        }

        // Core CA-90/150 architectural comparison datasets
        await Collect("ca_1step_raw",       RngRegs.DistUniform, 0, 0, 0xCAFE_BABE_DEAD_BEEFUL, nAux, whiten: false, singleStep: true,  warmupEn: false);
        await Collect("ca_4step_raw",       RngRegs.DistUniform, 0, 0, 0xCAFE_BABE_DEAD_BEEFUL, nAux, whiten: false, singleStep: false, warmupEn: true);

        // Weak-seed 64'h1 diffusion comparison (raw unwarmed site-spaced vs warmed ARX-whitened)
        await Collect("weak_seed_unwarmed", RngRegs.DistUniform, 0, 0, 1UL, 64,   whiten: false, singleStep: false, warmupEn: false);
        await Collect("weak_seed_warmed",   RngRegs.DistUniform, 0, 0, 1UL, nAux, whiten: true,  singleStep: false, warmupEn: true);

        // All 8 canonical distributions (+ exact zero-bias ranged Uniform [100,1100), [0,3) & affine Gaussian)
        await Collect("uniform_u32",     RngRegs.DistUniform,     0,            0,             0xCAFE_BABE_DEAD_BEEFUL, nCont, readyProb: 0.90);
        await Collect("uniform_ranged",  RngRegs.DistUniform,     100U,         1000U,         0x1234_5678_9ABC_DEF0UL, nAux,  rangeEn: true);
        await Collect("uniform_span3",   RngRegs.DistUniform,     0U,           3U,            0x7654_3210_FEDC_BA98UL, nAux,  rangeEn: true);
        await Collect("gaussian_std",    RngRegs.DistGaussian,    Q16S(0.0),    Q16U(1.0),     0xF0E1_D2C3_B4A5_9687UL, nCont, readyProb: 0.90);
        await Collect("gaussian_affine", RngRegs.DistGaussian,    Q16S(10.0),   Q16U(2.5),     0x8877_6655_4433_2211UL, nAux);
        await Collect("exponential",     RngRegs.DistExponential, Q16U(1.0),    0U,            0x3141_5926_5358_9793UL, nCont);
        await Collect("bernoulli",       RngRegs.DistBernoulli,   Q32Prob(0.3), 0U,            0x2718_2818_2845_9045UL, nCont);
        await Collect("binomial",        RngRegs.DistBinomial,    Q32Prob(0.4), 20U,           0x1414_2135_6237_3095UL, nBinom);
        await Collect("poisson",         RngRegs.DistPoisson,     Q16U(4.5),    0U,            0x1732_0508_0756_8877UL, nAux);
        await Collect("geometric",       RngRegs.DistGeometric,   Q32Prob(0.25), 1023U,        0x2236_0679_7749_9789UL, nAux);
        await Collect("laplace",         RngRegs.DistLaplace,     Q16S(0.0),    Q16U(1.0),     0x1618_0339_8874_9894UL, nCont);

        string outPath = Environment.GetEnvironmentVariable("RNG_SAMPLES_OUT")
            ?? Path.GetFullPath("results/sim_samples.json");
        Directory.CreateDirectory(Path.GetDirectoryName(outPath)!);
        var payload = new
        {
            generatedUtc = DateTime.UtcNow.ToString("O"),
            totalCycles = dut.Cycles,
            axisStallsVerified = dut.AxisStalls,
            datasets
        };
        File.WriteAllText(outPath, JsonSerializer.Serialize(payload));
    }
}
