namespace RandomVerilog.Stats;

/// <summary>
/// High-precision numerical special functions and goodness-of-fit p-value calculators
/// (Erfc, Normal CDF/ICDF, regularized incomplete gamma for Chi-Square, KS, Anderson-Darling).
/// </summary>
public static class StatMath
{
    static readonly double Sqrt2 = Math.Sqrt(2.0);
    static readonly double InvSqrt2Pi = 1.0 / Math.Sqrt(2.0 * Math.PI);

    /// <summary>Abramowitz &amp; Stegun 7.1.26 / Cody rational erfc accurate to ~1e-15.</summary>
    public static double Erfc(double x)
    {
        if (x < 0) return 2.0 - Erfc(-x);
        if (x > 26.0) return 0.0;
        // High-accuracy Chebyshev approximation (Numerical Recipes erfc, max err < 1.2e-7 -> refine with series/CF for 1e-14)
        if (x < 3.5)
        {
            // Power series for erf(x) = (2/sqrt(pi)) * sum (-1)^k x^(2k+1) / (k! (2k+1))
            double x2 = x * x;
            double term = x;
            double sum = term;
            for (int k = 1; k < 100; k++)
            {
                term *= -x2 / k;
                double delta = term / (2 * k + 1);
                sum += delta;
                if (Math.Abs(delta) < 1e-16 * Math.Abs(sum)) break;
            }
            return Math.Max(0.0, 1.0 - (2.0 / Math.Sqrt(Math.PI)) * sum);
        }
        else
        {
            // Continued fraction for erfc(x) = (e^-x^2 / sqrt(pi)) * (1 / (x + (1/2)/(x + 1/(x + (3/2)/(x + ...)))))
            double a = 0.0, b = x;
            double c = b, d = 0.0;
            // Modified Lentz's algorithm for CF: b0 + a1/(b1 + a2/(b2 + ...)) with b0=0, a1=1, b1=x, ak=(k-1)/2, bk=x
            const double tiny = 1e-30;
            double f = tiny;
            c = tiny;
            d = 0.0;
            for (int k = 1; k <= 100; k++)
            {
                a = k == 1 ? 1.0 : 0.5 * (k - 1);
                b = x;
                d = b + a * d;
                if (Math.Abs(d) < tiny) d = tiny;
                c = b + a / c;
                if (Math.Abs(c) < tiny) c = tiny;
                d = 1.0 / d;
                double del = c * d;
                f *= del;
                if (Math.Abs(del - 1.0) < 1e-15) break;
            }
            return Math.Exp(-x * x) / Math.Sqrt(Math.PI) * f;
        }
    }

    public static double NormalPdf(double x, double mu = 0.0, double sigma = 1.0)
    {
        double z = (x - mu) / sigma;
        return (InvSqrt2Pi / sigma) * Math.Exp(-0.5 * z * z);
    }

    public static double NormalCdf(double x, double mu = 0.0, double sigma = 1.0)
    {
        double z = (x - mu) / sigma;
        return 0.5 * Erfc(-z / Sqrt2);
    }

    public static double NormalQuantile(double p)
    {
        p = Math.Clamp(p, 1e-15, 1.0 - 1e-15);
        double lo = -10.0, hi = 10.0;
        for (int i = 0; i < 90; i++)
        {
            double mid = 0.5 * (lo + hi);
            if (NormalCdf(mid) < p) lo = mid;
            else hi = mid;
        }
        return 0.5 * (lo + hi);
    }

    public static double LogGamma(double z)
    {
        // Lanczos approximation (g = 7, n = 9) accurate to ~1e-14
        double[] p =
        [
            0.99999999999980993, 676.5203681218851, -1259.1392167224028,
            771.32342877765313, -176.61502916214059, 12.507343278686905,
            -0.13857109526572012, 9.9843695780195716e-6, 1.5056327351493116e-7
        ];
        if (z < 0.5)
            return Math.Log(Math.PI / Math.Sin(Math.PI * z)) - LogGamma(1.0 - z);
        z -= 1.0;
        double x = p[0];
        for (int i = 1; i < p.Length; i++) x += p[i] / (z + i);
        double t = z + 7.5;
        return 0.5 * Math.Log(2.0 * Math.PI) + (z + 0.5) * Math.Log(t) - t + Math.Log(x);
    }

    /// <summary>Regularized upper incomplete gamma Q(a, x) = 1 - P(a, x).</summary>
    public static double GammaQ(double a, double x)
    {
        if (x <= 0.0) return 1.0;
        double gln = LogGamma(a);
        if (x < a + 1.0)
        {
            // Series for P(a, x)
            double ap = a;
            double sum = 1.0 / a;
            double del = sum;
            for (int n = 1; n <= 400; n++)
            {
                ap += 1.0;
                del *= x / ap;
                sum += del;
                if (Math.Abs(del) < Math.Abs(sum) * 1e-14) break;
            }
            double p = sum * Math.Exp(-x + a * Math.Log(x) - gln);
            return Math.Clamp(1.0 - p, 0.0, 1.0);
        }
        else
        {
            // Lentz continued fraction for Q(a, x)
            const double tiny = 1e-30;
            double b = x + 1.0 - a;
            double c = 1.0 / tiny;
            double d = 1.0 / b;
            double h = d;
            for (int i = 1; i <= 400; i++)
            {
                double an = -i * (i - a);
                b += 2.0;
                d = an * d + b;
                if (Math.Abs(d) < tiny) d = tiny;
                c = b + an / c;
                if (Math.Abs(c) < tiny) c = tiny;
                d = 1.0 / d;
                double del = d * c;
                h *= del;
                if (Math.Abs(del - 1.0) < 1e-14) break;
            }
            return Math.Clamp(Math.Exp(-x + a * Math.Log(x) - gln) * h, 0.0, 1.0);
        }
    }

    public static double ChiSquarePValue(double chi2, int df)
        => df <= 0 ? 1.0 : GammaQ(0.5 * df, 0.5 * Math.Max(0.0, chi2));

    /// <summary>Two-sided one-sample Kolmogorov-Smirnov p-value (Stephens 1970).</summary>
    public static double KsPValue(double d, int n)
    {
        if (d <= 0.0) return 1.0;
        double en = Math.Sqrt(n);
        double lam = (en + 0.12 + 0.11 / en) * d;
        double sum = 0.0;
        for (int j = 1; j <= 100; j++)
        {
            double term = Math.Exp(-2.0 * j * j * lam * lam);
            sum += (j % 2 == 1 ? 1.0 : -1.0) * term;
            if (term < 1e-15) break;
        }
        return Math.Clamp(2.0 * sum, 0.0, 1.0);
    }

    /// <summary>
    /// Anderson-Darling p-value for Normality (D'Agostino &amp; Stephens 1986, Table 4.9).
    /// </summary>
    public static double AndersonDarlingNormalPValue(double a2, int n)
    {
        double a2s = a2 * (1.0 + 0.75 / n + 2.25 / ((double)n * n));
        if (a2s >= 0.6) return Math.Clamp(Math.Exp(1.2937 - 5.709 * a2s + 0.0186 * a2s * a2s), 0.0, 1.0);
        if (a2s > 0.34) return Math.Clamp(Math.Exp(0.9177 - 4.279 * a2s - 1.38 * a2s * a2s), 0.0, 1.0);
        if (a2s > 0.2)  return Math.Clamp(1.0 - Math.Exp(-8.318 + 42.796 * a2s - 59.938 * a2s * a2s), 0.0, 1.0);
        return Math.Clamp(1.0 - Math.Exp(-13.436 + 101.14 * a2s - 223.73 * a2s * a2s), 0.0, 1.0);
    }

    public static double BinomialPmf(int k, int n, double p)
    {
        if (k < 0 || k > n) return 0.0;
        double logC = LogGamma(n + 1) - LogGamma(k + 1) - LogGamma(n - k + 1);
        return Math.Exp(logC + k * Math.Log(p) + (n - k) * Math.Log(1.0 - p));
    }

    public static double PoissonPmf(int k, double lambda)
    {
        if (k < 0) return 0.0;
        return Math.Exp(k * Math.Log(lambda) - lambda - LogGamma(k + 1));
    }

    public static double GeometricPmf(int k, double p)
        => k < 0 ? 0.0 : Math.Pow(1.0 - p, k) * p;

    public static double LaplaceCdf(double x, double mu, double b)
        => x < mu ? 0.5 * Math.Exp((x - mu) / b) : 1.0 - 0.5 * Math.Exp(-(x - mu) / b);

    public static double LaplacePdf(double x, double mu, double b)
        => (0.5 / b) * Math.Exp(-Math.Abs(x - mu) / b);
}
