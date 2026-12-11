// ============================================================================
// rng_capi.cpp — C ABI Shared Library for SharpTestBench Bit-True Verification
// ============================================================================
#include "rng_simd.hpp"

#include <cstdint>

#if defined(_WIN32)
  #define RV_API __declspec(dllexport)
#else
  #define RV_API __attribute__((visibility("default")))
#endif

extern "C" {

RV_API uint32_t rv_simd_u32_lanes() noexcept {
    return static_cast<uint32_t>(random_verilog::V32::size());
}

RV_API uint32_t rv_simd_u64_lanes() noexcept {
    return static_cast<uint32_t>(random_verilog::V64::size());
}

RV_API void rv_dist_generate(
    uint32_t dist_mode, uint32_t param_a, uint32_t param_b,
    uint64_t seed, int whiten_en, int range_en, int single_step, int warmup_en,
    uint32_t* out_data, uint32_t count) noexcept
{
    random_verilog::generate_simd_batch(
        dist_mode, param_a, param_b, seed,
        whiten_en != 0, range_en != 0, single_step != 0, warmup_en != 0,
        out_data, static_cast<std::size_t>(count));
}

RV_API void rv_awgn_process(
    const uint32_t* in_data, uint32_t* out_data, uint32_t count,
    uint64_t seed_i, uint64_t seed_q,
    int noise_en, int iq_mode, int whiten_en, int warmup_en,
    int32_t mu_q16, uint32_t sigma_q16,
    uint32_t* out_sat_count) noexcept
{
    random_verilog::AwgnChannelBitTrue ch;
    ch.configure(seed_i, seed_q, warmup_en != 0);
    ch.process_batch(in_data, out_data, static_cast<std::size_t>(count),
                     noise_en != 0, iq_mode != 0, whiten_en != 0,
                     mu_q16, sigma_q16);
    if (out_sat_count) *out_sat_count = ch.sat_count;
}

} // extern "C"
