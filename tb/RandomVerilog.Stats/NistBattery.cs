namespace RandomVerilog.Stats;

/// <summary>
/// Expanded NIST SP 800-22, Dieharder, and Time-Series Statistical Test Battery:
///   - NIST SP 800-22 Block Frequency (M=128)
///   - NIST SP 800-22 Longest Run of Ones in a Block (M=128)
///   - NIST SP 800-22 Cumulative Sums (Forward &amp; Backward)
///   - NIST SP 800-22 Approximate Entropy ApEn(m=2)
///   - 3D Serial Triplet Lattice Chi-Square (4x4x4 = 64 cubes, df=63)
///   - Marsaglia Birthday Spacings Test (m=512, n=2^24, lambda=2.0)
///   - Ljung-Box Portmanteau Q(20) White-Noise Test
/// </summary>
public sealed record NistBatteryResult(
    double MonobitP,
    double BlockFreqP,
    double RunsP,
    double LongestRunP,
    double CusumFwdP,
    double CusumBwdP,
    double ApEnP,
    double Serial2DP,
    double Serial3DP,
    double BirthdayP,
    double LjungBoxQ20,
    double LjungBoxP,
    bool AllPassed);

public static class NistBattery
{
    static byte[] ToBits(uint[] raw)
    {
        var bits = new byte[raw.Length * 32];
        int k = 0;
        for (int i = 0; i < raw.Length; i++)
        {
            uint v = raw[i];
            for (int b = 0; b < 32; b++)
                bits[k++] = (byte)((v >> b) & 1U);
        }
        return bits;
    }

    /// <summary>NIST SP 800-22 §2.2 Frequency Test within a Block (M=128).</summary>
    public static double BlockFrequencyP(byte[] bits, int M = 128)
    {
        int N = bits.Length / M;
        if (N < 10) return 1.0;
        double chi2 = 0.0;
        for (int i = 0; i < N; i++)
        {
            int ones = 0;
            int baseIdx = i * M;
            for (int j = 0; j < M; j++) ones += bits[baseIdx + j];
            double pi = (double)ones / M;
            double d = pi - 0.5;
            chi2 += 4.0 * M * d * d;
        }
        return StatMath.GammaQ(0.5 * N, 0.5 * chi2);
    }

    /// <summary>NIST SP 800-22 §2.4 Longest Run of Ones in a Block (M=128, K=5).</summary>
    public static double LongestRunOfOnesP(byte[] bits)
    {
        const int M = 128;
        int N = bits.Length / M;
        if (N < 16) return 1.0;
        // NIST SP 800-22 Table 2.4 for M=128: classes <=4, 5, 6, 7, 8, >=9
        double[] pi = [0.1174035788, 0.242955959, 0.249363483, 0.17517706, 0.102701071, 0.112398847];
        var v = new int[6];
        for (int blk = 0; blk < N; blk++)
        {
            int cur = 0, best = 0;
            int baseIdx = blk * M;
            for (int j = 0; j < M; j++)
            {
                if (bits[baseIdx + j] == 1) { cur++; if (cur > best) best = cur; }
                else cur = 0;
            }
            int cls = best <= 4 ? 0 : best >= 9 ? 5 : best - 4;
            v[cls]++;
        }
        double chi2 = 0.0;
        for (int i = 0; i < 6; i++)
        {
            double exp = N * pi[i];
            double d = v[i] - exp;
            chi2 += d * d / exp;
        }
        return StatMath.GammaQ(2.5, 0.5 * chi2); // K=5 => df/2 = 2.5
    }

    /// <summary>NIST SP 800-22 §2.13 Cumulative Sums (Forward / Backward).</summary>
    public static double CumulativeSumsP(byte[] bits, bool backward)
    {
        int n = bits.Length;
        int s = 0, z = 0;
        if (!backward)
        {
            for (int i = 0; i < n; i++)
            {
                s += bits[i] == 1 ? 1 : -1;
                if (Math.Abs(s) > z) z = Math.Abs(s);
            }
        }
        else
        {
            for (int i = n - 1; i >= 0; i--)
            {
                s += bits[i] == 1 ? 1 : -1;
                if (Math.Abs(s) > z) z = Math.Abs(s);
            }
        }
        if (z == 0) return 1.0;
        double sqrtN = Math.Sqrt(n);
        double sum1 = 0.0, sum2 = 0.0;
        int kStart1 = (int)Math.Floor((-n / (double)z + 1.0) / 4.0);
        int kEnd1   = (int)Math.Floor((n / (double)z - 1.0) / 4.0);
        for (int k = kStart1; k <= kEnd1; k++)
            sum1 += StatMath.NormalCdf((4 * k + 1) * z / sqrtN) - StatMath.NormalCdf((4 * k - 1) * z / sqrtN);

        int kStart2 = (int)Math.Floor((-n / (double)z - 3.0) / 4.0);
        int kEnd2   = (int)Math.Floor((n / (double)z - 1.0) / 4.0);
        for (int k = kStart2; k <= kEnd2; k++)
            sum2 += StatMath.NormalCdf((4 * k + 3) * z / sqrtN) - StatMath.NormalCdf((4 * k + 1) * z / sqrtN);

        return Math.Clamp(1.0 - sum1 + sum2, 0.0, 1.0);
    }

    /// <summary>NIST SP 800-22 §2.12 Approximate Entropy Test ApEn(m=2).</summary>
    public static double ApproximateEntropyP(byte[] bits, int m = 2)
    {
        int n = bits.Length;
        double Phi(int blockLen)
        {
            int mask = (1 << blockLen) - 1;
            var counts = new int[1 << blockLen];
            int cur = 0;
            for (int i = 0; i < blockLen - 1; i++) cur = (cur << 1) | bits[i];
            for (int i = 0; i < n; i++)
            {
                cur = ((cur << 1) | bits[(i + blockLen - 1) % n]) & mask;
                counts[cur]++;
            }
            double sum = 0.0;
            for (int i = 0; i < counts.Length; i++)
            {
                if (counts[i] > 0)
                {
                    double p = (double)counts[i] / n;
                    sum += p * Math.Log(p);
                }
            }
            return sum;
        }

        double apEn = Phi(m) - Phi(m + 1);
        double chi2 = 2.0 * n * (Math.Log(2.0) - apEn);
        return StatMath.GammaQ(Math.Pow(2, m - 1), 0.5 * Math.Max(0.0, chi2));
    }

    /// <summary>3D Serial Lattice Chi-Square on overlapping triplets (u_t, u_{t+1}, u_{t+2}) in 4x4x4 grid.</summary>
    public static (double Chi2, double P) Serial3D(uint[] raw)
    {
        var grid = new int[64];
        int m = raw.Length - 2;
        for (int i = 0; i < m; i++)
        {
            int a = (int)(raw[i] >> 30);
            int b = (int)(raw[i + 1] >> 30);
            int c = (int)(raw[i + 2] >> 30);
            grid[a * 16 + b * 4 + c]++;
        }
        double exp = m / 64.0;
        double chi2 = 0;
        for (int i = 0; i < 64; i++) { double d = grid[i] - exp; chi2 += d * d / exp; }
        return (chi2, StatMath.ChiSquarePValue(chi2, 63));
    }

    /// <summary>
    /// Marsaglia Birthday Spacings Test: m=512 birthdays in N_days=2^24 -> lambda = m^3/(4*N_days) = 2.0.
    /// Runs across non-overlapping blocks of 512 samples and applies Pearson Chi-Square vs Poisson(2.0).
    /// </summary>
    public static double BirthdaySpacingsP(uint[] raw)
    {
        const int m = 512;
        const double lambda = 2.0; // 512^3 / (4 * 2^24) = 2.0 exact
        int trials = raw.Length / m;
        if (trials < 8) return 1.0;

        var obsBins = new int[5]; // k = 0, 1, 2, 3, >=4
        var bdays = new uint[m];
        var spacings = new uint[m - 1];
        for (int t = 0; t < trials; t++)
        {
            for (int i = 0; i < m; i++) bdays[i] = raw[t * m + i] >> 8; // 24-bit birthday
            Array.Sort(bdays);
            for (int i = 0; i < m - 1; i++) spacings[i] = bdays[i + 1] - bdays[i];
            Array.Sort(spacings);
            int collisions = 0;
            for (int i = 1; i < m - 1; i++)
                if (spacings[i] == spacings[i - 1]) collisions++;
            obsBins[Math.Min(4, collisions)]++;
        }

        double[] probs =
        [
            StatMath.PoissonPmf(0, lambda),
            StatMath.PoissonPmf(1, lambda),
            StatMath.PoissonPmf(2, lambda),
            StatMath.PoissonPmf(3, lambda),
            1.0 - (StatMath.PoissonPmf(0, lambda) + StatMath.PoissonPmf(1, lambda) +
                   StatMath.PoissonPmf(2, lambda) + StatMath.PoissonPmf(3, lambda))
        ];
        double chi2 = 0.0;
        for (int i = 0; i < 5; i++)
        {
            double exp = trials * probs[i];
            double d = obsBins[i] - exp;
            chi2 += d * d / exp;
        }
        return StatMath.ChiSquarePValue(chi2, 4);
    }

    /// <summary>Ljung-Box Portmanteau Q(K) joint autocorrelation test for white noise.</summary>
    public static (double Q, double P) LjungBox(double[] x, int maxLag = 20)
    {
        var acf = StatEvaluator.ComputeAcf(x, maxLag);
        int n = x.Length;
        double sum = 0.0;
        for (int k = 1; k <= maxLag; k++)
            sum += (acf[k - 1] * acf[k - 1]) / (n - k);
        double q = n * (n + 2.0) * sum;
        return (q, StatMath.ChiSquarePValue(q, maxLag));
    }

    public static NistBatteryResult Run(uint[] raw, PrngCoreMetrics core)
    {
        var bits = ToBits(raw);
        var u = new double[raw.Length];
        for (int i = 0; i < raw.Length; i++) u[i] = raw[i] / 4294967296.0;

        double blkP = BlockFrequencyP(bits, 128);
        double lngP = LongestRunOfOnesP(bits);
        double cfP  = CumulativeSumsP(bits, backward: false);
        double cbP  = CumulativeSumsP(bits, backward: true);
        double apP  = ApproximateEntropyP(bits, m: 2);
        var (_, s3P) = Serial3D(raw);
        double bdP  = BirthdaySpacingsP(raw);
        var (lbQ, lbP) = LjungBox(u, 20);

        bool ok = core.MonobitP > 0.005 && blkP > 0.005 && core.RunsP > 0.005
               && lngP > 0.005 && cfP > 0.005 && cbP > 0.005 && apP > 0.005
               && core.Chi2_2D_P > 0.005 && s3P > 0.005 && bdP > 0.005 && lbP > 0.005;

        return new(core.MonobitP, blkP, core.RunsP, lngP, cfP, cbP, apP,
            core.Chi2_2D_P, s3P, bdP, lbQ, lbP, ok);
    }
}
