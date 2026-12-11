using SharpTestBench;
using static SharpTestBench.Triggers;

namespace RandomVerilog.Tests;

public readonly struct W2 : IWidth { public static int Bits => 2; }
public readonly struct W3 : IWidth { public static int Bits => 3; }
public readonly struct W4 : IWidth { public static int Bits => 4; }

public static class RngRegs
{
    public const uint Ctrl        = 0x00;
    public const uint Status      = 0x04;
    public const uint DistMode    = 0x08;
    public const uint SeedLo      = 0x0C;
    public const uint SeedHi      = 0x10;
    public const uint ParamA      = 0x14;
    public const uint ParamB      = 0x18;
    public const uint FrameLen    = 0x1C;
    public const uint SampleData  = 0x20;
    public const uint RawCaLo     = 0x24;
    public const uint RawCaHi     = 0x28;
    public const uint SampleCount = 0x2C;

    public const uint CtrlEnable     = 1U << 0;
    public const uint CtrlWhiten     = 1U << 1;
    public const uint CtrlStreamEn   = 1U << 2;
    public const uint CtrlReseed     = 1U << 3;
    public const uint CtrlSoftReset  = 1U << 4;
    public const uint CtrlRangeEn    = 1U << 5;
    public const uint CtrlFrameEn    = 1U << 6;
    public const uint CtrlSingleStep = 1U << 7;
    public const uint CtrlWarmupEn   = 1U << 8;

    public const uint DistUniform     = 0;
    public const uint DistGaussian    = 1;
    public const uint DistExponential = 2;
    public const uint DistBernoulli   = 3;
    public const uint DistBinomial    = 4;
    public const uint DistPoisson     = 5;
    public const uint DistGeometric   = 6;
    public const uint DistLaplace     = 7;
    public const uint DistRayleigh    = 8;
    public const uint DistChiSq       = 9;
    public const uint DistGamma       = 10;
    public const uint DistCauchy      = 11;
    public const uint DistStudentT    = 12;
    public const uint DistPink        = 13;

    public const uint RespOkay   = 0;
    public const uint RespSlverr = 2;
}

public readonly record struct AxisBeat(uint Data, uint Keep, bool Last, uint User);

public sealed class RngAxiHarness
{
    readonly Signal<W1> aclk, aresetn;
    readonly Signal<W8> awaddr, araddr;
    readonly Signal<W1> awvalid, awready, wvalid, wready, bvalid, bready, arvalid, arready, rvalid, rready;
    readonly Signal<W32> wdata, rdata, tdata;
    readonly Signal<W4> wstrb, tkeep;
    readonly Signal<W2> bresp, rresp;
    readonly Signal<W1> tvalid, tready, tlast;
    readonly Signal<W4> tuser;

    readonly SignalReadBatch outBatch;
    readonly uint[] snap = new uint[13];

    public long Cycles { get; private set; }
    public long AxisStalls { get; private set; }

    public RngAxiHarness(TestContext ctx)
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

        tdata   = d.Child("m_axis_tdata").Signal<W32>();
        tkeep   = d.Child("m_axis_tkeep").Signal<W4>();
        tvalid  = d.Child("m_axis_tvalid").Signal<W1>();
        tready  = d.Child("m_axis_tready").Signal<W1>();
        tlast   = d.Child("m_axis_tlast").Signal<W1>();
        tuser   = d.Child("m_axis_tuser").Signal<W4>();

        outBatch = new SignalReadBatch(
            awready, wready, bvalid, bresp,
            arready, rvalid, rdata, rresp,
            tvalid, tdata, tkeep, tlast, tuser);
    }

    public static void Check(bool cond, string msg)
    {
        if (!cond) throw new Exception(msg);
    }

    void DriveIdle(bool resetN, bool axisReady = false)
    {
        aresetn.WriteBit(resetN);
        awvalid.WriteBit(false);
        awaddr.Write(new UInt<W8>(0));
        wvalid.WriteBit(false);
        wdata.Write(new UInt<W32>(0));
        wstrb.Write(new UInt<W4>(0));
        bready.WriteBit(false);
        arvalid.WriteBit(false);
        araddr.Write(new UInt<W8>(0));
        rready.WriteBit(false);
        tready.WriteBit(axisReady);
    }

    async Task SampleAndClockEdge()
    {
        await Timer(1);
        await ReadOnly();
        outBatch.Read(snap);
        await Timer(1);
        aclk.WriteBit(true);
        await Timer(1);
        await ReadOnly();
        await Timer(1);
        aclk.WriteBit(false);
        Cycles++;
    }

    bool AwReady => snap[0] != 0;
    bool WReady  => snap[1] != 0;
    bool BValid  => snap[2] != 0;
    uint BResp   => snap[3];
    bool ArReady => snap[4] != 0;
    bool RValid  => snap[5] != 0;
    uint RData   => snap[6];
    uint RResp   => snap[7];
    bool TValid  => snap[8] != 0;
    uint TData   => snap[9];
    uint TKeep   => snap[10];
    bool TLast   => snap[11] != 0;
    uint TUser   => snap[12];

    public async Task ResetAsync(int holdCycles = 3)
    {
        aclk.WriteBit(false);
        DriveIdle(resetN: false, axisReady: false);
        for (int i = 0; i < holdCycles; i++)
        {
            await SampleAndClockEdge();
            Check(!AwReady && !WReady && !ArReady, "RESET: AXI-Lite READY asserted during reset");
            Check(!BValid && !RValid && !TValid, "RESET: VALID asserted during reset");
        }
        DriveIdle(resetN: true, axisReady: false);
        await SampleAndClockEdge();
        Check(!BValid && !RValid && !TValid, "RESET: stale VALID immediately after reset");
    }

    public async Task<uint> AxiWrite(uint addr, uint data, uint strb = 0xF,
        int awDelay = 0, int wDelay = 0, int bReadyDelay = 0, bool axisReady = false)
    {
        bool awDone = false, wDone = false;
        uint? heldBResp = null;

        for (int cyc = 0; cyc < 64; cyc++)
        {
            bool driveAw = !awDone && cyc >= awDelay;
            bool driveW  = !wDone  && cyc >= wDelay;
            bool driveBr = cyc >= bReadyDelay;

            aresetn.WriteBit(true);
            awvalid.WriteBit(driveAw);
            awaddr.Write(new UInt<W8>(addr & 0xFF));
            wvalid.WriteBit(driveW);
            wdata.Write(new UInt<W32>(data));
            wstrb.Write(new UInt<W4>(strb & 0xF));
            bready.WriteBit(driveBr);
            arvalid.WriteBit(false);
            rready.WriteBit(false);
            tready.WriteBit(axisReady);

            await SampleAndClockEdge();

            if (heldBResp is uint prevResp)
                Check(BValid && BResp == prevResp, "AXIL_B_STABILITY: BVALID/BRESP changed while !BREADY");

            if (driveAw && AwReady) awDone = true;
            if (driveW && WReady)   wDone  = true;

            if (BValid && driveBr)
            {
                Check(awDone && wDone, "AXIL_ORDER: BVALID before AW & W accepted");
                DriveIdle(resetN: true, axisReady: axisReady);
                return BResp;
            }
            heldBResp = (BValid && !driveBr) ? BResp : null;
        }
        throw new Exception($"AXIL_WRITE_TIMEOUT addr=0x{addr:X2}");
    }

    public async Task<(uint Data, uint Resp)> AxiRead(uint addr, int rReadyDelay = 0, bool axisReady = false)
    {
        bool arDone = false;
        (uint Data, uint Resp)? heldR = null;

        for (int cyc = 0; cyc < 64; cyc++)
        {
            bool driveAr = !arDone && cyc == 0;
            bool driveRr = cyc >= rReadyDelay;

            aresetn.WriteBit(true);
            awvalid.WriteBit(false);
            wvalid.WriteBit(false);
            bready.WriteBit(false);
            arvalid.WriteBit(driveAr);
            araddr.Write(new UInt<W8>(addr & 0xFF));
            rready.WriteBit(driveRr);
            tready.WriteBit(axisReady);

            await SampleAndClockEdge();

            if (heldR is (uint prevData, uint prevResp))
                Check(RValid && RData == prevData && RResp == prevResp,
                    "AXIL_R_STABILITY: RVALID/RDATA/RRESP changed while !RREADY");

            if (driveAr && ArReady) arDone = true;

            if (RValid && driveRr)
            {
                Check(arDone, "AXIL_ORDER: RVALID before AR accepted");
                DriveIdle(resetN: true, axisReady: axisReady);
                return (RData, RResp);
            }
            heldR = (RValid && !driveRr) ? (RData, RResp) : null;
        }
        throw new Exception($"AXIL_READ_TIMEOUT addr=0x{addr:X2}");
    }

    public async Task StepIdle(int cycles = 1, bool axisReady = false)
    {
        DriveIdle(resetN: true, axisReady: axisReady);
        for (int i = 0; i < cycles; i++)
            await SampleAndClockEdge();
    }

    public async Task<AxisBeat[]> CollectStream(int count, int stallSeed = 0, double readyProb = 1.0, uint? expectedUser = null)
    {
        var result = new AxisBeat[count];
        int got = 0;
        uint lcg = (uint)(stallSeed * 747796405 + 2891336453);
        AxisBeat? held = null;
        int idleWatchdog = 0;

        DriveIdle(resetN: true, axisReady: false);

        while (got < count)
        {
            lcg = unchecked(lcg * 1664525U + 1013904223U);
            bool readyNow = readyProb >= 1.0 || ((lcg / 4294967296.0) < readyProb);
            tready.WriteBit(readyNow);

            await SampleAndClockEdge();

            if (held is AxisBeat prev)
            {
                Check(TValid, "AXIS_STABILITY: TVALID dropped while !TREADY");
                Check(TData == prev.Data && TKeep == prev.Keep && TLast == prev.Last && TUser == prev.User,
                    $"AXIS_STABILITY: payload changed under stall prev={prev} cur=({TData:X8},{TKeep:X},{TLast},{TUser})");
            }

            if (TValid)
            {
                Check(TKeep == 0xF, $"AXIS_TKEEP: expected 0xF got 0x{TKeep:X}");
                var beat = new AxisBeat(TData, TKeep, TLast, TUser);
                if (readyNow)
                {
                    if (expectedUser is uint expU)
                        Check(beat.User == expU, $"AXIS_TUSER: expected {expU} got {beat.User}");
                    result[got++] = beat;
                    held = null;
                    idleWatchdog = 0;
                }
                else
                {
                    held = beat;
                    AxisStalls++;
                }
            }
            else
            {
                held = null;
                idleWatchdog++;
                Check(idleWatchdog < 2048, $"AXIS_TIMEOUT: no TVALID for 2048 cycles (got {got}/{count})");
            }
        }
        tready.WriteBit(false);
        return result;
    }

    public async Task ConfigureAndReseed(uint distMode, uint paramA, uint paramB,
        ulong seed, bool whiten = true, bool streamEn = true, bool rangeEn = false,
        bool frameEn = false, uint frameLen = 256, bool singleStep = false, bool warmupEn = true)
    {
        // 1. Disable & drain any in-flight AXI-Stream beat cleanly
        Check(await AxiWrite(RngRegs.Ctrl, RngRegs.CtrlWhiten | RngRegs.CtrlStreamEn | RngRegs.CtrlWarmupEn, axisReady: true) == RngRegs.RespOkay, "CFG disable");
        await StepIdle(2, axisReady: true);

        // 2. Write seed & parameters
        Check(await AxiWrite(RngRegs.SeedLo, (uint)(seed & 0xFFFF_FFFFUL), axisReady: true) == RngRegs.RespOkay, "CFG seed_lo");
        Check(await AxiWrite(RngRegs.SeedHi, (uint)(seed >> 32), axisReady: true) == RngRegs.RespOkay, "CFG seed_hi");
        Check(await AxiWrite(RngRegs.DistMode, distMode, axisReady: true) == RngRegs.RespOkay, "CFG dist_mode");
        Check(await AxiWrite(RngRegs.ParamA, paramA, axisReady: true) == RngRegs.RespOkay, "CFG param_a");
        Check(await AxiWrite(RngRegs.ParamB, paramB, axisReady: true) == RngRegs.RespOkay, "CFG param_b");
        Check(await AxiWrite(RngRegs.FrameLen, frameLen, axisReady: true) == RngRegs.RespOkay, "CFG frame_len");

        uint baseCtrl = (whiten ? RngRegs.CtrlWhiten : 0U)
                      | (streamEn ? RngRegs.CtrlStreamEn : 0U)
                      | (rangeEn ? RngRegs.CtrlRangeEn : 0U)
                      | (frameEn ? RngRegs.CtrlFrameEn : 0U)
                      | (singleStep ? RngRegs.CtrlSingleStep : 0U)
                      | (warmupEn ? RngRegs.CtrlWarmupEn : 0U);

        // 3. Pulse RESEED + SOFT_RESET while disabled so seed loads cleanly before first draw
        Check(await AxiWrite(RngRegs.Ctrl, baseCtrl | RngRegs.CtrlReseed | RngRegs.CtrlSoftReset, axisReady: true) == RngRegs.RespOkay, "CFG reseed");
        await StepIdle(warmupEn ? 22 : 2, axisReady: true);

        // 4. Enable generator
        Check(await AxiWrite(RngRegs.Ctrl, baseCtrl | RngRegs.CtrlEnable, axisReady: false) == RngRegs.RespOkay, "CFG enable");
    }
}
