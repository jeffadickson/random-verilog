namespace RandomVerilog.Stats;

public sealed record MomentSummary(
    int Count, double Mean, double ExpectedMean,
    double StdDev, double ExpectedStdDev,
    double Skewness, double ExpectedSkewness,
    double ExcessKurtosis, double ExpectedExcessKurtosis,
    double Min, double Max);

public sealed record ContinuousMetrics(
    string Name,
    MomentSummary Moments,
    double KsStat, double KsPValue,
    double Chi2Stat, int Chi2Df, double Chi2PValue,
    double? AndersonDarlingStat, double? AndersonDarlingPValue,
    double? JarqueBeraStat, double? JarqueBeraPValue,
    double[] AcfLags,
    bool Passed,
    Dictionary<string, double> Extra);

public sealed record DiscreteMetrics(
    string Name,
    MomentSummary Moments,
    double Chi2Stat, int Chi2Df, double Chi2PValue,
    double TotalVariationDist,
    double KlDivergence,
    int[] SupportKeys,
    double[] EmpiricalPmf,
    double[] TheoreticalPmf,
    bool Passed);

public sealed record PrngCoreMetrics(
    string Name,
    int Count,
    double Mean, double StdDev,
    double Chi2_1D, double Chi2_1D_P,
    double Chi2_2D, double Chi2_2D_P,
    double KsStat, double KsP,
    double MonobitZ, double MonobitP,
    double RunsP,
    double ByteEntropyBits,
    double Lag1Acf, double MaxAcf32,
    double MonteCarloPi, double PiError,
    double[] BitOneFractions,
    double[] AcfLags,
    bool Passed);

public static class StatEvaluator
{
    public static MomentSummary ComputeMoments(double[] x, double expMean, double expStd, double expSkew, double expEkurt)
    {
        int n = x.Length;
        double mean = 0, min = double.PositiveInfinity, max = double.NegativeInfinity;
        for (int i = 0; i < n; i++)
        {
            double v = x[i];
            mean += v;
            if (v < min) min = v;
            if (v > max) max = v;
        }
        mean /= n;
        double m2 = 0, m3 = 0, m4 = 0;
        for (int i = 0; i < n; i++)
        {
            double d = x[i] - mean;
            double d2 = d * d;
            m2 += d2;
            m3 += d2 * d;
            m4 += d2 * d2;
        }
        double var = m2 / (n - 1);
        double std = Math.Sqrt(var);
        double skew = (m3 / n) / Math.Pow(m2 / n, 1.5);
        double ekurt = (m4 / n) / Math.Pow(m2 / n, 2.0) - 3.0;
        return new(n, mean, expMean, std, expStd, skew, expSkew, ekurt, expEkurt, min, max);
    }

    public static double[] ComputeAcf(double[] x, int maxLag = 32)
    {
        int n = x.Length;
        double mean = x.Average();
        double den = 0;
        for (int i = 0; i < n; i++) { double d = x[i] - mean; den += d * d; }
        var acf = new double[maxLag];
        if (den <= 0) return acf;
        for (int lag = 1; lag <= maxLag; lag++)
        {
            double num = 0;
            for (int i = 0; i < n - lag; i++)
                num += (x[i] - mean) * (x[i + lag] - mean);
            acf[lag - 1] = num / den;
        }
        return acf;
    }

    public static (double D, double P) KolmogorovSmirnov(double[] x, Func<double, double> cdf)
    {
        var sorted = (double[])x.Clone();
        Array.Sort(sorted);
        int n = sorted.Length;
        double d = 0;
        for (int i = 0; i < n; i++)
        {
            double f = Math.Clamp(cdf(sorted[i]), 0.0, 1.0);
            double d1 = Math.Abs((i + 1.0) / n - f);
            double d2 = Math.Abs(f - (double)i / n);
            if (d1 > d) d = d1;
            if (d2 > d) d = d2;
        }
        return (d, StatMath.KsPValue(d, n));
    }

    public static (double Chi2, int Df, double P) EqualProbChiSquare(double[] x, Func<double, double> cdf, int bins = 40)
    {
        var counts = new int[bins];
        int n = x.Length;
        for (int i = 0; i < n; i++)
        {
            double u = Math.Clamp(cdf(x[i]), 0.0, 1.0 - 1e-12);
            int b = Math.Min(bins - 1, (int)(u * bins));
            counts[b]++;
        }
        double exp = (double)n / bins;
        double chi2 = 0;
        for (int b = 0; b < bins; b++)
        {
            double diff = counts[b] - exp;
            chi2 += diff * diff / exp;
        }
        int df = bins - 1;
        return (chi2, df, StatMath.ChiSquarePValue(chi2, df));
    }

    /// <summary>
    /// Standard Anderson-Darling normality test (Case 3: standardized with sample mean/std,
    /// matching D'Agostino &amp; Stephens Table 4.9, R nortest::ad.test, and scipy.stats.anderson).
    /// Parameter accuracy against known (mu, sigma) is independently verified by KS &amp; Chi-Square.
    /// </summary>
    public static (double A2, double P) AndersonDarlingNormal(double[] x)
    {
        var sorted = (double[])x.Clone();
        Array.Sort(sorted);
        int n = sorted.Length;
        double mean = sorted.Average();
        double varSum = 0;
        for (int i = 0; i < n; i++) { double d = sorted[i] - mean; varSum += d * d; }
        double sd = Math.Sqrt(varSum / (n - 1));
        double s = 0;
        for (int i = 0; i < n; i++)
        {
            double f1 = Math.Clamp(StatMath.NormalCdf(sorted[i], mean, sd), 1e-15, 1.0 - 1e-15);
            double f2 = Math.Clamp(StatMath.NormalCdf(sorted[n - 1 - i], mean, sd), 1e-15, 1.0 - 1e-15);
            s += (2 * (i + 1) - 1) * (Math.Log(f1) + Math.Log(1.0 - f2));
        }
        double a2 = -n - s / n;
        return (a2, StatMath.AndersonDarlingNormalPValue(a2, n));
    }

    /// <summary>Compute Welch-averaged PSD (dB) and spectral flatness for white-noise evaluation.</summary>
    public static (double[] Freqs, double[] PsdDb, double Flatness, double PeakToMeanDb) WelchPsd(double[] x, int fftLen = 256)
    {
        int half = fftLen / 2;
        var psd = new double[half + 1];
        int step = fftLen / 2;
        int segments = 0;
        double mean = x.Average();
        // Hann window
        var win = new double[fftLen];
        double winPow = 0;
        for (int i = 0; i < fftLen; i++)
        {
            win[i] = 0.5 * (1.0 - Math.Cos(2.0 * Math.PI * i / (fftLen - 1)));
            winPow += win[i] * win[i];
        }

        for (int start = 0; start + fftLen <= x.Length; start += step)
        {
            for (int k = 0; k <= half; k++)
            {
                double re = 0, im = 0;
                double w = -2.0 * Math.PI * k / fftLen;
                for (int n = 0; n < fftLen; n++)
                {
                    double v = (x[start + n] - mean) * win[n];
                    double ang = w * n;
                    re += v * Math.Cos(ang);
                    im += v * Math.Sin(ang);
                }
                double p = (re * re + im * im) / winPow;
                if (k > 0 && k < half) p *= 2.0;
                psd[k] += p;
            }
            segments++;
        }

        var freqs = new double[half + 1];
        var psdDb = new double[half + 1];
        double logSum = 0, linSum = 0, maxP = 0;
        int flatBins = 0;
        for (int k = 0; k <= half; k++)
        {
            psd[k] /= Math.Max(1, segments);
            freqs[k] = (double)k / fftLen;
            psdDb[k] = 10.0 * Math.Log10(Math.Max(psd[k], 1e-12));
            if (k >= 1 && k < half) // exclude DC & Nyquist edge effects
            {
                logSum += Math.Log(Math.Max(psd[k], 1e-12));
                linSum += psd[k];
                if (psd[k] > maxP) maxP = psd[k];
                flatBins++;
            }
        }
        double meanP = linSum / flatBins;
        double flatness = Math.Exp(logSum / flatBins) / meanP;
        double peakToMeanDb = 10.0 * Math.Log10(maxP / meanP);
        return (freqs, psdDb, flatness, peakToMeanDb);
    }

    public static PrngCoreMetrics EvaluatePrngCore(string name, uint[] raw)
    {
        int n = raw.Length;
        var u = new double[n];
        for (int i = 0; i < n; i++) u[i] = raw[i] / 4294967296.0;

        var mom = ComputeMoments(u, 0.5, 1.0 / Math.Sqrt(12.0), 0.0, -1.2);
        var (ksD, ksP) = KolmogorovSmirnov(u, v => Math.Clamp(v, 0.0, 1.0));
        var (chi1, _, chi1P) = EqualProbChiSquare(u, v => Math.Clamp(v, 0.0, 1.0), bins: 64);

        // 8x8 2D serial test (lag-1 pairs)
        var grid = new int[64];
        for (int i = 0; i < n - 1; i++)
            grid[Math.Min(7, (int)(u[i] * 8)) * 8 + Math.Min(7, (int)(u[i + 1] * 8))]++;
        double exp2d = (n - 1) / 64.0;
        double chi2d = 0;
        for (int i = 0; i < 64; i++) { double d = grid[i] - exp2d; chi2d += d * d / exp2d; }
        double chi2dP = StatMath.ChiSquarePValue(chi2d, 63);

        // NIST SP 800-22 Monobit Frequency & Runs Test + per-bit balance + byte entropy
        long totalBits = (long)n * 32;
        long totalOnes = 0;
        long runs = 1;
        int prevBit = (int)(raw[0] & 1U);
        var bitOnes = new int[32];
        var byteHist = new int[256];

        for (int i = 0; i < n; i++)
        {
            uint v = raw[i];
            byteHist[v & 0xFF]++;
            byteHist[(v >> 8) & 0xFF]++;
            byteHist[(v >> 16) & 0xFF]++;
            byteHist[(v >> 24) & 0xFF]++;

            for (int b = 0; b < 32; b++)
            {
                int bit = (int)((v >> b) & 1U);
                totalOnes += bit;
                bitOnes[b] += bit;
                if (!(i == 0 && b == 0) && bit != prevBit) runs++;
                prevBit = bit;
            }
        }
        double sObs = Math.Abs(2.0 * totalOnes - totalBits) / Math.Sqrt(totalBits);
        double monoP = StatMath.Erfc(sObs / Math.Sqrt(2.0));

        double piFrac = (double)totalOnes / totalBits;
        double runsP = Math.Abs(piFrac - 0.5) >= 2.0 / Math.Sqrt(totalBits)
            ? 0.0
            : StatMath.Erfc(Math.Abs(runs - 2.0 * totalBits * piFrac * (1.0 - piFrac))
                / (2.0 * Math.Sqrt(2.0 * totalBits) * piFrac * (1.0 - piFrac)));

        double byteTotal = n * 4.0;
        double entropy = 0;
        for (int b = 0; b < 256; b++)
        {
            if (byteHist[b] > 0)
            {
                double p = byteHist[b] / byteTotal;
                entropy -= p * Math.Log2(p);
            }
        }

        var bitFracs = new double[32];
        for (int b = 0; b < 32; b++) bitFracs[b] = (double)bitOnes[b] / n;

        var acf = ComputeAcf(u, 32);
        double maxAcf = acf.Max(Math.Abs);

        // Monte Carlo Pi estimate from non-overlapping pairs
        int pairs = n / 2;
        int inside = 0;
        for (int i = 0; i < pairs; i++)
        {
            double x = u[2 * i], y = u[2 * i + 1];
            if (x * x + y * y <= 1.0) inside++;
        }
        double mcPi = 4.0 * inside / pairs;
        double piErr = Math.Abs(mcPi - Math.PI);

        bool passed = ksP > 0.005 && chi1P > 0.005 && chi2dP > 0.005
                   && monoP > 0.005 && runsP > 0.005 && entropy > 7.98
                   && Math.Abs(acf[0]) < 3.0 / Math.Sqrt(n);

        return new(name, n, mom.Mean, mom.StdDev, chi1, chi1P, chi2d, chi2dP,
            ksD, ksP, sObs, monoP, runsP, entropy, acf[0], maxAcf, mcPi, piErr,
            bitFracs, acf, passed);
    }

    public static ContinuousMetrics EvaluateGaussian(string name, uint[] rawQ16, double mu, double sigma)
    {
        var x = new double[rawQ16.Length];
        for (int i = 0; i < rawQ16.Length; i++) x[i] = unchecked((int)rawQ16[i]) / 65536.0;

        var mom = ComputeMoments(x, mu, sigma, 0.0, 0.0);
        var (ksD, ksP) = KolmogorovSmirnov(x, v => StatMath.NormalCdf(v, mu, sigma));
        var (chi2, df, chi2P) = EqualProbChiSquare(x, v => StatMath.NormalCdf(v, mu, sigma), 40);
        var (a2, adP) = AndersonDarlingNormal(x);
        double jb = (x.Length / 6.0) * (mom.Skewness * mom.Skewness + 0.25 * mom.ExcessKurtosis * mom.ExcessKurtosis);
        double jbP = Math.Exp(-0.5 * jb);
        var acf = ComputeAcf(x, 32);
        var (lbQ, lbP) = NistBattery.LjungBox(x, 20);
        var (_, _, flatness, peakDb) = WelchPsd(x, 256);

        // Empirical sigma band coverages
        double c1 = x.Count(v => Math.Abs(v - mu) <= 1.0 * sigma) / (double)x.Length;
        double c2 = x.Count(v => Math.Abs(v - mu) <= 2.0 * sigma) / (double)x.Length;
        double c3 = x.Count(v => Math.Abs(v - mu) <= 3.0 * sigma) / (double)x.Length;

        var extra = new Dictionary<string, double>
        {
            ["psd_flatness"] = flatness,
            ["psd_peak_to_mean_db"] = peakDb,
            ["within_1sigma"] = c1,
            ["within_2sigma"] = c2,
            ["within_3sigma"] = c3,
            ["lag1_acf"] = acf[0],
            ["ljung_box_q20"] = lbQ,
            ["ljung_box_p"] = lbP
        };

        bool passed = ksP > 0.005 && chi2P > 0.005 && adP > 0.005 && jbP > 0.005 && lbP > 0.005 && flatness > 0.90;
        return new(name, mom, ksD, ksP, chi2, df, chi2P, a2, adP, jb, jbP, acf, passed, extra);
    }

    public static ContinuousMetrics EvaluateExponential(string name, uint[] rawQ16, double meanScale)
    {
        var x = new double[rawQ16.Length];
        for (int i = 0; i < rawQ16.Length; i++) x[i] = rawQ16[i] / 65536.0;

        double lambda = 1.0 / meanScale;
        var mom = ComputeMoments(x, meanScale, meanScale, 2.0, 6.0);
        var (ksD, ksP) = KolmogorovSmirnov(x, v => v <= 0 ? 0.0 : 1.0 - Math.Exp(-lambda * v));
        var (chi2, df, chi2P) = EqualProbChiSquare(x, v => v <= 0 ? 0.0 : 1.0 - Math.Exp(-lambda * v), 40);
        var acf = ComputeAcf(x, 32);

        bool passed = ksP > 0.005 && chi2P > 0.005 && Math.Abs(mom.Mean - meanScale) < 4.0 * meanScale / Math.Sqrt(x.Length);
        return new(name, mom, ksD, ksP, chi2, df, chi2P, null, null, null, null, acf, passed,
            new() { ["lag1_acf"] = acf[0] });
    }

    public static ContinuousMetrics EvaluateLaplace(string name, uint[] rawQ16, double mu, double b)
    {
        var x = new double[rawQ16.Length];
        for (int i = 0; i < rawQ16.Length; i++) x[i] = unchecked((int)rawQ16[i]) / 65536.0;

        double expStd = Math.Sqrt(2.0) * b;
        var mom = ComputeMoments(x, mu, expStd, 0.0, 3.0);
        var (ksD, ksP) = KolmogorovSmirnov(x, v => StatMath.LaplaceCdf(v, mu, b));
        var (chi2, df, chi2P) = EqualProbChiSquare(x, v => StatMath.LaplaceCdf(v, mu, b), 40);
        var acf = ComputeAcf(x, 32);

        bool passed = ksP > 0.005 && chi2P > 0.005;
        return new(name, mom, ksD, ksP, chi2, df, chi2P, null, null, null, null, acf, passed,
            new() { ["lag1_acf"] = acf[0] });
    }

    public static ContinuousMetrics EvaluateUniformRanged(string name, uint[] raw, uint minVal, uint span)
    {
        var x = new double[raw.Length];
        for (int i = 0; i < raw.Length; i++) x[i] = raw[i];
        bool inRange = raw.All(v => v >= minVal && v < minVal + span);
        double expMean = minVal + (span - 1.0) / 2.0;
        double expStd = Math.Sqrt((span * (double)span - 1.0) / 12.0);
        var mom = ComputeMoments(x, expMean, expStd, 0.0, -1.2);
        var (ksD, ksP) = KolmogorovSmirnov(x, v => Math.Clamp((v - minVal + 0.5) / span, 0.0, 1.0));
        var (chi2, df, chi2P) = EqualProbChiSquare(x, v => Math.Clamp((v - minVal) / span, 0.0, 1.0 - 1e-12), 40);
        var acf = ComputeAcf(x, 32);

        bool passed = inRange && ksP > 0.005 && chi2P > 0.005;
        return new(name, mom, ksD, ksP, chi2, df, chi2P, null, null, null, null, acf, passed,
            new() { ["all_in_range"] = inRange ? 1.0 : 0.0 });
    }

    public static DiscreteMetrics EvaluateDiscrete(
        string name, uint[] raw, Func<int, double> pmf, int maxDisplayK,
        double expMean, double expStd, double expSkew, double expEkurt)
    {
        int n = raw.Length;
        var x = new double[n];
        var counts = new Dictionary<int, int>();
        for (int i = 0; i < n; i++)
        {
            int k = (int)raw[i];
            x[i] = k;
            counts[k] = counts.GetValueOrDefault(k) + 1;
        }
        var mom = ComputeMoments(x, expMean, expStd, expSkew, expEkurt);

        // Build support for display & TVD/KL
        int maxKey = Math.Max(maxDisplayK, counts.Keys.Max());
        var keys = Enumerable.Range(0, maxDisplayK + 1).ToArray();
        var empPmf = new double[keys.Length];
        var theoPmf = new double[keys.Length];
        for (int i = 0; i < keys.Length; i++)
        {
            empPmf[i] = counts.GetValueOrDefault(keys[i]) / (double)n;
            theoPmf[i] = pmf(keys[i]);
        }

        // Total Variation Distance & KL Divergence over full observed+theoretical support
        double tvd = 0, kl = 0;
        for (int k = 0; k <= maxKey + 10; k++)
        {
            double pk = counts.GetValueOrDefault(k) / (double)n;
            double qk = pmf(k);
            tvd += 0.5 * Math.Abs(pk - qk);
            if (pk > 0 && qk > 1e-15) kl += pk * Math.Log(pk / qk);
        }

        // Pearson Chi-Square with automatic tail pooling so every expected cell >= 5
        var pooledObs = new List<double>();
        var pooledExp = new List<double>();
        double accObs = 0, accExp = 0;
        double tailProb = 1.0;
        for (int k = 0; k <= maxKey; k++)
        {
            double q = pmf(k);
            tailProb -= q;
            accObs += counts.GetValueOrDefault(k);
            accExp += q * n;
            if (accExp >= 5.0)
            {
                pooledObs.Add(accObs);
                pooledExp.Add(accExp);
                accObs = 0; accExp = 0;
            }
        }
        if (tailProb > 0) accExp += tailProb * n;
        if (accExp > 0)
        {
            if (pooledExp.Count > 0 && accExp < 5.0)
            {
                pooledObs[^1] += accObs;
                pooledExp[^1] += accExp;
            }
            else
            {
                pooledObs.Add(accObs);
                pooledExp.Add(accExp);
            }
        }

        double chi2 = 0;
        for (int i = 0; i < pooledObs.Count; i++)
        {
            double d = pooledObs[i] - pooledExp[i];
            chi2 += d * d / pooledExp[i];
        }
        int df = Math.Max(1, pooledObs.Count - 1);
        double chi2P = StatMath.ChiSquarePValue(chi2, df);

        double tvdLimit = Math.Max(0.03, 1.5 * Math.Sqrt(df / (double)n));
        bool passed = chi2P > 0.005 && tvd < tvdLimit;
        return new(name, mom, chi2, df, chi2P, tvd, kl, keys, empPmf, theoPmf, passed);
    }
}
