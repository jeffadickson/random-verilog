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
        Cpp26Oracle.EnsureLoaded();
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

        var (status, rStatus) = await dut.AxiRead(RngRegs.Status);
        RngAxiHarness.Check(rStatus == RngRegs.RespOkay, "STATUS read response");
        RngAxiHarness.Check((status >> 16) == 0x0200U, $"Expected VERSION 0x0200 got 0x{status >> 16:X4}");
        RngAxiHarness.Check(((status >> 3) & 1U) == 1U, "CA_NONZERO must be 1 after reset");
        RngAxiHarness.Check(((status >> 2) & 1U) == 0U, "ZERO_SEED_CLAMPED must be 0 after reset");
        RngAxiHarness.Check(((status >> 8) & 1U) == 0U, "WARMUP_BUSY must be 0 after reset");

        var (caLo, _) = await dut.AxiRead(RngRegs.RawCaLo);
        var (caHi, _) = await dut.AxiRead(RngRegs.RawCaHi);
        ulong initState = ((ulong)caHi << 32) | caLo;
        RngAxiHarness.Check(initState == Ca90150Reference.DefaultSeed, $"Reset CA state mismatch: 0x{initState:X16}");

        // AW-before-W, W-before-AW, BREADY/RREADY stalls, WSTRB, SLVERR
        RngAxiHarness.Check(await dut.AxiWrite(RngRegs.ParamA, 0x11223344U, strb: 0xF, awDelay: 0, wDelay: 3, bReadyDelay: 6) == RngRegs.RespOkay, "AW-first write");
        var (pa1, r1) = await dut.AxiRead(RngRegs.ParamA, rReadyDelay: 4);
        RngAxiHarness.Check(r1 == RngRegs.RespOkay && pa1 == 0x11223344U, $"AW-first readback mismatch: 0x{pa1:X8}");

        RngAxiHarness.Check(await dut.AxiWrite(RngRegs.ParamA, 0xAABBCCDDU, strb: 0xF, awDelay: 3, wDelay: 0, bReadyDelay: 6) == RngRegs.RespOkay, "W-first write");
        var (pa2, r2) = await dut.AxiRead(RngRegs.ParamA, rReadyDelay: 3);
        RngAxiHarness.Check(r2 == RngRegs.RespOkay && pa2 == 0xAABBCCDDU, $"W-first readback mismatch: 0x{pa2:X8}");

        RngAxiHarness.Check(await dut.AxiWrite(RngRegs.ParamA, 0x00550077U, strb: 0b0101) == RngRegs.RespOkay, "WSTRB 0101");
        var (pa3, _) = await dut.AxiRead(RngRegs.ParamA);
        RngAxiHarness.Check(pa3 == 0xAA55CC77U, $"WSTRB mismatch: expected 0xAA55CC77 got 0x{pa3:X8}");

        foreach (uint badAddr in new uint[] { 0x01, 0x02, 0x03, 0x05, 0x30, 0x40, 0xFC })
        {
            var bw = await dut.AxiWrite(badAddr, 0xDEADBEEFU);
            RngAxiHarness.Check(bw == RngRegs.RespSlverr, $"Write to 0x{badAddr:X2} must return SLVERR");
            var (rd, br) = await dut.AxiRead(badAddr, rReadyDelay: 2);
            RngAxiHarness.Check(br == RngRegs.RespSlverr && rd == 0U, $"Read from 0x{badAddr:X2} must return SLVERR/0");
        }

        // Zero-seed clamping
        await dut.AxiWrite(RngRegs.SeedLo, 0U);
        await dut.AxiWrite(RngRegs.SeedHi, 0U);
        await dut.AxiWrite(RngRegs.Ctrl, RngRegs.CtrlReseed | RngRegs.CtrlWhiten | RngRegs.CtrlStreamEn);
        await dut.StepIdle(2);
        var (stZero, _) = await dut.AxiRead(RngRegs.Status);
        RngAxiHarness.Check(((stZero >> 2) & 1U) == 1U && ((stZero >> 3) & 1U) == 1U, "ZERO_SEED_CLAMPED & CA_NONZERO");

        const ulong customSeed = 0x0123_4567_89AB_CDEFUL;
        await dut.AxiWrite(RngRegs.SeedLo, (uint)(customSeed & 0xFFFF_FFFFUL));
        await dut.AxiWrite(RngRegs.SeedHi, (uint)(customSeed >> 32));
        await dut.AxiWrite(RngRegs.Ctrl, RngRegs.CtrlReseed | RngRegs.CtrlWhiten | RngRegs.CtrlStreamEn);
        await dut.StepIdle(2);
        var (stOk, _) = await dut.AxiRead(RngRegs.Status);
        RngAxiHarness.Check(((stOk >> 2) & 1U) == 0U, "ZERO_SEED_CLAMPED must clear");
    }

    [SimTest(TimeoutSteps = 80_000_000)]
    public static async Task Test02_Ca90150BitExactAndBackpressureInvariance(TestContext ctx)
    {
        var dut = new RngAxiHarness(ctx);
        await dut.ResetAsync();

        const ulong seed = 0x1357_9BDF_2468_ACE0UL;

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
            var cppGold = Cpp26Oracle.GenerateDist(RngRegs.DistUniform, 0, 0, seed, 256, whiten, false, singleStep, false);
            for (int i = 0; i < beats.Length; i++)
                RngAxiHarness.Check(beats[i].Data == cppGold[i],
                    $"CA_CPP26_MISMATCH ({name}) beat={i}: rtl=0x{beats[i].Data:X8} cpp26=0x{cppGold[i]:X8}");
        }

        // Backpressure invariance
        await dut.ConfigureAndReseed(RngRegs.DistGaussian, Q16S(0.0), Q16U(1.0), seed, warmupEn: true);
        var gaussNoStall = await dut.CollectStream(256, stallSeed: 1, readyProb: 1.0, expectedUser: RngRegs.DistGaussian);
        await dut.ConfigureAndReseed(RngRegs.DistGaussian, Q16S(0.0), Q16U(1.0), seed, warmupEn: true);
        var gaussStalled = await dut.CollectStream(256, stallSeed: 99, readyProb: 0.45, expectedUser: RngRegs.DistGaussian);
        for (int i = 0; i < 256; i++)
            RngAxiHarness.Check(gaussNoStall[i].Data == gaussStalled[i].Data, $"BACKPRESSURE_INVARIANCE beat={i}");

        // TLAST framing
        await dut.ConfigureAndReseed(RngRegs.DistExponential, Q16U(1.0), 0, seed, frameEn: true, frameLen: 17, warmupEn: true);
        var framed = await dut.CollectStream(85, stallSeed: 123, readyProb: 0.70, expectedUser: RngRegs.DistExponential);
        for (int i = 0; i < 85; i++)
            RngAxiHarness.Check(framed[i].Last == (((i + 1) % 17) == 0), $"TLAST_CADENCE beat={i}");

        // Direct AXI4-Lite polling mode
        await dut.ConfigureAndReseed(RngRegs.DistUniform, 0, 0, seed, whiten: true, streamEn: false, warmupEn: false);
        await dut.StepIdle(2);
        var pollCpp = Cpp26Oracle.GenerateDist(RngRegs.DistUniform, 0, 0, seed, 32, true, false, false, false);
        for (int i = 0; i < 32; i++)
        {
            var (sample, resp) = await dut.AxiRead(RngRegs.SampleData);
            RngAxiHarness.Check(resp == RngRegs.RespOkay && sample == pollCpp[i], $"AXIL_POLL_MISMATCH idx={i}");
            await dut.StepIdle(1);
        }
    }

    [SimTest(TimeoutSteps = 80_000_000)]
    public static async Task Test03_AdversarialEdgeCasesAndWeakSeedWarmup(TestContext ctx)
    {
        var dut = new RngAxiHarness(ctx);
        await dut.ResetAsync();

        // Weak seed 64'h1 warmup check (STATUS[8] == WARMUP_BUSY in v2.0)
        await dut.AxiWrite(RngRegs.SeedLo, 1U);
        await dut.AxiWrite(RngRegs.SeedHi, 0U);
        await dut.AxiWrite(RngRegs.Ctrl, RngRegs.CtrlReseed | RngRegs.CtrlWhiten | RngRegs.CtrlStreamEn | RngRegs.CtrlWarmupEn);
        await dut.StepIdle(1);
        var (stWarming, _) = await dut.AxiRead(RngRegs.Status);
        RngAxiHarness.Check(((stWarming >> 8) & 1U) == 1U, "WARMUP_BUSY must assert after reseed with WARMUP_EN=1");
        await dut.StepIdle(20);
        var (stDone, _) = await dut.AxiRead(RngRegs.Status);
        RngAxiHarness.Check(((stDone >> 8) & 1U) == 0U, "WARMUP_BUSY must clear after warmup");
        var (hiAfter, _) = await dut.AxiRead(RngRegs.RawCaHi);
        RngAxiHarness.Check(hiAfter != 0U, "Upper 32 bits must be saturated after 72-step warmup");

        // Zero-sigma Gaussian, saturation, zero-lambda Poisson, p=0 Bernoulli, n=1 Binomial, pathological Uniform span
        uint negMu = Q16S(-42.5);
        await dut.ConfigureAndReseed(RngRegs.DistGaussian, negMu, 0U, 0xAAAA_BBBB_CCCC_DDDDUL);
        foreach (var b in await dut.CollectStream(16, expectedUser: RngRegs.DistGaussian))
            RngAxiHarness.Check(b.Data == negMu, "ZERO_SIGMA_GAUSS");

        await dut.ConfigureAndReseed(RngRegs.DistGaussian, Q16S(30000.0), Q16U(20000.0), 0x1111_2222_3333_4444UL);
        var satG = await dut.CollectStream(64, expectedUser: RngRegs.DistGaussian);
        var satCpp = Cpp26Oracle.GenerateDist(RngRegs.DistGaussian, Q16S(30000.0), Q16U(20000.0), 0x1111_2222_3333_4444UL, 64);
        for (int i = 0; i < 64; i++)
            RngAxiHarness.Check(satG[i].Data == satCpp[i], $"SAT_GAUSS_CPP26 beat={i}");

        await dut.ConfigureAndReseed(RngRegs.DistPoisson, 0U, 0U, 0x5555_6666_7777_8888UL);
        foreach (var b in await dut.CollectStream(16, expectedUser: RngRegs.DistPoisson))
            RngAxiHarness.Check(b.Data == 0U, "ZERO_LAMBDA_POISSON");

        const uint pathSpan = 0x6000_0001U;
        const uint pathMin  = 7U;
        await dut.ConfigureAndReseed(RngRegs.DistUniform, pathMin, pathSpan, 0xDEAD_C0DE_FEED_FACEUL, rangeEn: true);
        var pathUnif = await dut.CollectStream(128, readyProb: 0.8, expectedUser: RngRegs.DistUniform);
        var pathCpp  = Cpp26Oracle.GenerateDist(RngRegs.DistUniform, pathMin, pathSpan, 0xDEAD_C0DE_FEED_FACEUL, 128, rangeEn: true);
        for (int i = 0; i < 128; i++)
            RngAxiHarness.Check(pathUnif[i].Data == pathCpp[i] && pathUnif[i].Data >= pathMin && pathUnif[i].Data < pathMin + pathSpan,
                $"PATHOLOGICAL_UNIF_CPP26 beat={i}");
    }

    [SimTest(TimeoutSteps = 2_000_000_000)]
    public static async Task Test04_CollectAndVerifyAll14DistributionsAgainstCpp26Simd(TestContext ctx)
    {
        var dut = new RngAxiHarness(ctx);
        await dut.ResetAsync();

        int scale  = int.Parse(Environment.GetEnvironmentVariable("RNG_SAMPLE_SCALE") ?? "1");
        int nCont  = 4096 * scale;
        int nAux   = 2048 * scale;
        int nMulti = 1024 * scale;

        var datasets = new Dictionary<string, uint[]>();
        long totalCpp26Verified = 0;

        async Task CollectAndVerify(string key, uint mode, uint pA, uint pB, ulong seed, int count,
            bool whiten = true, bool rangeEn = false, bool singleStep = false, bool warmupEn = true, double readyProb = 1.0)
        {
            await dut.ConfigureAndReseed(mode, pA, pB, seed, whiten: whiten, rangeEn: rangeEn,
                singleStep: singleStep, warmupEn: warmupEn);
            var beats = await dut.CollectStream(count, stallSeed: key.GetHashCode(), readyProb: readyProb, expectedUser: mode);
            var cppGold = Cpp26Oracle.GenerateDist(mode, pA, pB, seed, count, whiten, rangeEn, singleStep, warmupEn);

            var arr = new uint[count];
            for (int i = 0; i < count; i++)
            {
                if (beats[i].Data != cppGold[i])
                    throw new Exception($"BIT_TRUE_CPP26_MISMATCH dataset={key} mode={mode} idx={i}: rtl=0x{beats[i].Data:X8} cpp26=0x{cppGold[i]:X8}");
                arr[i] = beats[i].Data;
            }
            totalCpp26Verified += count;
            datasets[key] = arr;
        }

        // Core CA-90/150 modes + weak seed 64'h1
        await CollectAndVerify("ca_1step_raw",       RngRegs.DistUniform, 0, 0, 0xCAFE_BABE_DEAD_BEEFUL, nAux, whiten: false, singleStep: true,  warmupEn: false);
        await CollectAndVerify("ca_4step_raw",       RngRegs.DistUniform, 0, 0, 0xCAFE_BABE_DEAD_BEEFUL, nAux, whiten: false, singleStep: false, warmupEn: true);
        await CollectAndVerify("weak_seed_unwarmed", RngRegs.DistUniform, 0, 0, 1UL, 64,   whiten: false, singleStep: false, warmupEn: false);
        await CollectAndVerify("weak_seed_warmed",   RngRegs.DistUniform, 0, 0, 1UL, nAux, whiten: true,  singleStep: false, warmupEn: true);

        // Original 8 canonical distributions (+ ranged Uniform & affine Gaussian)
        await CollectAndVerify("uniform_u32",     RngRegs.DistUniform,     0,            0,             0xCAFE_BABE_DEAD_BEEFUL, nCont, readyProb: 0.90);
        await CollectAndVerify("uniform_ranged",  RngRegs.DistUniform,     100U,         1000U,         0x1234_5678_9ABC_DEF0UL, nAux,  rangeEn: true);
        await CollectAndVerify("uniform_span3",   RngRegs.DistUniform,     0U,           3U,            0x7654_3210_FEDC_BA98UL, nAux,  rangeEn: true);
        await CollectAndVerify("gaussian_std",    RngRegs.DistGaussian,    Q16S(0.0),    Q16U(1.0),     0xF0E1_D2C3_B4A5_9687UL, nCont, readyProb: 0.90);
        await CollectAndVerify("gaussian_affine", RngRegs.DistGaussian,    Q16S(10.0),   Q16U(2.5),     0x8877_6655_4433_2211UL, nAux);
        await CollectAndVerify("exponential",     RngRegs.DistExponential, Q16U(1.0),    0U,            0x3141_5926_5358_9793UL, nCont);
        await CollectAndVerify("bernoulli",       RngRegs.DistBernoulli,   Q32Prob(0.3), 0U,            0x2718_2818_2845_9045UL, nCont);
        await CollectAndVerify("binomial",        RngRegs.DistBinomial,    Q32Prob(0.4), 20U,           0x1414_2135_6237_3095UL, nMulti);
        await CollectAndVerify("poisson",         RngRegs.DistPoisson,     Q16U(4.5),    0U,            0x1732_0508_0756_8877UL, nAux);
        await CollectAndVerify("geometric",       RngRegs.DistGeometric,   Q32Prob(0.25), 1023U,        0x2236_0679_7749_9789UL, nAux);
        await CollectAndVerify("laplace",         RngRegs.DistLaplace,     Q16S(0.0),    Q16U(1.0),     0x1618_0339_8874_9894UL, nCont);

        // 6 NEW Extended Distributions — ALL verified 100% bit-exact against C++26 std::simd!
        await CollectAndVerify("rayleigh",        RngRegs.DistRayleigh,    Q16U(1.5),    0U,            0x517C_C1B7_2722_0A95UL, nCont);
        await CollectAndVerify("chisq",           RngRegs.DistChiSq,       6U,           0U,            0x9E37_79B9_7F4A_7C15UL, nMulti);
        await CollectAndVerify("gamma",           RngRegs.DistGamma,       4U,           Q16U(1.5),     0xBF58_476D_1CE4_E5B9UL, nMulti);
        await CollectAndVerify("cauchy",          RngRegs.DistCauchy,      Q16S(0.0),    Q16U(1.0),     0x94D0_49BB_1331_11EBUL, nCont);
        await CollectAndVerify("student_t",       RngRegs.DistStudentT,    5U,           0U,            0x6A09_E667_F3BC_C908UL, nMulti);
        await CollectAndVerify("pink_noise",      RngRegs.DistPink,        Q16U(1.0),    Q16S(0.0),     0xBB67_AE85_84CA_A73BUL, nCont);

        string outPath = Environment.GetEnvironmentVariable("RNG_SAMPLES_OUT")
            ?? Path.GetFullPath("build/sim_samples.json");
        Directory.CreateDirectory(Path.GetDirectoryName(outPath)!);
        var payload = new
        {
            generatedUtc = DateTime.UtcNow.ToString("O"),
            totalCycles = dut.Cycles,
            axisStallsVerified = dut.AxisStalls,
            cpp26SimdU32Lanes = Cpp26Oracle.rv_simd_u32_lanes(),
            cpp26SimdU64Lanes = Cpp26Oracle.rv_simd_u64_lanes(),
            cpp26BitExactSamplesVerified = totalCpp26Verified,
            datasets
        };
        File.WriteAllText(outPath, JsonSerializer.Serialize(payload));
    }
}
