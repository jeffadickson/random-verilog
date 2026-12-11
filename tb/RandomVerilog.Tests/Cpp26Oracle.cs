using System.Runtime.InteropServices;

namespace RandomVerilog.Tests;

/// <summary>P/Invoke bridge to the compiled bit-true C++26 std::simd shared library.</summary>
public static class Cpp26Oracle
{
    const string LibName = "random_verilog_cpp26";
    static int resolverRegistered;

    public static void EnsureLoaded()
    {
        if (Interlocked.Exchange(ref resolverRegistered, 1) == 0)
        {
            string? customPath = Environment.GetEnvironmentVariable("RV_CPP26_DLL");
            if (!string.IsNullOrEmpty(customPath))
            {
                NativeLibrary.SetDllImportResolver(typeof(Cpp26Oracle).Assembly, (name, _, _) =>
                    name == LibName ? NativeLibrary.Load(customPath) : nint.Zero);
            }
        }
    }

    [DllImport(LibName, CallingConvention = CallingConvention.Cdecl)]
    public static extern uint rv_simd_u32_lanes();

    [DllImport(LibName, CallingConvention = CallingConvention.Cdecl)]
    public static extern uint rv_simd_u64_lanes();

    [DllImport(LibName, CallingConvention = CallingConvention.Cdecl)]
    static extern void rv_dist_generate(
        uint distMode, uint paramA, uint paramB,
        ulong seed, int whitenEn, int rangeEn, int singleStep, int warmupEn,
        [Out] uint[] outData, uint count);

    [DllImport(LibName, CallingConvention = CallingConvention.Cdecl)]
    static extern void rv_awgn_process(
        [In] uint[] inData, [Out] uint[] outData, uint count,
        ulong seedI, ulong seedQ,
        int noiseEn, int iqMode, int whitenEn, int warmupEn,
        int muQ16, uint sigmaQ16,
        out uint satCount);

    public static uint[] GenerateDist(uint distMode, uint paramA, uint paramB, ulong seed, int count,
        bool whiten = true, bool rangeEn = false, bool singleStep = false, bool warmupEn = true)
    {
        EnsureLoaded();
        var buf = new uint[count];
        rv_dist_generate(distMode, paramA, paramB, seed,
            whiten ? 1 : 0, rangeEn ? 1 : 0, singleStep ? 1 : 0, warmupEn ? 1 : 0,
            buf, (uint)count);
        return buf;
    }

    public static (uint[] Output, uint SatCount) ProcessAwgn(uint[] input, ulong seedI, ulong seedQ,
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
