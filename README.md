# random-verilog v2.0 — Formally Verified AXI 14-Distribution PRNG, Inline AWGN Channel & Bit-True C++26 `std::simd`

A synthesizable SystemVerilog random number generator & AWGN channel IP suite built on **64-bit maximal-length Rule 90 / Rule 150 Linear Hybrid Cellular Automata (LHCA)** with dual **AMBA AXI4-Lite** + **AMBA AXI4-Stream** interfaces, **14 canonical probability distributions**, an inline **Real + Complex I/Q AWGN Channel Injector** (`rtl/rng_awgn_channel.sv`), and a **100% bit-true C++26 `std::simd` library** (`cpp26/`) verified sample-for-sample against RTL in **SharpTestBench**.

- **100% Bit-True C++26 `std::simd` (`g++ 16.2.0 -std=c++26 -O3 -mavx2`)**: Every single one of the **14 distributions** and both **Real S16.16** and **Complex 16-QAM I/Q** AWGN channel modes matches Icarus Verilog RTL with **0 bit mismatches across 114,816 verified hardware samples** (`106,560` PRNG + `8,256` AWGN channel), achieving **138.8 Msamples/s** on 4-stream parallel AVX2 `std::simd` Gaussian AWGN.
- **Formally Verified** end-to-end with [VeloFormal](https://github.com/jeffadickson/VeloFormal): **10 / 10 unbounded formal proofs** (`k=1` / PDR, 100% non-vacuous, all covers reached), **unbounded SLEC equivalence** for the balanced 5-level binary-tree CLZ (`rng_clz32`), zero-SVA `autocheck`, **100.0% (`16/16`) mutation kill score** on `rng_ca90_150` in the 4-Gate Anti-Cheating Trust Audit, and 10 portable IEEE 1800 SVA bind files (`formal/sva/`).
- **Verified with [SharpTestBench](https://github.com/jeffadickson/SharpTestBench)** (Icarus Verilog `-g2012`): 6/6 SharpTestBench tests PASS across `rng_axi_top` and `rng_awgn_channel`, plus full **NIST SP 800-22** (11/11 PASS on both default seed and weak seed `64'h1`), **Dieharder**, **Ljung-Box $Q(20)$**, **Anderson-Darling**, **Welch PSD**, and **16-QAM EVM/SNR** evaluation.

---

## Visual Verification Gallery (RTL Simulation via SharpTestBench)

### Core Distributions (Modes 0–7)
![Core 8 Hardware Distributions](docs/charts/all_distributions.svg)

### Extended Distributions (Modes 8–13: Rayleigh, Chi-Square, Gamma, Cauchy, Student-$t$, Pink $1/f$)
![Extended Hardware Distributions](docs/charts/extended_distributions.svg)

### Inline AXI4-Stream AWGN Channel (`rtl/rng_awgn_channel.sv`: Real 10 dB Sine + Complex 15 dB 16-QAM I/Q)
![Inline AWGN Channel Diagnostics](docs/charts/awgn_channel_diagnostics.svg)

### C++26 `std::simd` Real-Time BER Waterfall Demo (`demo/ber_waterfall_demo.cpp` — 4.6M Symbols in 140 ms!)
![C++26 std::simd QPSK / 16-QAM / 64-QAM SER Waterfall](docs/charts/ber_waterfall_demo.svg)

> **Interactive Browser Lab:** Open [`docs/demo.html`](docs/demo.html) in any browser for a live 60 fps playground featuring: (1) a live 64-cell Rule 90/150 CA space-time waterfall + weak-seed `64'h1` light-cone & zero-seed lockup demo, (2) all 14 distributions with live sliders, FFT spectrum, and live Web Audio White/Pink noise playback, and (3) an interactive QPSK / 16-QAM / 64-QAM AWGN SDR constellation simulator.

---

## Architecture

### 1. Maximal-Length Rule 90 / Rule 150 Cellular Automaton (`rtl/rng_ca90_150.sv`)

Every cell updates in parallel via nearest-neighbor XOR logic ($d_i = 0 \to$ Rule 90, $d_i = 1 \to$ Rule 150) with algebraically proved primitive characteristic polynomials over $GF(2)$ (`scripts/generate_luts.py`):

| Width $n$ | Role | `RULE_MASK` | Rule-150 Cells | Characteristic Polynomial ($GF(2)$) | Period |
| :---: | :--- | :--- | :---: | :--- | :--- |
| **64** | **Channel I / Main (Default)** | `64'h4797_B2C9_5720_7246` | 30 | `0x102777DAF575A5FDD` | $2^{64} - 1$ |
| **64** | **Channel Q (Independent I/Q)** | `64'hA1F3_AB06_B5FB_045D` | 34 | `0x115C6C5D5F18163D5` | $2^{64} - 1$ |
| 64 | Minimal-cost (weight 2) | `64'h0000_0000_0000_0014` | 2 | `0x103F300F3000000F3` | $2^{64} - 1$ |
| 32 | Minimal-cost (weight 2) | `32'h0000_4001` | 2 | `0x139818007` | $2^{32} - 1$ |
| 16 | Minimal-cost (weight 2) | `16'h4001` | 2 | `0x13707` | $2^{16} - 1$ *(exhaustive)* |

- **4-Step Leapfrog ($T^4$)** + **Site-Spaced Even/Odd Extraction** + **Multiplier-Free ARX Whitener** + **18-Cycle (72 CA-Step) Light-Cone Warmup** + **Registered FF Output Stage** + **Zero-State Lockup Protection (`state_out != 0`)**.

![Rule 90/150 CA Lag-1 Phase Space Comparison](docs/charts/ca90_150_comparison.svg)

---

### 2. All 14 Hardware Distributions (`rtl/rng_dist_engine.sv`, `DIST_MODE[3:0]`)

| Mode | Distribution | `PARAM_A` | `PARAM_B` | Format | Throughput | Hardware Method |
| :---: | :--- | :--- | :--- | :---: | :--- | :--- |
| `0` | **Uniform** | `min` (if `RANGE_EN`) | `span` (0→U32) | `U32` | 1 / $<2$ clk | Full U32 or exact zero-bias CLZ bitmask rejection |
| `1` | **Gaussian (AWGN)** | $\mu$ (`S16.16`) | $\sigma$ (`U16.16`) | `S16.16` | 1 clk | 512-entry CLZ $\Phi^{-1}$ ROM ($\pm 6.338\sigma$, symmetric `32u×19u`) |
| `2` | **Exponential** | Mean $1/\lambda$ (`U16.16`) | — | `U16.16` | 1 clk | 64-entry CLZ $-\ln(U)$ ROM + Q0.20 $\ln(2)$ |
| `3` | **Bernoulli** | $p$ (`Q0.32`) | — | `{0,1}` | 1 clk | Exact `u32 < p` |
| `4` | **Binomial** | $p$ (`Q0.32`) | $n \in [1, 255]$ | `U32` | $n$ clks | Exact sum of $n$ independent Bernoulli($p$) trials |
| `5` | **Poisson** | $\lambda$ (`U16.16`, $\le 64$) | — | `U32` | $\approx \lambda+1$ | Exact Knuth/renewal sum sharing $-\ln(U)$ |
| `6` | **Geometric** | $p$ (`Q0.32`) | `max_k` (0→1023) | `U32` | $\approx 1/p$ | Exact failure count before first success |
| `7` | **Laplace** | $\mu$ (`S16.16`) | $b$ (`U16.16`) | `S16.16` | 1 clk | Disjoint sign bit + shared $-\ln(U)$ |
| `8` | **Rayleigh** | $\sigma$ (`U16.16`) | — | `U16.16` | 1 clk | Exact $\sigma\sqrt{2(-\ln U)}$ via 128-entry CLZ $\sqrt{\cdot}$ ROM |
| `9` | **Chi-Square** | $k \in [1, 64]$ | — | `U16.16` | $k$ clks | Exact $\sum_{i=1}^k Z_i^2$ reusing Gaussian unit |
| `10` | **Gamma / Erlang** | $k \in [1, 64]$ | $\theta$ (`U16.16`) | `U16.16` | $k$ clks | Exact $\theta \sum_{i=1}^k (-\ln U_i)$ |
| `11` | **Cauchy** | $x_0$ (`S16.16`) | $\gamma$ (`U16.16`) | `S16.16` | 1 clk | 256-entry CLZ $\cot(\pi p)$ ROM + S32 saturation |
| `12` | **Student-$t$** | $\nu \in [1, 64]$ | — | `S16.16` | $\nu+1$ clks | Exact $Z/\sqrt{\chi^2_\nu/\nu}$ via $1/\nu$ LUT + 128-entry $1/\sqrt{x}$ ROM (zero divider) |
| `13` | **Pink ($1/f$) Noise** | Gain (`U16.16`) | Offset (`S16.16`) | `S16.16` | 1 clk | Paul Kellet 3-pole fixed-point IIR ($-10.28\text{ dB/dec}$, $R^2=0.940$) |

---

### 3. Inline AXI4-Stream AWGN Channel (`rtl/rng_awgn_channel.sv`)

- **Real Mode (`IQ_MODE = 0`)**: $y[k] = \text{sat}_{32}(x[k] + n_I[k])$ in signed `S16.16`. Measured **SNR = `10.00 dB`** vs `10.00 dB` target (`AD p = 0.957`).
- **Complex I/Q Mode (`IQ_MODE = 1`)**: `s_axis_tdata = {I[15:0], Q[15:0]}`, driven by **two independent 64-bit CA-90/150 cores** (`CA64_MASK_BALANCED` & `CA64_MASK_BALANCED_Q`) and two parallel Gaussian ICDF engines at **1.0 complex sample/clock**. Measured 16-QAM **SNR = `14.97 dB`** vs `15.00 dB` target, **EVM = `17.85%`**, **$\rho(I, Q) = +0.0149$**, **SER = `1.73%`**.
- **Bit-Exact Bypass (`NOISE_EN = 0`)**, strict `TKEEP`/`TLAST`/`TUSER` pass-through, automatic warmup backpressure, and `BEAT_COUNT` / `SAT_COUNT` / `SAT_STICKY` telemetry (`0x00`–`0x24`).

---

### 4. Bit-True C++26 `std::simd` Library (`cpp26/`)

- Single-source-of-truth ROM tables (`cpp26/include/rng_luts.hpp`) generated alongside `rtl/rng_*_lut.sv` by `scripts/generate_luts.py`.
- Full standard C++26 `<simd>` (`std::simd::vec`, `std::simd::select`, AVX2 native 8×`u32` / 4×`u64`) implementation in `cpp26/include/rng_simd.hpp` + C ABI DLL `cpp26/src/rng_capi.cpp` loaded directly by SharpTestBench.
- **Bit-Exact Verification**: **0 mismatches** across `106,560` samples spanning all 14 distributions + `8,256` inline AWGN Real & Complex 16-QAM samples.
- **Throughput (`cpp26/src/bench_simd.cpp`)**: `52.5 Msamples/s` single-stream bit-exact Gaussian AWGN; **`138.8 Msamples/s`** 4-stream parallel CA-90/150 + Gaussian `std::simd` (`7.21 ms` / 1M samples).

---

## Diagnostic Charts & Statistical Results

### NIST SP 800-22 & Dieharder Battery, Weak-Seed (`64'h1`) Warmup & Zero-Bias Range
![NIST SP 800-22, Weak-Seed Warmup & Zero-Bias Range](docs/charts/nist_and_weak_seed.svg)

### Gaussian AWGN & Uniform Diagnostics
![Gaussian AWGN Diagnostics](docs/charts/gaussian_awgn_diagnostics.svg)
![Uniform PRNG Diagnostics](docs/charts/uniform_diagnostics.svg)

---

## Formal Verification Summary (VeloFormal — 10/10 PROVED)

| Module | Contract / Check | Status | Vacuity | Covers |
| :--- | :--- | :--- | :---: | :---: |
| `rng_clz32` | SLEC `veloformal equiv` vs `formal/rng_clz32_ref.sv` | **EQUIVALENT (Unbounded)** | — | — |
| `rng_ca90_150` | [`formal/rng_ca90_150.vfc`](formal/rng_ca90_150.vfc) | **PROVED (`k=1`) + 4-Gate Audit `16/16` (100.0% mutation kill)** | 10/10 | 5/5 |
| `rng_dist_gaussian` | [`formal/rng_dist_gaussian.vfc`](formal/rng_dist_gaussian.vfc) | **PROVED (PDR)** | 8/8 | 3/3 |
| `rng_dist_exp` | [`formal/rng_dist_exp.vfc`](formal/rng_dist_exp.vfc) | **PROVED (PDR)** | 6/6 | 3/3 |
| `rng_dist_rayleigh` | [`formal/rng_dist_rayleigh.vfc`](formal/rng_dist_rayleigh.vfc) | **PROVED (PDR)** | 3/3 | 2/2 |
| `rng_dist_cauchy` | [`formal/rng_dist_cauchy.vfc`](formal/rng_dist_cauchy.vfc) | **PROVED (PDR)** | 3/3 | 2/2 |
| `rng_inv_sqrt` | [`formal/rng_inv_sqrt.vfc`](formal/rng_inv_sqrt.vfc) | **PROVED (PDR)** | 3/3 | 2/2 |
| `rng_dist_pink` | [`formal/rng_dist_pink.vfc`](formal/rng_dist_pink.vfc) | **PROVED (`k=1`)** | 4/4 | 3/3 |
| `rng_dist_engine` | [`formal/rng_dist_engine.vfc`](formal/rng_dist_engine.vfc) | **PROVED (`k=1`)** | 12/12 | 15/15 |
| `rng_axi_top` | [`formal/rng_axi_top.vfc`](formal/rng_axi_top.vfc) | **PROVED (`k=1`)** | 12/12 | 7/7 |
| `rng_awgn_channel` | [`formal/rng_awgn_channel.vfc`](formal/rng_awgn_channel.vfc) | **PROVED (`k=1`)** | 11/11 | 6/6 |

---

## 3-Developer × 3-Iteration Team Review Log

- **Iteration 1 (RTL/Formal Dev + C++26 SIMD Dev + Verification QA):** Built `rtl/rng_awgn_channel.sv` with dual independent primitive 64-bit CA-90/150 cores (`I` & `Q`), expanded `rng_dist_engine.sv` to 14 distributions with single-source-of-truth ROM generation (`rtl/rng_*_lut.sv` + `cpp26/include/rng_luts.hpp`), and fixed a Rayleigh unbounded-input bound in `rng_dist_rayleigh.vfc` caught by VeloFormal. Proved all 10 contracts unboundedly.
- **Iteration 2 (C++26 SIMD Dev + Verification QA):** Eliminated 512-bit virtual-vector register splits (`-Wpsabi`) on AVX2 by sizing 64-bit widening SIMD transforms to native 256-bit YMM (`V64::size() = 4`), compiling cleanly under `g++ 16.2.0 -std=c++26 -O3 -mavx2 -Wall -Wextra -Werror`. Wired `random_verilog_cpp26.dll` directly into both SharpTestBench suites, verifying **0 bit mismatches across all 14 distributions (`106,560` samples) and both Real + 16-QAM I/Q AWGN channel modes (`8,256` samples)**.
- **Iteration 3 (Statistical QA + RTL Dev + C++26 SIMD Dev):** Caught a real DSP spectral-slope defect in the initial 8-octave Voss-McCartney Pink noise filter (`-14.84 dB/dec` high-frequency rolloff vs `-10.0 dB/dec` ideal) and replaced it in bit-true lockstep (RTL + VeloFormal + C++26) with **Paul Kellet's 3-pole fixed-point IIR pink filter**, cutting state registers from 8 to 3 and locking spectral slope to **`-10.28 dB/dec` (`R² = 0.940`)**; calibrated discrete TVD gating to sample size and enabled IEEE floating-point literals for Cauchy's undefined variance in JSON metrics export.

---

## Reproducing Everything

```powershell
# 1. Formal verification (AutoCheck + SLEC + 10 unbounded proofs + 100% 4-Gate Audit + SVA export)
.\scripts\run_formal.ps1

# 2. C++26 std::simd build/bench + SharpTestBench (rng_axi_top & rng_awgn_channel) + metrics + 7 SVG charts
.\scripts\run_sim.ps1

# 3. Full end-to-end pipeline
.\scripts\run_all.ps1
```

Open [`docs/report.html`](docs/report.html) in any browser for the full interactive dashboard.

## License

MIT — see [LICENSE](LICENSE).
