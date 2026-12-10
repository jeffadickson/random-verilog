namespace RandomVerilog.Tests;

/// <summary>
/// Independent C# golden reference model for the 64-bit maximal-length
/// Rule 90 / Rule 150 Linear Hybrid Cellular Automaton (LHCA) + ARX whitener.
/// </summary>
public sealed class Ca90150Reference
{
    public const ulong DefaultRuleMask = 0x4797_B2C9_5720_7246UL;
    public const ulong DefaultSeed = 0xCAFE_BABE_DEAD_BEEFUL;

    readonly ulong ruleMask;
    readonly int leapSteps;
    public ulong State { get; private set; }

    public Ca90150Reference(ulong seed = DefaultSeed, ulong ruleMask = DefaultRuleMask, int leapSteps = 4)
    {
        this.ruleMask = ruleMask;
        this.leapSteps = leapSteps;
        State = seed == 0 ? DefaultSeed : seed;
    }

    public void Reseed(ulong seed) => State = seed == 0 ? DefaultSeed : seed;

    public ulong StepOnce(ulong s) => (s << 1) ^ (s >> 1) ^ (s & ruleMask);

    public ulong Step(bool singleStep)
    {
        int steps = singleStep ? 1 : leapSteps;
        ulong s = State;
        for (int i = 0; i < steps; i++)
            s = StepOnce(s);
        State = s;
        return s;
    }

    public static uint SiteSpacedEven(ulong s)
    {
        uint outVal = 0;
        for (int i = 0; i < 32; i++)
            outVal |= (uint)(((s >> (2 * i)) & 1UL) << i);
        return outVal;
    }

    public static uint SiteSpacedOdd(ulong s)
    {
        uint outVal = 0;
        for (int i = 0; i < 32; i++)
            outVal |= (uint)(((s >> (2 * i + 1)) & 1UL) << i);
        return outVal;
    }

    static uint Rotr32(uint v, int r)
    {
        r &= 31;
        return r == 0 ? v : (v >> r) | (v << (32 - r));
    }

    public static uint Whiten(ulong s)
    {
        uint e = SiteSpacedEven(s);
        uint o = SiteSpacedOdd(s);
        int rot1 = (int)(((o >> 27) ^ (o & 31U)) & 31U);
        int rot2 = (int)(((e >> 27) ^ (e & 31U)) & 31U);
        uint a = unchecked(Rotr32(e, rot1) + o);
        return Rotr32(a ^ (a >> 16), rot2);
    }

    public uint CurrentOutput(bool whiten, bool singleStep)
    {
        if (whiten) return Whiten(State);
        return singleStep ? (uint)(State & 0xFFFF_FFFFUL) : SiteSpacedEven(State);
    }
}
