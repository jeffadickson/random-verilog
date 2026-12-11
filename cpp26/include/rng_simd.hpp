// ============================================================================
// rng_simd.hpp — Bit-True C++26 std::simd Implementation of random-verilog
// ============================================================================
// Implements EVERY hardware primitive, ALL 14 probability distributions, and
// BOTH Real S16.16 and Complex I/Q AWGN channel injectors using standard C++26
// <simd> (std::simd::vec, std::simd::select, std::simd::rebind_t).
//
// Bit-exactness guarantee:
//   Uses the single-source-of-truth ROM tables in rng_luts.hpp and mirrors the
//   exact fixed-point widths, round-to-nearest biases, and saturating clamps
//   of rtl/*.sv so every single output bit matches Icarus Verilog / hardware!
// ============================================================================
#pragma once

#include "rng_luts.hpp"

#include <array>
#include <bit>
#include <cstdint>
#include <simd>

namespace random_verilog {

namespace simd = std::simd;

using V32  = simd::vec<uint32_t>;
using VI32 = simd::vec<int32_t>;
using V64  = simd::vec<uint64_t>;
using VI64 = simd::vec<int64_t>;

// Fixed-width 8-lane SIMD aliases matching AVX2 (and portable across widths)
template <typename T, int N>
using VecN = simd::vec<T, N>;

// ----------------------------------------------------------------------------
// 1. Vectorized 5-Level Binary-Tree CLZ32 (bit-exact to rtl/rng_clz32.sv)
// ----------------------------------------------------------------------------
template <int N = static_cast<int>(V32::size())>
inline VecN<uint32_t, N> clz32_simd(VecN<uint32_t, N> x) noexcept {
    using U32 = VecN<uint32_t, N>;
    const U32 zero(0u);
    const U32 one(1u);

    auto z16 = (x >> 16) == zero;
    U32  v16 = simd::select(z16, x & U32(0xFFFFu), x >> 16);

    auto z8  = (v16 >> 8) == zero;
    U32  v8  = simd::select(z8, v16 & U32(0xFFu), v16 >> 8);

    auto z4  = (v8 >> 4) == zero;
    U32  v4  = simd::select(z4, v8 & U32(0xFu), v8 >> 4);

    auto z2  = (v4 >> 2) == zero;
    U32  v2  = simd::select(z2, v4 & U32(0x3u), v4 >> 2);

    auto z1  = (v2 >> 1) == zero;

    return (simd::select(z16, U32(16u), zero))
         | (simd::select(z8,  U32(8u),  zero))
         | (simd::select(z4,  U32(4u),  zero))
         | (simd::select(z2,  U32(2u),  zero))
         | (simd::select(z1,  one,      zero));
}

// ----------------------------------------------------------------------------
// 2. Vectorized 64-bit Maximal-Length Rule 90/150 LHCA + ARX Whitener
// ----------------------------------------------------------------------------
template <int N = static_cast<int>(V64::size())>
inline VecN<uint64_t, N> ca_step_once_simd(VecN<uint64_t, N> s, uint64_t mask = luts::CA64_MASK_I) noexcept {
    using U64 = VecN<uint64_t, N>;
    return (s << 1) ^ (s >> 1) ^ (s & U64(mask));
}

template <int N = static_cast<int>(V64::size())>
inline VecN<uint64_t, N> ca_step_leap_simd(VecN<uint64_t, N> s, uint64_t mask = luts::CA64_MASK_I, int leaps = 4) noexcept {
    for (int i = 0; i < leaps; ++i) {
        s = ca_step_once_simd<N>(s, mask);
    }
    return s;
}

// Bit-exact site-spaced deinterleave (extract even/odd bits from 64-bit word)
// Uses exact parallel bit-compaction (BEXT/delta-swap) inside std::simd::vec<uint64_t>!
template <int N = static_cast<int>(V64::size())>
inline VecN<uint32_t, N> compact_even_bits_simd(VecN<uint64_t, N> x) noexcept {
    using U64 = VecN<uint64_t, N>;
    x = x & U64(0x5555555555555555ULL);
    x = (x | (x >> 1))  & U64(0x3333333333333333ULL);
    x = (x | (x >> 2))  & U64(0x0F0F0F0F0F0F0F0FULL);
    x = (x | (x >> 4))  & U64(0x00FF00FF00FF00FFULL);
    x = (x | (x >> 8))  & U64(0x0000FFFF0000FFFFULL);
    x = (x | (x >> 16)) & U64(0x00000000FFFFFFFFULL);
    return static_cast<VecN<uint32_t, N>>(x);
}

template <int N = static_cast<int>(V32::size())>
inline VecN<uint32_t, N> rotr32_simd(VecN<uint32_t, N> v, VecN<uint32_t, N> r) noexcept {
    using U32 = VecN<uint32_t, N>;
    U32 rr  = r & U32(31u);
    U32 inv = (U32(32u) - rr) & U32(31u);
    return simd::select(rr == U32(0u), v, (v >> rr) | (v << inv));
}

template <int N = static_cast<int>(V64::size())>
inline VecN<uint32_t, N> ca_extract_output_simd(VecN<uint64_t, N> s, bool whiten_en = true, bool single_step = false) noexcept {
    using U32 = VecN<uint32_t, N>;
    if (!whiten_en) {
        if (single_step) {
            return static_cast<U32>(s);
        }
        return compact_even_bits_simd<N>(s);
    }
    U32 e = compact_even_bits_simd<N>(s);
    U32 o = compact_even_bits_simd<N>(s >> 1);
    U32 r1 = ((o >> 27) ^ (o & U32(31u))) & U32(31u);
    U32 r2 = ((e >> 27) ^ (e & U32(31u))) & U32(31u);
    U32 a  = rotr32_simd<N>(e, r1) + o;
    return rotr32_simd<N>(a ^ (a >> 16), r2);
}

// Gather helper from constexpr std::array into std::simd::vec
template <int N, std::size_t M>
inline VecN<uint32_t, N> gather_lut(const std::array<uint32_t, M>& table, VecN<uint32_t, N> idx) noexcept {
    alignas(64) std::array<uint32_t, N> tmp{};
    for (int i = 0; i < N; ++i) {
        tmp[i] = table[static_cast<std::size_t>(idx[i])];
    }
    return VecN<uint32_t, N>(tmp);
}

// ----------------------------------------------------------------------------
// 3. Vectorized Gaussian AWGN (bit-exact to rtl/rng_dist_gaussian.sv)
// ----------------------------------------------------------------------------
template <int N = static_cast<int>(V32::size())>
inline VecN<int32_t, N> gaussian_unit_simd(VecN<uint32_t, N> u_in) noexcept {
    using U32 = VecN<uint32_t, N>;
    using I32 = VecN<int32_t, N>;

    auto sign_neg = (u_in >> 31) != U32(0u);
    U32 x32       = ((u_in & U32(0x7FFFFFFFu)) << 1) | U32(1u);
    U32 lz        = clz32_simd<N>(x32);
    U32 norm      = x32 << lz;
    U32 sub_idx   = (norm >> 27) & U32(0xFu);
    U32 frac      = (norm >> 15) & U32(0xFFFu);
    U32 lut_idx   = (lz << 4) | sub_idx;

    U32 y0 = gather_lut<N>(luts::GAUSS_Y0, lut_idx);
    U32 dy = gather_lut<N>(luts::GAUSS_DY, lut_idx);

    U32 delta = (dy * frac + U32(2048u)) >> 12;
    U32 mag   = simd::select(y0 >= delta, y0 - delta, U32(0u));
    I32 smag  = static_cast<I32>(mag);
    return simd::select(sign_neg, -smag, smag);
}

template <int N = static_cast<int>(V32::size())>
inline VecN<int32_t, N> gaussian_affine_simd(VecN<uint32_t, N> u_in, int32_t mu_q16, uint32_t sigma_q16) noexcept {
    using U32 = VecN<uint32_t, N>;
    using U64 = VecN<uint64_t, N>;
    using I64 = VecN<int64_t, N>;
    using I32 = VecN<int32_t, N>;

    auto sign_neg = (u_in >> 31) != U32(0u);
    U32 x32       = ((u_in & U32(0x7FFFFFFFu)) << 1) | U32(1u);
    U32 lz        = clz32_simd<N>(x32);
    U32 norm      = x32 << lz;
    U32 sub_idx   = (norm >> 27) & U32(0xFu);
    U32 frac      = (norm >> 15) & U32(0xFFFu);
    U32 lut_idx   = (lz << 4) | sub_idx;

    U32 y0    = gather_lut<N>(luts::GAUSS_Y0, lut_idx);
    U32 dy    = gather_lut<N>(luts::GAUSS_DY, lut_idx);
    U32 delta = (dy * frac + U32(2048u)) >> 12;
    U32 mag   = simd::select(y0 >= delta, y0 - delta, U32(0u));

    U64 mag_prod   = static_cast<U64>(mag) * U64(sigma_q16);
    U64 mag_scaled = (mag_prod + U64(32768ULL)) >> 16;
    I64 sdelta     = simd::select(static_cast<simd::mask<int64_t, N>>(sign_neg),
                                  -static_cast<I64>(mag_scaled),
                                   static_cast<I64>(mag_scaled));
    I64 sum = I64(mu_q16) + sdelta;
    sum = simd::select(sum > I64(2147483647LL),  I64(2147483647LL),  sum);
    sum = simd::select(sum < I64(-2147483648LL), I64(-2147483648LL), sum);
    return static_cast<I32>(sum);
}

// ----------------------------------------------------------------------------
// 4. Vectorized Exponential -ln(U), Laplace, Rayleigh & Cauchy
// ----------------------------------------------------------------------------
template <int N = static_cast<int>(V32::size())>
inline VecN<uint32_t, N> unit_exp_simd(VecN<uint32_t, N> u_in) noexcept {
    using U32 = VecN<uint32_t, N>;
    U32 u_safe  = simd::select(u_in == U32(0u), U32(1u), u_in);
    U32 lz      = clz32_simd<N>(u_safe);
    U32 norm    = u_safe << lz;
    U32 sub_idx = (norm >> 25) & U32(0x3Fu);
    U32 frac    = (norm >> 13) & U32(0xFFFu);

    U32 y0      = gather_lut<N>(luts::EXP_Y0, sub_idx);
    U32 dy      = gather_lut<N>(luts::EXP_DY, sub_idx);
    U32 delta   = (dy * frac + U32(2048u)) >> 12;
    U32 mant_ln = simd::select(y0 >= delta, y0 - delta, U32(0u));
    U32 oct_ln  = (lz * U32(luts::LN2_Q20) + U32(8u)) >> 4;
    return oct_ln + mant_ln;
}

template <int N = static_cast<int>(V32::size())>
inline VecN<uint32_t, N> exp_scaled_simd(VecN<uint32_t, N> u_in, uint32_t scale_q16) noexcept {
    using U32 = VecN<uint32_t, N>;
    using U64 = VecN<uint64_t, N>;
    U32 e    = unit_exp_simd<N>(u_in);
    U64 prod = (static_cast<U64>(e) * U64(scale_q16) + U64(32768ULL)) >> 16;
    prod = simd::select(prod > U64(0xFFFFFFFFULL), U64(0xFFFFFFFFULL), prod);
    return static_cast<U32>(prod);
}

template <int N = static_cast<int>(V32::size())>
inline VecN<int32_t, N> laplace_simd(VecN<uint32_t, N> u_in, int32_t mu_q16, uint32_t scale_q16) noexcept {
    using U32 = VecN<uint32_t, N>;
    using U64 = VecN<uint64_t, N>;
    using I64 = VecN<int64_t, N>;
    using I32 = VecN<int32_t, N>;

    auto sign_neg = (u_in >> 31) != U32(0u);
    U32 u_mag     = ((u_in & U32(0x7FFFFFFFu)) << 1) | U32(1u);
    U32 e         = unit_exp_simd<N>(u_mag);
    U64 mag       = (static_cast<U64>(e) * U64(scale_q16) + U64(32768ULL)) >> 16;
    I64 sdelta    = simd::select(static_cast<simd::mask<int64_t, N>>(sign_neg),
                                 -static_cast<I64>(mag),
                                  static_cast<I64>(mag));
    I64 sum = I64(mu_q16) + sdelta;
    sum = simd::select(sum > I64(2147483647LL),  I64(2147483647LL),  sum);
    sum = simd::select(sum < I64(-2147483648LL), I64(-2147483648LL), sum);
    return static_cast<I32>(sum);
}

template <int N = static_cast<int>(V32::size())>
inline VecN<uint32_t, N> rayleigh_simd(VecN<uint32_t, N> u_in, uint32_t sigma_q16) noexcept {
    using U32 = VecN<uint32_t, N>;
    using U64 = VecN<uint64_t, N>;

    U32 e_q16   = unit_exp_simd<N>(u_in);
    auto is_z   = (e_q16 == U32(0u));
    U32 x32     = simd::select(is_z, U32(1u), e_q16);
    U32 lz      = clz32_simd<N>(x32);
    U32 exp_e   = U32(31u) - lz;
    U32 parity  = exp_e & U32(1u);
    U32 k_half  = exp_e >> 1;
    U32 norm    = x32 << lz;
    U32 sub_idx = (norm >> 25) & U32(0x3Fu);
    U32 frac    = (norm >> 13) & U32(0xFFFu);
    U32 lut_idx = (parity << 6) | sub_idx;

    U32 y0   = gather_lut<N>(luts::SQRT_Y0, lut_idx);
    U32 dy   = gather_lut<N>(luts::SQRT_DY, lut_idx);
    U32 base = y0 + ((dy * frac + U32(2048u)) >> 12);

    auto sh_left = k_half >= U32(8u);
    U32 sh_l_amt = simd::select(sh_left, k_half - U32(8u), U32(0u));
    U32 sh_r_amt = simd::select(sh_left, U32(0u), U32(8u) - k_half);
    U32 shifted  = simd::select(is_z, U32(0u),
                   simd::select(sh_left, base << sh_l_amt, base >> sh_r_amt));
    U32 unit_ray = simd::select(shifted > U32(0x7FFFFu), U32(0x7FFFFu), shifted);

    U64 prod = (static_cast<U64>(unit_ray) * U64(sigma_q16) + U64(32768ULL)) >> 16;
    prod = simd::select(prod > U64(0xFFFFFFFFULL), U64(0xFFFFFFFFULL), prod);
    return static_cast<U32>(prod);
}

template <int N = static_cast<int>(V32::size())>
inline VecN<int32_t, N> cauchy_simd(VecN<uint32_t, N> u_in, int32_t x0_q16, uint32_t gamma_q16) noexcept {
    using U32 = VecN<uint32_t, N>;
    using U64 = VecN<uint64_t, N>;
    using I64 = VecN<int64_t, N>;
    using I32 = VecN<int32_t, N>;

    if (gamma_q16 == 0u) return I32(x0_q16);

    auto sign_neg = (u_in >> 31) != U32(0u);
    U32 x32       = ((u_in & U32(0x7FFFFFFFu)) << 1) | U32(1u);
    U32 lz        = clz32_simd<N>(x32);
    auto far_tail = (lz >= U32(16u));
    U32 norm      = x32 << lz;
    U32 sub_idx   = (norm >> 27) & U32(0xFu);
    U32 frac      = (norm >> 15) & U32(0xFFFu);
    U32 lut_idx   = ((lz & U32(0xFu)) << 4) | sub_idx;

    U32 y0    = gather_lut<N>(luts::CAUCHY_Y0, lut_idx);
    U32 dy    = gather_lut<N>(luts::CAUCHY_DY, lut_idx);
    U64 delta = (static_cast<U64>(dy) * static_cast<U64>(frac) + U64(2048ULL)) >> 12;
    U32 d32   = static_cast<U32>(delta);
    U32 mag   = simd::select(far_tail, U32(0x7FFFFFFFu),
                simd::select(y0 >= d32, y0 - d32, U32(0u)));

    U64 mag_scaled = (static_cast<U64>(mag) * U64(gamma_q16) + U64(32768ULL)) >> 16;
    I64 sdelta     = simd::select(static_cast<simd::mask<int64_t, N>>(sign_neg),
                                  -static_cast<I64>(mag_scaled),
                                   static_cast<I64>(mag_scaled));
    I64 sum = I64(x0_q16) + sdelta;
    sum = simd::select(sum > I64(2147483647LL),  I64(2147483647LL),  sum);
    sum = simd::select(sum < I64(-2147483648LL), I64(-2147483648LL), sum);
    return static_cast<I32>(sum);
}

template <int N = static_cast<int>(V32::size())>
inline VecN<uint32_t, N> inv_sqrt_simd(VecN<uint32_t, N> x_q16) noexcept {
    using U32 = VecN<uint32_t, N>;
    U32 x_safe  = simd::select(x_q16 == U32(0u), U32(1u), x_q16);
    U32 lz      = clz32_simd<N>(x_safe);
    U32 exp_e   = U32(31u) - lz;
    U32 parity  = exp_e & U32(1u);
    U32 k_half  = exp_e >> 1;
    U32 norm    = x_safe << lz;
    U32 sub_idx = (norm >> 25) & U32(0x3Fu);
    U32 frac    = (norm >> 13) & U32(0xFFFu);
    U32 lut_idx = (parity << 6) | sub_idx;

    U32 y0    = gather_lut<N>(luts::ISQRT_Y0, lut_idx);
    U32 dy    = gather_lut<N>(luts::ISQRT_DY, lut_idx);
    U32 delta = (dy * frac + U32(2048u)) >> 12;
    U32 base  = simd::select(y0 >= delta, y0 - delta, U32(0u));

    auto sh_left = k_half <= U32(8u);
    U32 sh_l_amt = simd::select(sh_left, U32(8u) - k_half, U32(0u));
    U32 sh_r_amt = simd::select(sh_left, U32(0u), k_half - U32(8u));
    return simd::select(sh_left, base << sh_l_amt, base >> sh_r_amt);
}

// ----------------------------------------------------------------------------
// 5. Vectorized Inline AWGN Channel Injectors (Real S16.16 & Complex I/Q)
// ----------------------------------------------------------------------------
template <int N = static_cast<int>(V32::size())>
inline VecN<uint32_t, N> awgn_real_simd(VecN<uint32_t, N> x_in, VecN<uint32_t, N> u_i,
                                        int32_t mu_q16, uint32_t sigma_q16,
                                        VecN<uint32_t, N>* sat_out = nullptr) noexcept {
    using I32 = VecN<int32_t, N>;
    using I64 = VecN<int64_t, N>;
    using U32 = VecN<uint32_t, N>;

    I32 n_i  = gaussian_affine_simd<N>(u_i, mu_q16, sigma_q16);
    I64 sum  = static_cast<I64>(static_cast<I32>(x_in)) + static_cast<I64>(n_i);
    auto hi  = sum > I64(2147483647LL);
    auto lo  = sum < I64(-2147483648LL);
    if (sat_out) {
        *sat_out = simd::select(static_cast<simd::mask<uint32_t, N>>(hi || lo), U32(1u), U32(0u));
    }
    sum = simd::select(hi, I64(2147483647LL),  sum);
    sum = simd::select(lo, I64(-2147483648LL), sum);
    return static_cast<U32>(static_cast<I32>(sum));
}

template <int N = static_cast<int>(V32::size())>
inline VecN<int32_t, N> round_q16_to_s17_simd(VecN<int32_t, N> val) noexcept {
    using I64 = VecN<int64_t, N>;
    using I32 = VecN<int32_t, N>;
    I64 v64 = static_cast<I64>(val);
    I64 adj = simd::select(v64 >= I64(0LL), v64 + I64(32768LL), v64 - I64(32768LL));
    // Matches Verilog arithmetic right shift adj[32:16]
    return static_cast<I32>(adj >> 16);
}

template <int N = static_cast<int>(V32::size())>
inline VecN<uint32_t, N> awgn_iq_simd(VecN<uint32_t, N> iq_in, VecN<uint32_t, N> u_i, VecN<uint32_t, N> u_q,
                                      int32_t mu_q16, uint32_t sigma_q16,
                                      VecN<uint32_t, N>* sat_out = nullptr) noexcept {
    using I32 = VecN<int32_t, N>;
    using U32 = VecN<uint32_t, N>;

    I32 in_i = static_cast<I32>(iq_in) >> 16;
    I32 in_q = (static_cast<I32>(iq_in) << 16) >> 16;

    I32 ni = round_q16_to_s17_simd<N>(gaussian_affine_simd<N>(u_i, mu_q16, sigma_q16));
    I32 nq = round_q16_to_s17_simd<N>(gaussian_affine_simd<N>(u_q, mu_q16, sigma_q16));

    I32 si = in_i + ni;
    I32 sq = in_q + nq;

    auto hi_i = si > I32(32767); auto lo_i = si < I32(-32768);
    auto hi_q = sq > I32(32767); auto lo_q = sq < I32(-32768);
    if (sat_out) {
        *sat_out = simd::select(static_cast<simd::mask<uint32_t, N>>(hi_i || lo_i || hi_q || lo_q), U32(1u), U32(0u));
    }
    si = simd::select(hi_i, I32(32767), simd::select(lo_i, I32(-32768), si));
    sq = simd::select(hi_q, I32(32767), simd::select(lo_q, I32(-32768), sq));

    U32 out_i = static_cast<U32>(si) & U32(0xFFFFu);
    U32 out_q = static_cast<U32>(sq) & U32(0xFFFFu);
    return (out_i << 16) | out_q;
}

// ----------------------------------------------------------------------------
// 6. Scalar Bit-True Wrappers (1-lane std::simd::vec<T, 1> -> zero code drift!)
// ----------------------------------------------------------------------------
inline uint32_t clz32_scalar(uint32_t x) noexcept { return clz32_simd<1>(VecN<uint32_t, 1>(x))[0]; }

struct Ca90150Core {
    uint64_t mask;
    uint64_t default_seed;
    int      leap_steps;
    uint64_t state;
    bool     zero_clamped = false;

    explicit Ca90150Core(uint64_t m = luts::CA64_MASK_I,
                         uint64_t def_seed = luts::CA64_SEED_I,
                         int leaps = 4) noexcept
        : mask(m), default_seed(def_seed), leap_steps(leaps), state(def_seed) {}

    void reseed(uint64_t seed, bool warmup_en = true) noexcept {
        if (seed == 0ULL) {
            state = default_seed;
            zero_clamped = true;
        } else {
            state = seed;
            zero_clamped = false;
        }
        if (warmup_en) {
            for (int i = 0; i < 18; ++i) {
                state = ca_step_leap_simd<1>(VecN<uint64_t, 1>(state), mask, leap_steps)[0];
            }
        }
    }

    uint32_t current(bool whiten_en = true, bool single_step = false) const noexcept {
        return ca_extract_output_simd<1>(VecN<uint64_t, 1>(state), whiten_en, single_step)[0];
    }

    uint32_t next(bool whiten_en = true, bool single_step = false) noexcept {
        uint32_t out = current(whiten_en, single_step);
        state = single_step
            ? ca_step_once_simd<1>(VecN<uint64_t, 1>(state), mask)[0]
            : ca_step_leap_simd<1>(VecN<uint64_t, 1>(state), mask, leap_steps)[0];
        return out;
    }
};

// ----------------------------------------------------------------------------
// 7. Full Bit-True 14-Distribution Engine (exact match to rtl/rng_dist_engine.sv)
// ----------------------------------------------------------------------------
struct DistEngineBitTrue {
    Ca90150Core ca;
    int64_t     pink_b0 = 0;
    int64_t     pink_b1 = 0;
    int64_t     pink_b2 = 0;

    void reset_pink() noexcept {
        pink_b0 = pink_b1 = pink_b2 = 0;
    }

    void configure(uint64_t seed, bool warmup_en = true) noexcept {
        ca.reseed(seed, warmup_en);
        reset_pink();
    }

    uint32_t next_sample(uint32_t dist_mode, uint32_t param_a, uint32_t param_b,
                         bool whiten_en = true, bool range_en = false, bool single_step = false) noexcept {
        switch (dist_mode) {
            case 0: { // Uniform (full U32 or exact zero-bias CLZ bitmask rejection)
                if (!range_en || param_b == 0u) {
                    return ca.next(whiten_en, single_step);
                }
                if (param_b == 1u) {
                    (void)ca.next(whiten_en, single_step);
                    return param_a;
                }
                uint32_t lz   = clz32_scalar(param_b - 1u);
                uint32_t mask = 0xFFFFFFFFu >> lz;
                while (true) {
                    uint32_t u = ca.next(whiten_en, single_step);
                    uint32_t c = u & mask;
                    if (c < param_b) return param_a + c;
                }
            }
            case 1: { // Gaussian AWGN
                uint32_t u = ca.next(whiten_en, single_step);
                return static_cast<uint32_t>(gaussian_affine_simd<1>(VecN<uint32_t, 1>(u), static_cast<int32_t>(param_a), param_b)[0]);
            }
            case 2: { // Exponential
                uint32_t u = ca.next(whiten_en, single_step);
                return exp_scaled_simd<1>(VecN<uint32_t, 1>(u), param_a)[0];
            }
            case 3: { // Bernoulli
                uint32_t u = ca.next(whiten_en, single_step);
                return (u < param_a) ? 1u : 0u;
            }
            case 4: { // Binomial(n, p)
                uint32_t n = (param_b & 0xFFu) == 0u ? 1u : (param_b & 0xFFu);
                uint32_t acc = 0u;
                for (uint32_t i = 0; i < n; ++i) {
                    if (ca.next(whiten_en, single_step) < param_a) ++acc;
                }
                return acc;
            }
            case 5: { // Poisson(lambda)
                uint32_t lam = (param_a > 0x00400000u) ? 0x00400000u : param_a;
                uint64_t sum = 0;
                uint32_t cnt = 0;
                while (true) {
                    uint32_t u = ca.next(whiten_en, single_step);
                    uint32_t e = unit_exp_simd<1>(VecN<uint32_t, 1>(u))[0];
                    if (lam == 0u || (sum + e > lam) || cnt >= 255u) return cnt;
                    sum += e;
                    ++cnt;
                }
            }
            case 6: { // Geometric(p)
                uint32_t max_k = (param_b & 0xFFFFu) == 0u ? 1023u : (param_b & 0xFFFFu);
                uint32_t cnt = 0;
                while (true) {
                    uint32_t u = ca.next(whiten_en, single_step);
                    if (u < param_a || cnt >= max_k) return cnt;
                    ++cnt;
                }
            }
            case 7: { // Laplace(mu, b)
                uint32_t u = ca.next(whiten_en, single_step);
                return static_cast<uint32_t>(laplace_simd<1>(VecN<uint32_t, 1>(u), static_cast<int32_t>(param_a), param_b)[0]);
            }
            case 8: { // Rayleigh(sigma)
                uint32_t u = ca.next(whiten_en, single_step);
                return rayleigh_simd<1>(VecN<uint32_t, 1>(u), param_a)[0];
            }
            case 9: { // Chi-Square(k)
                uint32_t k = param_a & 0xFFu;
                k = (k == 0u) ? 1u : (k > 64u ? 64u : k);
                uint64_t sum = 0;
                for (uint32_t i = 0; i < k; ++i) {
                    uint32_t u = ca.next(whiten_en, single_step);
                    int32_t  z = gaussian_unit_simd<1>(VecN<uint32_t, 1>(u))[0];
                    uint64_t za = static_cast<uint64_t>(z < 0 ? -z : z);
                    uint64_t zsq = (za * za + 32768ULL) >> 16;
                    sum += zsq;
                    if (sum > 0xFFFFFFFFULL) sum = 0xFFFFFFFFULL;
                }
                return static_cast<uint32_t>(sum);
            }
            case 10: { // Gamma / Erlang(k, theta)
                uint32_t k = param_a & 0xFFu;
                k = (k == 0u) ? 1u : (k > 64u ? 64u : k);
                uint64_t sum = 0;
                for (uint32_t i = 0; i < k; ++i) {
                    uint32_t u = ca.next(whiten_en, single_step);
                    uint32_t e = unit_exp_simd<1>(VecN<uint32_t, 1>(u))[0];
                    sum += e;
                    if (sum > 0xFFFFFFFFULL) sum = 0xFFFFFFFFULL;
                }
                uint64_t scaled = (sum * static_cast<uint64_t>(param_b) + 32768ULL) >> 16;
                return scaled > 0xFFFFFFFFULL ? 0xFFFFFFFFu : static_cast<uint32_t>(scaled);
            }
            case 11: { // Cauchy(x0, gamma)
                uint32_t u = ca.next(whiten_en, single_step);
                return static_cast<uint32_t>(cauchy_simd<1>(VecN<uint32_t, 1>(u), static_cast<int32_t>(param_a), param_b)[0]);
            }
            case 12: { // Student-t(nu)
                uint32_t nu = param_a & 0xFFu;
                nu = (nu == 0u) ? 1u : (nu > 64u ? 64u : nu);
                int32_t z_num = gaussian_unit_simd<1>(VecN<uint32_t, 1>(ca.next(whiten_en, single_step)))[0];
                uint64_t chi2 = 0;
                for (uint32_t i = 0; i < nu; ++i) {
                    int32_t z = gaussian_unit_simd<1>(VecN<uint32_t, 1>(ca.next(whiten_en, single_step)))[0];
                    uint64_t za = static_cast<uint64_t>(z < 0 ? -z : z);
                    uint64_t zsq = (za * za + 32768ULL) >> 16;
                    chi2 += zsq;
                    if (chi2 > 0xFFFFFFFFULL) chi2 = 0xFFFFFFFFULL;
                }
                uint64_t norm = (chi2 * static_cast<uint64_t>(luts::INV_K_Q16[nu]) + 32768ULL) >> 16;
                uint32_t chi2_over_nu = norm > 0xFFFFFFFFULL ? 0xFFFFFFFFu : static_cast<uint32_t>(norm);
                uint32_t isqrt = inv_sqrt_simd<1>(VecN<uint32_t, 1>(chi2_over_nu))[0];
                uint64_t za = static_cast<uint64_t>(z_num < 0 ? -z_num : z_num);
                uint64_t mag = (za * static_cast<uint64_t>(isqrt) + 32768ULL) >> 16;
                int64_t  res = (z_num < 0) ? -static_cast<int64_t>(mag) : static_cast<int64_t>(mag);
                if (res > 2147483647LL)  res = 2147483647LL;
                if (res < -2147483648LL) res = -2147483648LL;
                return static_cast<uint32_t>(static_cast<int32_t>(res));
            }
            case 13: { // Paul Kellet 3-Pole Fixed-Point IIR Pink (1/f) Noise
                uint32_t u = ca.next(whiten_en, single_step);
                int64_t  w = static_cast<int64_t>(gaussian_unit_simd<1>(VecN<uint32_t, 1>(u))[0]);
                auto trunc_s28 = [](int64_t v) noexcept -> int64_t {
                    int64_t q = v >> 16;
                    // Exact 28-bit two's-complement sign extension matching $signed(s[43:16])
                    return (q << 36) >> 36;
                };
                int64_t b0_next = trunc_s28(65382LL * pink_b0 +  6491LL * w);
                int64_t b1_next = trunc_s28(63111LL * pink_b1 + 19432LL * w);
                int64_t b2_next = trunc_s28(37356LL * pink_b2 + 68989LL * w);
                int64_t w_term  = trunc_s28(12111LL * w);
                pink_b0 = b0_next;
                pink_b1 = b1_next;
                pink_b2 = b2_next;

                int64_t raw_sum = b0_next + b1_next + b2_next + w_term;
                bool neg = raw_sum < 0;
                uint64_t abs_s    = static_cast<uint64_t>(neg ? -raw_sum : raw_sum);
                uint64_t norm_mag = (abs_s * 22173ULL) >> 16;
                uint64_t scaled   = (norm_mag * static_cast<uint64_t>(param_a) + 32768ULL) >> 16;
                int64_t  delta    = neg ? -static_cast<int64_t>(scaled) : static_cast<int64_t>(scaled);
                int64_t  final_s  = static_cast<int64_t>(static_cast<int32_t>(param_b)) + delta;
                if (final_s > 2147483647LL)  final_s = 2147483647LL;
                if (final_s < -2147483648LL) final_s = -2147483648LL;
                return static_cast<uint32_t>(static_cast<int32_t>(final_s));
            }
            default:
                return ca.next(whiten_en, single_step);
        }
    }
};

// ----------------------------------------------------------------------------
// 8. Bit-True Inline AWGN Channel Model (exact match to rtl/rng_awgn_channel.sv)
// ----------------------------------------------------------------------------
struct AwgnChannelBitTrue {
    Ca90150Core ca_i{luts::CA64_MASK_I, luts::CA64_SEED_I, 4};
    Ca90150Core ca_q{luts::CA64_MASK_Q, luts::CA64_SEED_Q, 4};
    uint32_t    beat_count = 0;
    uint32_t    sat_count  = 0;

    void configure(uint64_t seed_i, uint64_t seed_q, bool warmup_en = true) noexcept {
        ca_i.reseed(seed_i, warmup_en);
        ca_q.reseed(seed_q, warmup_en);
        beat_count = 0;
        sat_count  = 0;
    }

    // Batch-accelerated SIMD processing: advances CA-90/150 to collect 8-lane blocks,
    // then executes the Gaussian ICDF + saturating channel adder in true AVX2 std::simd!
    void process_batch(const uint32_t* in_data, uint32_t* out_data, std::size_t count,
                       bool noise_en, bool iq_mode, bool whiten_en,
                       int32_t mu_q16, uint32_t sigma_q16) noexcept {
        if (!noise_en) {
            for (std::size_t i = 0; i < count; ++i) out_data[i] = in_data[i];
            beat_count += static_cast<uint32_t>(count);
            return;
        }
        constexpr std::size_t W = V64::size();
        std::size_t idx = 0;
        alignas(64) std::array<uint32_t, W> buf_x{}, buf_ui{}, buf_uq{};
        for (; idx + W <= count; idx += W) {
            for (std::size_t lane = 0; lane < W; ++lane) {
                buf_x[lane]  = in_data[idx + lane];
                buf_ui[lane] = ca_i.next(whiten_en, false);
                buf_uq[lane] = iq_mode ? ca_q.next(whiten_en, false) : 0u;
            }
            VecN<uint32_t, static_cast<int>(W)> vx(buf_x), vui(buf_ui), vuq(buf_uq), vsat(0u);
            auto vy = iq_mode
                ? awgn_iq_simd<static_cast<int>(W)>(vx, vui, vuq, mu_q16, sigma_q16, &vsat)
                : awgn_real_simd<static_cast<int>(W)>(vx, vui, mu_q16, sigma_q16, &vsat);
            for (std::size_t lane = 0; lane < W; ++lane) {
                out_data[idx + lane] = vy[lane];
                sat_count += vsat[lane];
            }
            beat_count += static_cast<uint32_t>(W);
        }
        for (; idx < count; ++idx) {
            uint32_t ui = ca_i.next(whiten_en, false);
            uint32_t uq = iq_mode ? ca_q.next(whiten_en, false) : 0u;
            VecN<uint32_t, 1> vsat(0u);
            VecN<uint32_t, 1> vy = iq_mode
                ? awgn_iq_simd<1>(VecN<uint32_t, 1>(in_data[idx]), VecN<uint32_t, 1>(ui), VecN<uint32_t, 1>(uq), mu_q16, sigma_q16, &vsat)
                : awgn_real_simd<1>(VecN<uint32_t, 1>(in_data[idx]), VecN<uint32_t, 1>(ui), mu_q16, sigma_q16, &vsat);
            out_data[idx] = vy[0];
            sat_count += vsat[0];
            beat_count++;
        }
    }
};

// ----------------------------------------------------------------------------
// 9. Vectorized Batch Single-Cycle Distribution Generator (8-lane AVX2 std::simd)
// ----------------------------------------------------------------------------
inline void generate_simd_batch(uint32_t dist_mode, uint32_t param_a, uint32_t param_b,
                                uint64_t seed, bool whiten_en, bool range_en, bool single_step, bool warmup_en,
                                uint32_t* out_data, std::size_t count) noexcept {
    DistEngineBitTrue eng;
    eng.configure(seed, warmup_en);

    // For single-cycle stateless transforms (Gaussian, Exponential, Laplace, Rayleigh, Cauchy, Bernoulli),
    // batch 8 draws at a time directly through AVX2 std::simd::vec<uint32_t>!
    const bool simd_fast = (dist_mode == 1u || dist_mode == 2u || dist_mode == 3u
                         || dist_mode == 7u || dist_mode == 8u || dist_mode == 11u);
    if (!simd_fast) {
        for (std::size_t i = 0; i < count; ++i)
            out_data[i] = eng.next_sample(dist_mode, param_a, param_b, whiten_en, range_en, single_step);
        return;
    }

    constexpr std::size_t W = V64::size(); // Native 256-bit AVX2 width for 64-bit widening products (zero 512-bit splits)
    alignas(64) std::array<uint32_t, W> buf_u{};
    std::size_t idx = 0;
    for (; idx + W <= count; idx += W) {
        for (std::size_t lane = 0; lane < W; ++lane)
            buf_u[lane] = eng.ca.next(whiten_en, single_step);
        using U32W = VecN<uint32_t, static_cast<int>(W)>;
        U32W vu(buf_u);
        U32W vy(0u);
        switch (dist_mode) {
            case 1u:  vy = static_cast<U32W>(gaussian_affine_simd<static_cast<int>(W)>(vu, static_cast<int32_t>(param_a), param_b)); break;
            case 2u:  vy = exp_scaled_simd<static_cast<int>(W)>(vu, param_a); break;
            case 3u:  vy = simd::select(vu < U32W(param_a), U32W(1u), U32W(0u)); break;
            case 7u:  vy = static_cast<U32W>(laplace_simd<static_cast<int>(W)>(vu, static_cast<int32_t>(param_a), param_b)); break;
            case 8u:  vy = rayleigh_simd<static_cast<int>(W)>(vu, param_a); break;
            case 11u: vy = static_cast<U32W>(cauchy_simd<static_cast<int>(W)>(vu, static_cast<int32_t>(param_a), param_b)); break;
            default:  break;
        }
        for (std::size_t lane = 0; lane < W; ++lane)
            out_data[idx + lane] = vy[lane];
    }
    for (; idx < count; ++idx)
        out_data[idx] = eng.next_sample(dist_mode, param_a, param_b, whiten_en, range_en, single_step);
}

} // namespace random_verilog
