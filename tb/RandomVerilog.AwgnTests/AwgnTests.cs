using System.Runtime.InteropServices;
using System.Text.Json;
using SharpTestBench;
using static SharpTestBench.Triggers;

public readonly struct W2 : IWidth { public static int Bits => 2; }
public readonly struct W4 : IWidth { public static int Bits => 4; }

static class AwgnRegs
{
    public const uint Ctrl      = 0x00;
    public const uint Status    = 0x04;
    public const uint SeedILo   = 0x08;
    public const uint SeedIHi   = 0x0C;
    public const uint SeedQLo   = 0x10;
    public const uint SeedQHi   = 0x14;
    public const uint MuQ16     = 0x18;
    public const uint SigmaQ16  = 0x1C;
    public const uint BeatCount = 0x20;
    public const uint SatCount  = 0x24;

    public const uint CtrlNoiseEn  = 1U << 0;
    public const uint CtrlIqMode   = 1U << 1;
    public const uint CtrlWhiten   = 1U << 2;
    public const uint CtrlReseed   = 1U << 3;
    public const uint CtrlSoftRst  = 1U << 4;
    public const uint CtrlWarmupEn = 1U << 5;
}

static class Cpp26AwgnOracle
{
    const string LibName = "random_verilog_cpp26";
    static int init;

    public static void EnsureLoaded()
    {
        if (Interlocked.Exchange(ref init, 1) == 0 &&
            Environment.GetEnvironmentVariable("RV_CPP26_DLL") is string p && !string.IsNullOrEmpty(p))
        {
            NativeLibrary.SetDllImportResolver(typeof(Cpp26AwgnOracle).Assembly, (name, _, _) =>
                name == LibName ? NativeLibrary.Load(p) : nint.Zero);
        }
    }

    [DllImport(LibName, CallingConvention = CallingConvention.Cdecl)]
    static extern void rv_awgn_process(
        [In] uint[] inData, [Out] uint[] outData, uint count,
        ulong seedI, ulong seedQ,
        int noiseEn, int iqMode, int whitenEn, int warmupEn,
        int muQ16, uint sigmaQ16, out uint satCount);

    public static (uint[] Output, uint SatCount) Process(uint[] input, ulong seedI, ulong seedQ,
        bool noiseEn, bool iqMode, bool whitenEn, bool warmupEn, int muQ16, uint sigmaQ16)
    {
        EnsureLoaded();
        var buf = new uint[input.Length];
        rv_awgn_process(input, buf, (uint)input.Length, seedI, seedQ,
            noiseEn ? 1 : 0, iqMode ? 1 : 0, whitenEn ? 1 : 0, warmupEn ? 1 : 0,
            muQ16, sigmaQ16, out uint sat);
        return (buf, sat);
    }
}

sealed class AwgnHarness
{
    readonly Signal<W1> aclk, aresetn;
    readonly Signal<W8> awaddr, araddr;
    readonly Signal<W1> awvalid, awready, wvalid, wready, bvalid, bready, arvalid, arready, rvalid, rready;
    readonly Signal<W32> wdata, rdata, sTdata, mTdata;
    readonly Signal<W4> wstrb, sTkeep, mTkeep, sTuser, mTuser;
    readonly Signal<W2> bresp, rresp;
    readonly Signal<W1> sTvalid, sTready, sTlast, mTvalid, mTready, mTlast;

    readonly SignalReadBatch batch;
    readonly uint[] snap = new uint[14];

    public long Cycles { get; private set; }
    public long Stalls { get; private set; }

    public AwgnHarness(TestContext ctx)
    {
        var d = ctx.Dut;
        aclk    = d.Child("aclk").Signal<W1>();
        aresetn = d.Child("aresetn").Signal<W1>();
        awaddr  = d.Child("s_axil_awaddr").Signal<W8>();
        awvalid = d.Child("s_axil_awvalid").Signal<W1>();
        awready = d.Child("s_axil_awready").Signal<W1>();
        wdata   = d.Child("s_axil_wdata").Signal<W32>();
        wstrb   = d.Child("s_axil_wstrb").Signal<W4>();
        wvalid  = d.Child("s_axil_wvalid").Signal<W1>();
        wready  = d.Child("s_axil_wready").Signal<W1>();
        bresp   = d.Child("s_axil_bresp").Signal<W2>();
        bvalid  = d.Child("s_axil_bvalid").Signal<W1>();
        bready  = d.Child("s_axil_bready").Signal<W1>();
        araddr  = d.Child("s_axil_araddr").Signal<W8>();
        arvalid = d.Child("s_axil_arvalid").Signal<W1>();
        arready = d.Child("s_axil_arready").Signal<W1>();
        rdata   = d.Child("s_axil_rdata").Signal<W32>();
        rresp   = d.Child("s_axil_rresp").Signal<W2>();
        rvalid  = d.Child("s_axil_rvalid").Signal<W1>();
        rready  = d.Child("s_axil_rready").Signal<W1>();

        sTdata  = d.Child("s_axis_tdata").Signal<W32>();
        sTkeep  = d.Child("s_axis_tkeep").Signal<W4>();
        sTvalid = d.Child("s_axis_tvalid").Signal<W1>();
        sTready = d.Child("s_axis_tready").Signal<W1>();
        sTlast  = d.Child("s_axis_tlast").Signal<W1>();
        sTuser  = d.Child("s_axis_tuser").Signal<W4>();

        mTdata  = d.Child("m_axis_tdata").Signal<W32>();
        mTkeep  = d.Child("m_axis_tkeep").Signal<W4>();
        mTvalid = d.Child("m_axis_tvalid").Signal<W1>();
        mTready = d.Child("m_axis_tready").Signal<W1>();
        mTlast  = d.Child("m_axis_tlast").Signal<W1>();
        mTuser  = d.Child("m_axis_tuser").Signal<W4>();

        batch = new SignalReadBatch(
            awready, wready, bvalid, bresp, arready, rvalid, rdata, rresp,
            sTready, mTvalid, mTdata, mTkeep, mTlast, mTuser);
    }

    public static void Check(bool cond, string msg) { if (!cond) throw new Exception(msg); }

    bool AwReady => snap[0] != 0; bool WReady => snap[1] != 0; bool BValid => snap[2] != 0; uint BResp => snap[3];
    bool ArReady => snap[4] != 0; bool RValid => snap[5] != 0; uint RData => snap[6]; uint RResp => snap[7];
    bool STReady => snap[8] != 0; bool MTValid => snap[9] != 0; uint MTData => snap[10]; uint MTKeep => snap[11];
    bool MTLast  => snap[12] != 0; uint MTUser => snap[13];

    void DriveIdle(bool rstN, bool mReady = false)
    {
        aresetn.WriteBit(rstN);
        awvalid.WriteBit(false); awaddr.Write(new UInt<W8>(0));
        wvalid.WriteBit(false);  wdata.Write(new UInt<W32>(0)); wstrb.Write(new UInt<W4>(0));
        bready.WriteBit(false);  arvalid.WriteBit(false); araddr.Write(new UInt<W8>(0)); rready.WriteBit(false);
        sTvalid.WriteBit(false); sTdata.Write(new UInt<W32>(0)); sTkeep.Write(new UInt<W4>(0xF));
        sTlast.WriteBit(false);  sTuser.Write(new UInt<W4>(0));  mTready.WriteBit(mReady);
    }

    async Task Tick()
    {
        await Timer(1); await ReadOnly(); batch.Read(snap);
        await Timer(1); aclk.WriteBit(true);
        await Timer(1); await ReadOnly();
        await Timer(1); aclk.WriteBit(false);
        Cycles++;
    }

    public async Task ResetAsync()
    {
        aclk.WriteBit(false);
        DriveIdle(false);
        for (int i = 0; i < 3; i++) await Tick();
        DriveIdle(true);
        await Tick();
    }

    public async Task<uint> AxiWrite(uint addr, uint data, uint strb = 0xF)
    {
        bool aw = false, w = false;
        for (int c = 0; c < 32; c++)
        {
            DriveIdle(true);
            awvalid.WriteBit(!aw); awaddr.Write(new UInt<W8>(addr));
            wvalid.WriteBit(!w);   wdata.Write(new UInt<W32>(data)); wstrb.Write(new UInt<W4>(strb));
            bready.WriteBit(true);
            await Tick();
            if (!aw && AwReady) aw = true;
            if (!w && WReady)   w = true;
            if (BValid) { DriveIdle(true); return BResp; }
        }
        throw new Exception($"AWGN_AXIL_W_TIMEOUT 0x{addr:X2}");
    }

    public async Task<(uint Data, uint Resp)> AxiRead(uint addr)
    {
        bool ar = false;
        for (int c = 0; c < 32; c++)
        {
            DriveIdle(true);
            arvalid.WriteBit(!ar); araddr.Write(new UInt<W8>(addr));
            rready.WriteBit(true);
            await Tick();
            if (!ar && ArReady) ar = true;
            if (RValid) { DriveIdle(true); return (RData, RResp); }
        }
        throw new Exception($"AWGN_AXIL_R_TIMEOUT 0x{addr:X2}");
    }

    public async Task Idle(int n) { DriveIdle(true); for (int i = 0; i < n; i++) await Tick(); }

    public async Task Configure(ulong seedI, ulong seedQ, bool noiseEn, bool iqMode,
        int muQ16, uint sigmaQ16, bool whitenEn = true, bool warmupEn = true)
    {
        Check(await AxiWrite(AwgnRegs.SeedILo, (uint)seedI) == 0, "seed_i_lo");
        Check(await AxiWrite(AwgnRegs.SeedIHi, (uint)(seedI >> 32)) == 0, "seed_i_hi");
        Check(await AxiWrite(AwgnRegs.SeedQLo, (uint)seedQ) == 0, "seed_q_lo");
        Check(await AxiWrite(AwgnRegs.SeedQHi, (uint)(seedQ >> 32)) == 0, "seed_q_hi");
        Check(await AxiWrite(AwgnRegs.MuQ16, unchecked((uint)muQ16)) == 0, "mu");
        Check(await AxiWrite(AwgnRegs.SigmaQ16, sigmaQ16) == 0, "sigma");
        uint ctrl = (noiseEn ? AwgnRegs.CtrlNoiseEn : 0U)
                  | (iqMode ? AwgnRegs.CtrlIqMode : 0U)
                  | (whitenEn ? AwgnRegs.CtrlWhiten : 0U)
                  | (warmupEn ? AwgnRegs.CtrlWarmupEn : 0U);
        Check(await AxiWrite(AwgnRegs.Ctrl, ctrl | AwgnRegs.CtrlReseed | AwgnRegs.CtrlSoftRst) == 0, "reseed");
        await Idle(warmupEn ? 22 : 2);
    }

    public async Task<uint[]> StreamProcess(uint[] inputs, double readyProb = 1.0, int stallSeed = 1)
    {
        int n = inputs.Length;
        var outputs = new uint[n];
        int tx = 0, rx = 0;
        uint lcg = (uint)(stallSeed * 747796405 + 1);
        (uint Data, uint Keep, bool Last, uint User)? held = null;
        int watchdog = 0;

        DriveIdle(true);
        while (rx < n)
        {
            lcg = unchecked(lcg * 1664525U + 1013904223U);
            bool mReady = readyProb >= 1.0 || ((lcg / 4294967296.0) < readyProb);
            bool offer  = tx < n;
            uint keepIn = (uint)(0xF);
            bool lastIn = offer && ((tx + 1) % 64 == 0 || tx == n - 1);
            uint userIn = (uint)(tx & 0xF);

            sTvalid.WriteBit(offer);
            if (offer)
            {
                sTdata.Write(new UInt<W32>(inputs[tx]));
                sTkeep.Write(new UInt<W4>(keepIn));
                sTlast.WriteBit(lastIn);
                sTuser.Write(new UInt<W4>(userIn));
            }
            mTready.WriteBit(mReady);

            await Tick();

            if (held is var (pD, pK, pL, pU))
                Check(MTValid && MTData == pD && MTKeep == pK && MTLast == pL && MTUser == pU,
                    "AWGN_AXIS_STABILITY: output changed while !m_axis_tready");

            if (offer && STReady) { tx++; watchdog = 0; }
            if (MTValid)
            {
                if (mReady)
                {
                    bool expLast = ((rx + 1) % 64 == 0) || (rx == n - 1);
                    Check(MTKeep == 0xF && MTLast == expLast && MTUser == (uint)(rx & 0xF),
                        $"AWGN_SIDEBAND_MISMATCH rx={rx}");
                    outputs[rx++] = MTData;
                    held = null;
                    watchdog = 0;
                }
                else
                {
                    held = (MTData, MTKeep, MTLast, MTUser);
                    Stalls++;
                }
            }
            else
            {
                held = null;
                watchdog++;
                Check(watchdog < 2048, $"AWGN_TIMEOUT rx={rx}/{n}");
            }
        }
        DriveIdle(true);
        return outputs;
    }
}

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
        Cpp26AwgnOracle.EnsureLoaded();
        return Regression.Initialize(typeof(Entry).Assembly);
    }

    static uint Q16U(double v) => (uint)Math.Round(v * 65536.0);
    static uint PackIQ(short i, short q) => ((uint)(ushort)i << 16) | (ushort)q;

    [SimTest(TimeoutSteps = 80_000_000)]
    public static async Task Test01_AwgnCsrBypassAndWarmup(TestContext ctx)
    {
        var dut = new AwgnHarness(ctx);
        await dut.ResetAsync();

        var (st, resp) = await dut.AxiRead(AwgnRegs.Status);
        AwgnHarness.Check(resp == 0 && (st >> 16) == 0x0200U, $"Expected VERSION 0x0200 got 0x{st >> 16:X4}");
        AwgnHarness.Check(((st >> 1) & 3U) == 3U, "Both CA_I and CA_Q must be non-zero");
        var (badD, badR) = await dut.AxiRead(0x30);
        AwgnHarness.Check(badR == 2U && badD == 0U, "Out-of-range read must return SLVERR");

        // Bit-exact bypass mode (NOISE_EN = 0) with 50% backpressure
        await dut.Configure(0x1111UL, 0x2222UL, noiseEn: false, iqMode: false, muQ16: 0, sigmaQ16: Q16U(5.0));
        var inp = Enumerable.Range(0, 128).Select(i => unchecked((uint)(i * 0x01010101))).ToArray();
        var outp = await dut.StreamProcess(inp, readyProb: 0.55, stallSeed: 42);
        for (int i = 0; i < inp.Length; i++)
            AwgnHarness.Check(outp[i] == inp[i], $"BYPASS_MISMATCH idx={i}");
    }

    [SimTest(TimeoutSteps = 500_000_000)]
    public static async Task Test02_AwgnRealAndIq16QamBitExactCpp26(TestContext ctx)
    {
        var dut = new AwgnHarness(ctx);
        await dut.ResetAsync();

        const ulong seedI = 0xCAFE_BABE_DEAD_BEEFUL;
        const ulong seedQ = 0x9E37_79B9_7F4A_7C15UL;

        // 1. Real S16.16 Sine Wave (Amp = 4.0 -> P_sig = 8.0) at Target SNR = 10 dB => sigma = sqrt(8.0 / 10) = 0.894427
        int nReal = 4096;
        double amp = 4.0;
        double sigmaReal = Math.Sqrt((amp * amp / 2.0) / Math.Pow(10.0, 10.0 / 10.0));
        uint sigmaRealQ16 = Q16U(sigmaReal);
        var realClean = new uint[nReal];
        for (int k = 0; k < nReal; k++)
        {
            double s = amp * Math.Sin(2.0 * Math.PI * k / 64.0);
            realClean[k] = unchecked((uint)(int)Math.Round(s * 65536.0));
        }

        await dut.Configure(seedI, seedQ, noiseEn: true, iqMode: false, muQ16: 0, sigmaQ16: sigmaRealQ16);
        var realNoisyRtl = await dut.StreamProcess(realClean, readyProb: 0.85, stallSeed: 11);
        var (realNoisyCpp, realSatCpp) = Cpp26AwgnOracle.Process(realClean, seedI, seedQ, true, false, true, true, 0, sigmaRealQ16);
        var (realSatRtl, _) = await dut.AxiRead(AwgnRegs.SatCount);
        AwgnHarness.Check(realSatRtl == realSatCpp, $"REAL_SAT_MISMATCH rtl={realSatRtl} cpp26={realSatCpp}");
        for (int k = 0; k < nReal; k++)
            AwgnHarness.Check(realNoisyRtl[k] == realNoisyCpp[k],
                $"REAL_AWGN_CPP26_MISMATCH k={k}: rtl=0x{realNoisyRtl[k]:X8} cpp26=0x{realNoisyCpp[k]:X8}");

        // 2. Complex 16-QAM I/Q Constellation ({-3,-1,+1,+3} * 4000 -> E_s = 10 * 4000^2 = 1.6e8)
        //    Target Complex SNR = 15 dB => N0 = E_s / 10^(1.5), sigma_I = sigma_Q = sqrt(N0 / 2) = 1590.54 LSBs
        int nIq = 4096;
        short[] levels = [-12000, -4000, 4000, 12000];
        double es = 10.0 * 4000.0 * 4000.0;
        double sigmaIq = Math.Sqrt((es / Math.Pow(10.0, 15.0 / 10.0)) / 2.0);
        uint sigmaIqQ16 = Q16U(sigmaIq);
        var iqClean = new uint[nIq];
        uint symRng = 0x12345678U;
        for (int k = 0; k < nIq; k++)
        {
            symRng = unchecked(symRng * 1664525U + 1013904223U);
            short ci = levels[(symRng >> 28) & 3U];
            short cq = levels[(symRng >> 26) & 3U];
            iqClean[k] = PackIQ(ci, cq);
        }

        await dut.Configure(seedI, seedQ, noiseEn: true, iqMode: true, muQ16: 0, sigmaQ16: sigmaIqQ16);
        var iqNoisyRtl = await dut.StreamProcess(iqClean, readyProb: 0.85, stallSeed: 29);
        var (iqNoisyCpp, iqSatCpp) = Cpp26AwgnOracle.Process(iqClean, seedI, seedQ, true, true, true, true, 0, sigmaIqQ16);
        var (iqSatRtl, _) = await dut.AxiRead(AwgnRegs.SatCount);
        AwgnHarness.Check(iqSatRtl == iqSatCpp, $"IQ_SAT_MISMATCH rtl={iqSatRtl} cpp26={iqSatCpp}");
        for (int k = 0; k < nIq; k++)
            AwgnHarness.Check(iqNoisyRtl[k] == iqNoisyCpp[k],
                $"IQ_AWGN_CPP26_MISMATCH k={k}: rtl=0x{iqNoisyRtl[k]:X8} cpp26=0x{iqNoisyCpp[k]:X8}");

        // 3. Extreme saturation verification in I/Q mode
        var satIn = Enumerable.Repeat(PackIQ(32000, -32000), 64).ToArray();
        await dut.Configure(seedI, seedQ, noiseEn: true, iqMode: true, muQ16: 0, sigmaQ16: Q16U(5000.0));
        var satRtl = await dut.StreamProcess(satIn, readyProb: 1.0);
        var (satCpp, satCntCpp) = Cpp26AwgnOracle.Process(satIn, seedI, seedQ, true, true, true, true, 0, Q16U(5000.0));
        var (satCntRtl, _) = await dut.AxiRead(AwgnRegs.SatCount);
        AwgnHarness.Check(satCntRtl == satCntCpp && satCntRtl > 0, $"IQ_EXTREME_SAT rtl={satCntRtl} cpp26={satCntCpp}");
        for (int k = 0; k < satIn.Length; k++)
            AwgnHarness.Check(satRtl[k] == satCpp[k], $"IQ_EXTREME_SAT_MISMATCH k={k}");

        string outPath = Environment.GetEnvironmentVariable("AWGN_SAMPLES_OUT")
            ?? Path.GetFullPath("build/awgn_samples.json");
        Directory.CreateDirectory(Path.GetDirectoryName(outPath)!);
        File.WriteAllText(outPath, JsonSerializer.Serialize(new
        {
            cycles = dut.Cycles,
            stalls = dut.Stalls,
            targetRealSnrDb = 10.0,
            sigmaReal,
            realClean,
            realNoisy = realNoisyRtl,
            targetIqSnrDb = 15.0,
            sigmaIq,
            iqClean,
            iqNoisy = iqNoisyRtl
        }));
    }
}
