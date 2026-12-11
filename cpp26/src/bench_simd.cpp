// ============================================================================
// bench_simd.cpp — C++26 std::simd Parity Self-Test & Throughput Benchmark
// ============================================================================
#include "rng_simd.hpp"

#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <vector>

using namespace random_verilog;

int main() {
    std::printf("C++26 std::simd native AVX2 lanes: u32=%d, u64=%d\n",
                static_cast<int>(V32::size()), static_cast<int>(V64::size()));

    // 1. Verify 8-lane SIMD batch == 1-lane scalar bit-for-bit on ALL single-cycle modes
    constexpr uint32_t N = 4096;
    std::vector<uint32_t> simd_out(N), scalar_out(N);
    struct ModeCase { const char* name; uint32_t mode; uint32_t pa; uint32_t pb; };
    const ModeCase cases[] = {
        {"Gaussian(0,1)",    1, 0u,          0x00010000u},
        {"Gaussian(10,2.5)", 1, 0x000A0000u, 0x00028000u},
        {"Exponential(1)",   2, 0x00010000u, 0u},
        {"Bernoulli(0.3)",   3, 1288490189u, 0u},
        {"Laplace(0,1)",     7, 0u,          0x00010000u},
        {"Rayleigh(1.5)",    8, 0x00018000u, 0u},
        {"Cauchy(0,1)",     11, 0u,          0x00010000u},
    };
    for (const auto& c : cases) {
        generate_simd_batch(c.mode, c.pa, c.pb, luts::CA64_SEED_I, true, false, false, true, simd_out.data(), N);
        DistEngineBitTrue eng;
        eng.configure(luts::CA64_SEED_I, true);
        for (uint32_t i = 0; i < N; ++i)
            scalar_out[i] = eng.next_sample(c.mode, c.pa, c.pb, true, false, false);
        for (uint32_t i = 0; i < N; ++i) {
            if (simd_out[i] != scalar_out[i]) {
                std::fprintf(stderr, "SIMD_PARITY_MISMATCH %s idx=%u simd=0x%08X scalar=0x%08X\n",
                             c.name, i, simd_out[i], scalar_out[i]);
                return 1;
            }
        }
        std::printf("  [PASS] 8-lane std::simd == scalar bit-exact: %s (%u samples)\n", c.name, N);
    }

    // 2. Verify 4-lane parallel multi-stream CA-90/150 stepping
    {
        constexpr int W64 = static_cast<int>(V64::size());
        alignas(64) std::array<uint64_t, W64> seeds{};
        for (int i = 0; i < W64; ++i) seeds[i] = luts::CA64_SEED_I ^ (static_cast<uint64_t>(i + 1) * 0x9E3779B97F4A7C15ULL);
        VecN<uint64_t, W64> vs(seeds);
        std::array<Ca90150Core, W64> sc;
        for (int i = 0; i < W64; ++i) sc[i].reseed(seeds[i], false);
        for (int step = 0; step < 256; ++step) {
            auto vout = ca_extract_output_simd<W64>(vs, true, false);
            for (int lane = 0; lane < W64; ++lane) {
                uint32_t exp = sc[lane].next(true, false);
                if (vout[lane] != exp) {
                    std::fprintf(stderr, "CA_SIMD_MISMATCH step=%d lane=%d\n", step, lane);
                    return 1;
                }
            }
            vs = ca_step_leap_simd<W64>(vs, luts::CA64_MASK_I, 4);
        }
        std::printf("  [PASS] %d-lane parallel std::simd CA-90/150 + ARX == scalar bit-exact (256 steps)\n", W64);
    }

    // 3. Throughput benchmark (1M samples)
    constexpr uint32_t NB = 1'000'000;
    std::vector<uint32_t> bench_buf(NB);
    auto t0 = std::chrono::steady_clock::now();
    generate_simd_batch(1, 0u, 0x00010000u, luts::CA64_SEED_I, true, false, false, true, bench_buf.data(), NB);
    auto t1 = std::chrono::steady_clock::now();
    double ms = std::chrono::duration<double, std::milli>(t1 - t0).count();
    std::printf("  [BENCH] Gaussian AWGN C++26 std::simd: %.1f Msamples/s (%.2f ms for 1M samples, checksum=0x%08X)\n",
                (NB / 1e6) / (ms / 1e3), ms, bench_buf[NB - 1]);

    // 4-lane parallel CA + 4-lane Gaussian throughput (native 256-bit YMM, zero register splits)
    constexpr int W64 = static_cast<int>(V64::size());
    VecN<uint64_t, W64> s0(luts::CA64_SEED_I);
    uint32_t sink = 0;
    auto t2 = std::chrono::steady_clock::now();
    for (uint32_t i = 0; i < NB / W64; ++i) {
        auto u4 = ca_extract_output_simd<W64>(s0, true, false);
        s0 = ca_step_leap_simd<W64>(s0, luts::CA64_MASK_I, 4);
        auto g4 = gaussian_affine_simd<W64>(u4, 0, 0x00010000u);
        sink ^= static_cast<uint32_t>(g4[0]);
    }
    auto t3 = std::chrono::steady_clock::now();
    double ms_par = std::chrono::duration<double, std::milli>(t3 - t2).count();
    std::printf("  [BENCH] %d-stream parallel CA-90/150 + Gaussian std::simd: %.1f Msamples/s (%.2f ms for 1M, checksum=0x%08X)\n",
                W64, (NB / 1e6) / (ms_par / 1e3), ms_par, sink);
    return 0;
}
