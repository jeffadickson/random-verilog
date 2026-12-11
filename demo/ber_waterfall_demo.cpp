// ============================================================================
// ber_waterfall_demo.cpp — Real-Time C++26 std::simd Wireless BER Waterfall
// ============================================================================
// Simulates QPSK, 16-QAM, and 64-QAM links through the bit-true dual-CA-90/150
// I/Q AWGN channel (rng_awgn_channel bit-exact model in C++26 std::simd) across
// SNR = 0..24 dB, compares measured hardware-exact SER/BER against exact
// theoretical erfc curves, and writes docs/charts/ber_waterfall_demo.svg.
// ============================================================================
#include "rng_simd.hpp"

#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <fstream>
#include <string>
#include <vector>

using namespace random_verilog;

struct SweepPoint {
    double snr_db;
    double meas_ser;
    double theo_ser;
};

static inline int slice_pam(int v, int M_side, int step) noexcept {
    // M_side in {2, 4, 8}; levels are (2*idx - (M_side-1)) * (step/2)
    int half = step / 2;
    int min_lvl = -(M_side - 1) * half;
    int idx = (v - min_lvl + half) / step;
    if (idx < 0) idx = 0;
    if (idx >= M_side) idx = M_side - 1;
    return idx;
}

static double theo_qam_ser(int M, double snr_db) {
    double snr = std::pow(10.0, snr_db / 10.0);
    double sqrtM = std::sqrt(static_cast<double>(M));
    double arg = std::sqrt((3.0 * snr) / (2.0 * (M - 1.0)));
    double p_pam = (1.0 - 1.0 / sqrtM) * std::erfc(arg);
    return 1.0 - (1.0 - p_pam) * (1.0 - p_pam);
}

static std::vector<SweepPoint> run_qam_sweep(int M, int step, int symbols_per_pt,
                                             const std::vector<double>& snr_pts,
                                             uint64_t seed_i, uint64_t seed_q) {
    int M_side = static_cast<int>(std::round(std::sqrt(static_cast<double>(M))));
    int half = step / 2;
    double es = 0.0;
    for (int i = 0; i < M_side; ++i) {
        for (int q = 0; q < M_side; ++q) {
            double li = (2 * i - (M_side - 1)) * half;
            double lq = (2 * q - (M_side - 1)) * half;
            es += li * li + lq * lq;
        }
    }
    es /= static_cast<double>(M);

    // Pre-generate deterministic Gray/uniform QAM symbols
    std::vector<uint32_t> tx(symbols_per_pt);
    std::vector<uint8_t>  tx_i(symbols_per_pt), tx_q(symbols_per_pt);
    uint32_t lcg = 0x13579BDFu ^ static_cast<uint32_t>(M * 997);
    for (int k = 0; k < symbols_per_pt; ++k) {
        lcg = lcg * 1664525u + 1013904223u;
        int ii = static_cast<int>((lcg >> 24) % static_cast<uint32_t>(M_side));
        int iq = static_cast<int>((lcg >> 16) % static_cast<uint32_t>(M_side));
        tx_i[k] = static_cast<uint8_t>(ii);
        tx_q[k] = static_cast<uint8_t>(iq);
        int16_t li = static_cast<int16_t>((2 * ii - (M_side - 1)) * half);
        int16_t lq = static_cast<int16_t>((2 * iq - (M_side - 1)) * half);
        tx[k] = (static_cast<uint32_t>(static_cast<uint16_t>(li)) << 16)
              |  static_cast<uint32_t>(static_cast<uint16_t>(lq));
    }

    std::vector<uint32_t> rx(symbols_per_pt);
    std::vector<SweepPoint> res;
    AwgnChannelBitTrue ch;
    for (double snr_db : snr_pts) {
        double snr = std::pow(10.0, snr_db / 10.0);
        double sigma = std::sqrt((es / snr) / 2.0);
        uint32_t sigma_q16 = static_cast<uint32_t>(std::llround(sigma * 65536.0));

        ch.configure(seed_i ^ static_cast<uint64_t>(snr_db * 100), seed_q ^ static_cast<uint64_t>(M * 77), true);
        ch.process_batch(tx.data(), rx.data(), tx.size(), true, true, true, 0, sigma_q16);

        int errs = 0;
        for (int k = 0; k < symbols_per_pt; ++k) {
            int16_t ri = static_cast<int16_t>(rx[k] >> 16);
            int16_t rq = static_cast<int16_t>(rx[k] & 0xFFFFu);
            if (slice_pam(ri, M_side, step) != tx_i[k] || slice_pam(rq, M_side, step) != tx_q[k])
                ++errs;
        }
        res.push_back({snr_db, static_cast<double>(errs) / symbols_per_pt, theo_qam_ser(M, snr_db)});
    }
    return res;
}

static void write_svg(const std::string& path,
                      const std::vector<SweepPoint>& qpsk,
                      const std::vector<SweepPoint>& qam16,
                      const std::vector<SweepPoint>& qam64,
                      double elapsed_ms, int total_syms) {
    const int W = 1120, H = 560;
    const double left = 84, top = 74, pw = 990, ph = 420;
    const double xMin = 0.0, xMax = 24.0;
    const double yMinLog = -5.0, yMaxLog = 0.0; // SER 1e-5 .. 1

    auto sx = [&](double snr) { return left + ((snr - xMin) / (xMax - xMin)) * pw; };
    auto sy = [&](double ser) {
        double lg = std::log10(std::max(ser, 1e-5));
        lg = std::max(yMinLog, std::min(yMaxLog, lg));
        return top + (1.0 - (lg - yMinLog) / (yMaxLog - yMinLog)) * ph;
    };

    std::ofstream f(path);
    f << "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 " << W << " " << H << "\" width=\"" << W << "\" height=\"" << H
      << "\" style=\"font-family:'Segoe UI',system-ui,sans-serif;background:#0f172a\">\n";
    f << "  <rect width=\"" << W << "\" height=\"" << H << "\" fill=\"#0f172a\" rx=\"10\"/>\n";
    f << "  <rect x=\"18\" y=\"16\" width=\"" << (W - 36) << "\" height=\"" << (H - 32) << "\" fill=\"#1e293b\" stroke=\"#334155\" stroke-width=\"1.2\" rx=\"8\"/>\n";
    f << "  <text x=\"36\" y=\"42\" fill=\"#f8fafc\" font-size=\"18\" font-weight=\"700\">C++26 std::simd Bit-True AWGN Channel Demo — QPSK / 16-QAM / 64-QAM SER Waterfall</text>\n";
    char sub[256];
    std::snprintf(sub, sizeof(sub), "%.2fM complex I/Q symbols simulated via dual CA-90/150 AWGN in %.1f ms (%.1f Msym/s) | Dashed = Exact Theory, Dots = Hardware-Exact Simulation",
                  total_syms / 1e6, elapsed_ms, (total_syms / 1e6) / (elapsed_ms / 1e3));
    f << "  <text x=\"36\" y=\"61\" fill=\"#94a3b8\" font-size=\"11.5\">" << sub << "</text>\n";

    // Grid
    for (int d = 0; d <= 24; d += 2) {
        double x = sx(d);
        f << "  <line x1=\"" << x << "\" y1=\"" << top << "\" x2=\"" << x << "\" y2=\"" << (top + ph) << "\" stroke=\"#334155\" stroke-width=\"0.7\" stroke-dasharray=\"3,3\"/>\n";
        f << "  <text x=\"" << x << "\" y=\"" << (top + ph + 18) << "\" text-anchor=\"middle\" fill=\"#94a3b8\" font-size=\"10.5\">" << d << " dB</text>\n";
    }
    for (int e = -5; e <= 0; ++e) {
        double y = sy(std::pow(10.0, e));
        f << "  <line x1=\"" << left << "\" y1=\"" << y << "\" x2=\"" << (left + pw) << "\" y2=\"" << y << "\" stroke=\"#334155\" stroke-width=\"0.8\" stroke-dasharray=\"3,3\"/>\n";
        f << "  <text x=\"" << (left - 10) << "\" y=\"" << (y + 4) << "\" text-anchor=\"end\" fill=\"#94a3b8\" font-size=\"10.5\">10^" << e << "</text>\n";
    }
    f << "  <rect x=\"" << left << "\" y=\"" << top << "\" width=\"" << pw << "\" height=\"" << ph << "\" fill=\"none\" stroke=\"#475569\" stroke-width=\"1.1\"/>\n";

    auto drawSeries = [&](const std::vector<SweepPoint>& pts, const char* col, const char* name, int legIdx) {
        // Theoretical dashed curve
        f << "  <polyline fill=\"none\" stroke=\"" << col << "\" stroke-width=\"2.0\" stroke-dasharray=\"6,4\" points=\"";
        for (const auto& p : pts)
            if (p.theo_ser >= 1e-5) f << sx(p.snr_db) << "," << sy(p.theo_ser) << " ";
        f << "\"/>\n";
        // Measured solid curve + markers
        f << "  <polyline fill=\"none\" stroke=\"" << col << "\" stroke-width=\"2.2\" points=\"";
        for (const auto& p : pts)
            if (p.meas_ser >= 1e-5) f << sx(p.snr_db) << "," << sy(p.meas_ser) << " ";
        f << "\"/>\n";
        for (const auto& p : pts) {
            if (p.meas_ser >= 1e-5)
                f << "  <circle cx=\"" << sx(p.snr_db) << "\" cy=\"" << sy(p.meas_ser) << "\" r=\"4.2\" fill=\"" << col << "\" stroke=\"#0f172a\" stroke-width=\"1.2\"/>\n";
        }
        double lx = left + pw - 210, ly = top + 24 + legIdx * 24;
        f << "  <line x1=\"" << lx << "\" y1=\"" << ly << "\" x2=\"" << (lx + 26) << "\" y2=\"" << ly << "\" stroke=\"" << col << "\" stroke-width=\"2.5\"/>\n";
        f << "  <circle cx=\"" << (lx + 13) << "\" cy=\"" << ly << "\" r=\"3.8\" fill=\"" << col << "\"/>\n";
        f << "  <text x=\"" << (lx + 34) << "\" y=\"" << (ly + 4) << "\" fill=\"#f8fafc\" font-size=\"12\" font-weight=\"600\">" << name << "</text>\n";
    };

    drawSeries(qpsk,  "#34d399", "QPSK (M=4)",    0);
    drawSeries(qam16, "#38bdf8", "16-QAM (M=16)", 1);
    drawSeries(qam64, "#f472b6", "64-QAM (M=64)", 2);

    f << "  <text x=\"" << (left + pw / 2) << "\" y=\"" << (H - 22) << "\" text-anchor=\"middle\" fill=\"#cbd5e1\" font-size=\"12\">Complex Channel SNR (Es/N0, dB)</text>\n";
    f << "  <text x=\"26\" y=\"" << (top + ph / 2) << "\" text-anchor=\"middle\" fill=\"#cbd5e1\" font-size=\"12\" transform=\"rotate(-90 26 " << (top + ph / 2) << ")\">Symbol Error Rate (SER)</text>\n";
    f << "</svg>\n";
}

int main(int argc, char** argv) {
    std::string outSvg = argc > 1 ? argv[1] : "docs/charts/ber_waterfall_demo.svg";
    constexpr int SYMS = 100'000;

    std::vector<double> snr_qpsk, snr_16, snr_64;
    for (double s = 0; s <= 13; s += 1.0) snr_qpsk.push_back(s);
    for (double s = 4; s <= 20; s += 1.0) snr_16.push_back(s);
    for (double s = 10; s <= 24; s += 1.0) snr_64.push_back(s);

    auto t0 = std::chrono::steady_clock::now();
    auto qpsk  = run_qam_sweep(4,  12000, SYMS, snr_qpsk, luts::CA64_SEED_I, luts::CA64_SEED_Q);
    auto qam16 = run_qam_sweep(16,  5000, SYMS, snr_16,   luts::CA64_SEED_I ^ 0x1111ULL, luts::CA64_SEED_Q ^ 0x2222ULL);
    auto qam64 = run_qam_sweep(64,  2400, SYMS, snr_64,   luts::CA64_SEED_I ^ 0x3333ULL, luts::CA64_SEED_Q ^ 0x4444ULL);
    auto t1 = std::chrono::steady_clock::now();

    double ms = std::chrono::duration<double, std::milli>(t1 - t0).count();
    int total = SYMS * static_cast<int>(snr_qpsk.size() + snr_16.size() + snr_64.size());
    std::printf("Simulated %.2fM complex I/Q AWGN symbols in %.1f ms (%.1f Msym/s)\n",
                total / 1e6, ms, (total / 1e6) / (ms / 1e3));

    auto printSample = [](const char* name, const std::vector<SweepPoint>& pts) {
        std::printf("  %s:\n", name);
        for (size_t i = 0; i < pts.size(); i += 3)
            std::printf("    SNR=%4.1f dB | Measured SER=%9.6f | Exact Theory=%9.6f\n",
                        pts[i].snr_db, pts[i].meas_ser, pts[i].theo_ser);
    };
    printSample("QPSK", qpsk);
    printSample("16-QAM", qam16);
    printSample("64-QAM", qam64);

    write_svg(outSvg, qpsk, qam16, qam64, ms, total);
    std::printf("Wrote %s\n", outSvg.c_str());
    return 0;
}
