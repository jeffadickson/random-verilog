namespace RandomVerilog.Stats;

public sealed record PinkNoiseMetrics(
    int Count,
    double Mean,
    double StdDev,
    double SlopeDbPerDecade,
    double AlphaExponent,
    double R2LogLog,
    double[] LogFreqs,
    double[] PsdDb,
    bool Passed);

public sealed record AwgnChannelMetrics(
    long Cycles,
    long Stalls,
    double TargetRealSnrDb,
    double MeasuredRealSnrDb,
    double RealNoiseMean,
    double RealNoiseStd,
    double RealNoiseExpectedStd,
    double RealNoiseAdP,
    double TargetIqSnrDb,
    double MeasuredIqSnrDb,
    double IqEvmPercent,
    double IqSigmaI,
    double IqSigmaQ,
    double IqExpectedSigma,
    double IqCrossCorr,
    double IqSerPercent,
    bool Passed);

public static class ExtendedEvaluator
{
    public static double GammaCdf(double x, double k, double theta)
        => x <= 0.0 ? 0.0 : 1.0 - StatMath.GammaQ(k, x / theta);

    public static double GammaPdf(double x, double k, double theta)
        => x <= 0.0 ? 0.0 : Math.Exp((k - 1.0) * Math.Log(x) - x / theta - k * Math.Log(theta) - StatMath.LogGamma(k));

    public static double RayleighCdf(double x, double sigma)
        => x <= 0.0 ? 0.0 : 1.0 - Math.Exp(-(x * x) / (2.0 * sigma * sigma));

    public static double RayleighPdf(double x, double sigma)
        => x <= 0.0 ? 0.0 : (x / (sigma * sigma)) * Math.Exp(-(x * x) / (2.0 * sigma * sigma));

    public static double CauchyCdf(double x, double x0, double gamma)
        => 0.5 + Math.Atan((x - x0) / gamma) / Math.PI;

    public static double CauchyPdf(double x, double x0, double gamma)
    {
        double z = (x - x0) / gamma;
        return 1.0 / (Math.PI * gamma * (1.0 + z * z));
    }

    /// <summary>Exact closed-form Student-t(nu=5) CDF.</summary>
    public static double StudentT5Cdf(double t)
    {
        double s5 = Math.Sqrt(5.0);
        double d = 5.0 + t * t;
        return 0.5 + (Math.Atan(t / s5) + (t * s5) / d + (10.0 * t * s5) / (3.0 * d * d)) / Math.PI;
    }

    public static double StudentTPdf(double t, double nu)
    {
        double logC = StatMath.LogGamma(0.5 * (nu + 1.0)) - 0.5 * Math.Log(nu * Math.PI) - StatMath.LogGamma(0.5 * nu);
        return Math.Exp(logC - 0.5 * (nu + 1.0) * Math.Log(1.0 + (t * t) / nu));
    }

    public static ContinuousMetrics EvaluateRayleigh(string name, uint[] rawQ16, double sigma)
    {
        var x = rawQ16.Select(v => v / 65536.0).ToArray();
        double expMean = sigma * Math.Sqrt(Math.PI / 2.0);
        double expStd  = sigma * Math.Sqrt((4.0 - Math.PI) / 2.0);
        var mom = StatEvaluator.ComputeMoments(x, expMean, expStd, 0.6311, 0.2451);
        var (ksD, ksP) = StatEvaluator.KolmogorovSmirnov(x, v => RayleighCdf(v, sigma));
        var (c2, df, c2P) = StatEvaluator.EqualProbChiSquare(x, v => RayleighCdf(v, sigma), 40);
        var acf = StatEvaluator.ComputeAcf(x, 16);
        bool ok = ksP > 0.005 && c2P > 0.005;
        return new(name, mom, ksD, ksP, c2, df, c2P, null, null, null, null, acf, ok, new());
    }

    public static ContinuousMetrics EvaluateChiSq(string name, uint[] rawQ16, int k)
    {
        var x = rawQ16.Select(v => v / 65536.0).ToArray();
        var mom = StatEvaluator.ComputeMoments(x, k, Math.Sqrt(2.0 * k), Math.Sqrt(8.0 / k), 12.0 / k);
        var (ksD, ksP) = StatEvaluator.KolmogorovSmirnov(x, v => GammaCdf(v, 0.5 * k, 2.0));
        var (c2, df, c2P) = StatEvaluator.EqualProbChiSquare(x, v => GammaCdf(v, 0.5 * k, 2.0), 40);
        var acf = StatEvaluator.ComputeAcf(x, 16);
        bool ok = ksP > 0.005 && c2P > 0.005;
        return new(name, mom, ksD, ksP, c2, df, c2P, null, null, null, null, acf, ok, new());
    }

    public static ContinuousMetrics EvaluateGamma(string name, uint[] rawQ16, int k, double theta)
    {
        var x = rawQ16.Select(v => v / 65536.0).ToArray();
        var mom = StatEvaluator.ComputeMoments(x, k * theta, Math.Sqrt(k) * theta, 2.0 / Math.Sqrt(k), 6.0 / k);
        var (ksD, ksP) = StatEvaluator.KolmogorovSmirnov(x, v => GammaCdf(v, k, theta));
        var (c2, df, c2P) = StatEvaluator.EqualProbChiSquare(x, v => GammaCdf(v, k, theta), 40);
        var acf = StatEvaluator.ComputeAcf(x, 16);
        bool ok = ksP > 0.005 && c2P > 0.005;
        return new(name, mom, ksD, ksP, c2, df, c2P, null, null, null, null, acf, ok, new());
    }

    public static ContinuousMetrics EvaluateCauchy(string name, uint[] rawQ16, double x0, double gamma)
    {
        var x = rawQ16.Select(v => unchecked((int)v) / 65536.0).ToArray();
        var sorted = (double[])x.Clone();
        Array.Sort(sorted);
        double median = sorted[sorted.Length / 2];
        double q25 = sorted[sorted.Length / 4];
        double q75 = sorted[(3 * sorted.Length) / 4];
        double iqr = q75 - q25;
        var mom = StatEvaluator.ComputeMoments(x, x0, double.NaN, 0.0, double.NaN);
        var (ksD, ksP) = StatEvaluator.KolmogorovSmirnov(x, v => CauchyCdf(v, x0, gamma));
        var (c2, df, c2P) = StatEvaluator.EqualProbChiSquare(x, v => CauchyCdf(v, x0, gamma), 40);
        var acf = StatEvaluator.ComputeAcf(x, 16);
        bool ok = ksP > 0.005 && c2P > 0.005 && Math.Abs(median - x0) < 0.15 * gamma && Math.Abs(iqr - 2.0 * gamma) < 0.25 * gamma;
        return new(name, mom, ksD, ksP, c2, df, c2P, null, null, null, null, acf, ok,
            new() { ["median"] = median, ["iqr"] = iqr });
    }

    public static ContinuousMetrics EvaluateStudentT5(string name, uint[] rawQ16)
    {
        var x = rawQ16.Select(v => unchecked((int)v) / 65536.0).ToArray();
        double expStd = Math.Sqrt(5.0 / 3.0);
        var mom = StatEvaluator.ComputeMoments(x, 0.0, expStd, 0.0, 6.0);
        var (ksD, ksP) = StatEvaluator.KolmogorovSmirnov(x, StudentT5Cdf);
        var (c2, df, c2P) = StatEvaluator.EqualProbChiSquare(x, StudentT5Cdf, 40);
        var acf = StatEvaluator.ComputeAcf(x, 16);
        bool ok = ksP > 0.005 && c2P > 0.005;
        return new(name, mom, ksD, ksP, c2, df, c2P, null, null, null, null, acf, ok, new());
    }

    public static PinkNoiseMetrics EvaluatePinkNoise(uint[] rawQ16)
    {
        var x = rawQ16.Select(v => unchecked((int)v) / 65536.0).ToArray();
        double mean = x.Average();
        double std = Math.Sqrt(x.Sum(v => (v - mean) * (v - mean)) / (x.Length - 1));
        var (freqs, psdDb, _, _) = StatEvaluator.WelchPsd(x, 512);

        // Linear regression of PSD (dB) vs log10(f) over 1/f passband f in [0.006, 0.25]
        var xs = new List<double>();
        var ys = new List<double>();
        for (int k = 1; k < freqs.Length - 1; k++)
        {
            if (freqs[k] >= 0.006 && freqs[k] <= 0.25)
            {
                xs.Add(Math.Log10(freqs[k]));
                ys.Add(psdDb[k]);
            }
        }
        double mx = xs.Average(), my = ys.Average();
        double sxx = 0, sxy = 0, syy = 0;
        for (int i = 0; i < xs.Count; i++)
        {
            double dx = xs[i] - mx, dy = ys[i] - my;
            sxx += dx * dx; sxy += dx * dy; syy += dy * dy;
        }
        double slope = sxy / sxx; // Ideal 1/f = -10.0 dB/decade
        double r2 = (sxy * sxy) / (sxx * syy);
        double alpha = slope / 10.0; // Ideal = -1.0

        bool ok = slope >= -12.5 && slope <= -7.5 && r2 > 0.85 && Math.Abs(mean) < 0.25;
        return new(x.Length, mean, std, slope, alpha, r2,
            freqs.Skip(1).Take(freqs.Length - 2).Select(Math.Log10).ToArray(),
            psdDb.Skip(1).Take(psdDb.Length - 2).ToArray(), ok);
    }

    public static AwgnChannelMetrics EvaluateAwgnChannel(
        long cycles, long stalls,
        double targetRealSnrDb, double expectedRealSigma, uint[] realClean, uint[] realNoisy,
        double targetIqSnrDb, double expectedIqSigma, uint[] iqClean, uint[] iqNoisy)
    {
        // Real S16.16 Sine Wave SNR + Noise Residual Normality
        int nr = realClean.Length;
        double sigPow = 0, noisePow = 0;
        var resReal = new double[nr];
        for (int i = 0; i < nr; i++)
        {
            double c = unchecked((int)realClean[i]) / 65536.0;
            double y = unchecked((int)realNoisy[i]) / 65536.0;
            double e = y - c;
            resReal[i] = e;
            sigPow += c * c;
            noisePow += e * e;
        }
        double measRealSnr = 10.0 * Math.Log10(sigPow / noisePow);
        double realNMean = resReal.Average();
        double realNStd = Math.Sqrt(resReal.Sum(v => (v - realNMean) * (v - realNMean)) / (nr - 1));
        var (_, realAdP) = StatEvaluator.AndersonDarlingNormal(resReal);

        // Complex 16-QAM I/Q SNR, EVM, I/Q Cross-Correlation & Hard-Decision SER
        int nq = iqClean.Length;
        double iqSigPow = 0, iqErrPow = 0;
        var ei = new double[nq];
        var eq = new double[nq];
        int symErr = 0;
        static short Slice16Qam(double v) => v < -8000 ? (short)-12000 : (v < 0 ? (short)-4000 : (v < 8000 ? (short)4000 : (short)12000));
        for (int k = 0; k < nq; k++)
        {
            short ci = unchecked((short)(iqClean[k] >> 16));
            short cq = unchecked((short)(iqClean[k] & 0xFFFFU));
            short yi = unchecked((short)(iqNoisy[k] >> 16));
            short yq = unchecked((short)(iqNoisy[k] & 0xFFFFU));
            double di = yi - ci, dq = yq - cq;
            ei[k] = di; eq[k] = dq;
            iqSigPow += (double)ci * ci + (double)cq * cq;
            iqErrPow += di * di + dq * dq;
            if (Slice16Qam(yi) != ci || Slice16Qam(yq) != cq) symErr++;
        }
        double measIqSnr = 10.0 * Math.Log10(iqSigPow / iqErrPow);
        double evmPct = 100.0 * Math.Sqrt(iqErrPow / iqSigPow);
        double mi = ei.Average(), mq = eq.Average();
        double vi = 0, vq = 0, cov = 0;
        for (int k = 0; k < nq; k++)
        {
            double a = ei[k] - mi, b = eq[k] - mq;
            vi += a * a; vq += b * b; cov += a * b;
        }
        double sigI = Math.Sqrt(vi / (nq - 1));
        double sigQ = Math.Sqrt(vq / (nq - 1));
        double rhoIq = cov / Math.Sqrt(vi * vq);
        double serPct = 100.0 * symErr / nq;

        bool ok = Math.Abs(measRealSnr - targetRealSnrDb) < 0.35
               && Math.Abs(measIqSnr - targetIqSnrDb) < 0.35
               && Math.Abs(rhoIq) < 0.05
               && realAdP > 0.005;

        return new(cycles, stalls, targetRealSnrDb, measRealSnr, realNMean, realNStd, expectedRealSigma, realAdP,
            targetIqSnrDb, measIqSnr, evmPct, sigI, sigQ, expectedIqSigma, rhoIq, serPct, ok);
    }
}
