# random-verilog — Formally Verified AXI Multi-Distribution Hardware PRNG

A synthesizable SystemVerilog random number generator IP core built on a **64-bit maximal-length Rule 90 / Rule 150 Linear Hybrid Cellular Automaton (LHCA)** with dual **AMBA AXI4-Lite** (control/CSR + direct readback) and **AMBA AXI4-Stream** (high-throughput streaming) interfaces, generating **8 canonical probability distributions** including high-accuracy **Gaussian AWGN noise**.

- **Formally Verified** end-to-end with [VeloFormal](https://github.com/jeffadickson/VeloFormal): 5 unbounded proofs (`k=1` / PDR, 48/48 non-vacuous invariants, 27/27 covers), **unbounded SLEC equivalence** for the 5-level binary-tree CLZ (`rng_clz32`), zero-SVA `autocheck`, **100.0% (16/16) mutation kill score** on `rng_ca90_150` in the 4-Gate Anti-Cheating Trust Audit, and exported IEEE 1800 SVA bind files.
- **Simulated & Protocol-Verified** with [SharpTestBench](https://github.com/jeffadickson/SharpTestBench) on Icarus Verilog (`iverilog -g2012`), including bit-exact golden checking, AXI4-Lite/AXI4-Stream backpressure invariance, adversarial edge cases, weak-seed (`64'h1`) light-cone warmup verification, and large-sample RTL data collection (`297,450` RTL clock cycles, `3,738` backpressured AXI4-Stream stalls).
- **Statistically Evaluated & Graphed** using **NIST SP 800-22** (Monobit, Block Frequency, Runs, Longest Run, Cumulative Sums Fwd/Bwd, Approximate Entropy `ApEn(2)`), **Dieharder / Lattice** (2D & 3D Serial $\chi^2$, Marsaglia Birthday Spacings), **Time-Series / Spectral** (Ljung-Box $Q(20)$, Lag 1–32 ACF, Welch PSD Flatness), and goodness-of-fit tests (KS, Anderson-Darling, Jarque-Bera, Pearson $\chi^2$, TVD, KL Divergence).

---

## Distribution Overview (RTL Hardware Simulation via SharpTestBench)

![All 8 Hardware Distributions](docs/charts/all_distributions.svg)

---

## Architecture

```
                     ┌───────────────────────────────────────────────────────────┐
  AMBA AXI4-Lite     │                      rng_axi_top                          │    AMBA AXI4-Stream
  s_axil_aw/w/b ────▶│  ┌─────────────────┐     ┌─────────────────────────────┐  │───▶ m_axis_tdata[31:0]
  s_axil_ar/r   ◀───▶│  │  AXI4-Lite CSR  │────▶│  rng_ca90_150 (64-bit LHCA) │  │───▶ m_axis_tkeep[3:0]
  (Control, Seed,    │  │  & Poll Bridge  │     │  Period = 2^64 - 1          │  │───▶ m_axis_tvalid / tready
   Params, Status)   │  └────────┬────────┘     │  4-Step Leapfrog + ARX Mix  │  │───▶ m_axis_tlast (Framing)
                     │           │              │  18-Cyc Light-Cone Warmup   │  │───▶ m_axis_tuser[2:0]
                     │           │              │  Registered FF Output Stage │  │     (Dist Mode Tag)
                     │           ▼              └──────────────┬──────────────┘  │
                     │  ┌──────────────────────────────────────▼──────────────┐  │
                     │  │                  rng_dist_engine                    │  │
                     │  │  • Uniform (U32 / Zero-Bias CLZ Bitmask Rejection)  │  │
                     │  │  • Gaussian AWGN (512-entry CLZ ICDF ROM, S16.16)   │  │
                     │  │  • Exponential / Laplace (64-entry -ln(U) ROM)      │  │
                     │  │  • Bernoulli(p) / Binomial(n,p)                     │  │
                     │  │  • Poisson(λ) (Knuth Renewal) / Geometric(p)        │  │
                     │  └──────────────────────────┬──────────────────────────┘  │
                     │                             ▼                             │
                     │                [ Registered AXI-Stream Slice ]            │
                     └───────────────────────────────────────────────────────────┘
```

### 1. Maximal-Length Rule 90 / Rule 150 Cellular Automaton (`rtl/rng_ca90_150.sv`)

A 1-D null-boundary Linear Hybrid Cellular Automaton updates every cell in parallel using only nearest-neighbor XOR logic:

$$s_i(t+1) = s_{i-1}(t) \oplus \bigl(d_i \cdot s_i(t)\bigr) \oplus s_{i+1}(t)$$

where $d_i = 0$ selects **Rule 90** and $d_i = 1$ selects **Rule 150**. All masks shipped in `rtl/rng_defs.svh` are algebraically proved irreducible and primitive over $GF(2)$ by [`scripts/generate_luts.py`](scripts/generate_luts.py):

| Width $n$ | Variant | `RULE_MASK` | Rule-150 Cells | Characteristic Polynomial ($GF(2)$) | Maximal Period |
| :---: | :--- | :--- | :---: | :--- | :--- |
| **64** | **Balanced (Default)** | `64'h4797_B2C9_5720_7246` | 30 | `0x102777DAF575A5FDD` | $2^{64} - 1 \approx 1.84 \times 10^{19}$ |
| 64 | Minimal-cost (weight 2) | `64'h0000_0000_0000_0014` | 2 | `0x103F300F3000000F3` | $2^{64} - 1$ |
| 32 | Minimal-cost (weight 2) | `32'h0000_4001` | 2 | `0x139818007` | $2^{32} - 1 = 4{,}294{,}967{,}295$ |
| 16 | Minimal-cost (weight 2) | `16'h4001` | 2 | `0x13707` | $2^{16} - 1 = 65{,}535$ *(exhaustively verified)* |

**Hardware PRNG Enhancements:**
1. **4-Step Leapfrog ($T^4$):** Advances 4 CA layers per clock ($\gcd(4, 2^{64}-1) = 1$, preserving exact maximal period $2^{64}-1$) while breaking adjacent-cell lag-1 spatial shift patterns.
2. **Site-Spaced Even/Odd Extraction + Multiplier-Free ARX Whitener (`CTRL.WHITEN = 1`):** Eliminates $GF(2)$ linear artifacts without consuming any DSP multipliers.
3. **Automatic 18-Cycle (72 CA-Step) Light-Cone Warmup (`CTRL.WARMUP_EN = 1`):** On reseed, steps the 64-bit lattice across its entire 64-cell causal light cone before asserting `ca_ready`, eliminating cold-start bias even from sparse 1-bit seeds such as `64'h0000_0000_0000_0001`.
4. **Registered Output Pipeline (`rand32_q`) + Balanced Tree CLZ (`rtl/rng_clz32.sv`):** Breaks the critical path cleanly between the CA/ARX stage and the distribution CLZ/ROM/DSP stage with zero latency penalty.
5. **Zero-State Lockup Immunity:** Writing a zero seed automatically clamps to `DEFAULT_SEED` and sets sticky `STATUS.ZERO_SEED_CLAMPED` (formally proved unboundedly: `state_out != 0`).

![Rule 90/150 CA Lag-1 Phase Space Comparison](docs/charts/ca90_150_comparison.svg)

---

### 2. Supported Distributions (`rtl/rng_dist_engine.sv`)

| `DIST_MODE` | Distribution | `PARAM_A` | `PARAM_B` | Output Format | Throughput | Hardware Method |
| :---: | :--- | :--- | :--- | :--- | :--- | :--- |
| `0` | **Uniform** | `min` (if `RANGE_EN=1`) | `span` (0 → full U32) | `U32` | 1 clk (full) / $<2$ clks (ranged) | Full U32 or **exact zero-bias CLZ bitmask rejection** (`u & mask < span`, zero multiplier!) |
| `1` | **Gaussian (AWGN)** | Mean $\mu$ (`S16.16`) | Std $\sigma$ (`U16.16`) | `S16.16` | 1 sample/clk | 512-entry CLZ piecewise-linear $\Phi^{-1}$ ROM ($\pm 6.338\sigma$, symmetric unsigned `32u×19u` scaling + round-to-nearest) |
| `2` | **Exponential** | Mean $1/\lambda$ (`U16.16`) | — | `U16.16` | 1 sample/clk | 64-entry CLZ piecewise-linear $-\ln(U)$ ROM with Q0.20 $\ln(2)$ constant + rounding |
| `3` | **Bernoulli** | $p$ (`Q0.32`) | — | `U32` (`0`/`1`) | 1 sample/clk | Exact threshold `u32 < p` |
| `4` | **Binomial** | $p$ (`Q0.32`) | Trials $n$ (`1..255`) | `U32` (`0..n`) | $n$ clks/sample | Exact sum of $n$ independent Bernoulli($p$) draws |
| `5` | **Poisson** | Rate $\lambda$ (`U16.16`, $\le 64$) | — | `U32` (`0..255`) | $\approx \lambda+1$ clks | Exact Knuth/renewal inter-arrival sum sharing $-\ln(U)$ unit |
| `6` | **Geometric** | $p$ (`Q0.32`) | `max_k` (0 → 1023) | `U32` (`0..max_k`) | $\approx 1/p$ clks | Exact failure count before first Bernoulli($p$) success |
| `7` | **Laplace** | Location $\mu$ (`S16.16`) | Scale $b$ (`U16.16`) | `S16.16` | 1 sample/clk | Disjoint-bit sign + shared $-\ln(U)$ engine with symmetric rounding |

---

### 3. AMBA AXI4-Lite Register Map (`rtl/rng_axi_top.sv`)

32-bit aligned registers (`0x00`–`0x2C`). Pure flip-flop-driven `AWREADY`/`WREADY`/`ARREADY` (zero combinational async-reset paths), decoupled AW/W capture, `WSTRB` byte-lane masking, strict B/R hold stability under backpressure, and `SLVERR` (`2'b10`, read data `0`) on unaligned or out-of-range accesses.

| Offset | Register | Access | Reset | Bitfields / Description |
| :---: | :--- | :---: | :--- | :--- |
| `0x00` | `CTRL` | RW | `0x0000_0106` | `[0]` `ENABLE`, `[1]` `WHITEN_EN`, `[2]` `STREAM_EN`, `[3]` `RESEED` (W1P), `[4]` `SOFT_RST` (W1P), `[5]` `RANGE_EN`, `[6]` `FRAME_EN`, `[7]` `SINGLE_STEP`, `[8]` `WARMUP_EN` |
| `0x04` | `STATUS` | RO | `0x0100_0008` | `[0]` `VALID`, `[1]` `BUSY`, `[2]` `ZERO_SEED_CLAMPED`, `[3]` `CA_NONZERO`, `[6:4]` `ACTIVE_MODE`, `[7]` `WARMUP_BUSY`, `[31:16]` `VERSION` (`0x0100`) |
| `0x08` | `DIST_MODE` | RW | `0x0000_0000` | `[2:0]` Distribution mode (`0..7`) |
| `0x0C` | `SEED_LO` | RW | `0xDEAD_BEEF` | Lower 32 bits of 64-bit CA-90/150 seed |
| `0x10` | `SEED_HI` | RW | `0xCAFE_BABE` | Upper 32 bits of 64-bit CA-90/150 seed |
| `0x14` | `PARAM_A` | RW | `0x0000_0000` | Primary distribution parameter ($\mu$, $1/\lambda$, $p$, $\lambda$, or uniform min) |
| `0x18` | `PARAM_B` | RW | `0x0001_0000` | Secondary parameter ($\sigma$, $n$, $b$, `max_k`, or uniform span) |
| `0x1C` | `FRAME_LEN` | RW | `0x0000_0100` | AXI4-Stream beats per `m_axis_tlast` packet (when `FRAME_EN=1`) |
| `0x20` | `SAMPLE_DATA` | RO | `0x0000_0000` | Direct sample readback (pops/advances generator when `STREAM_EN=0`) |
| `0x24` | `RAW_CA_LO` | RO | `0xDEAD_BEEF` | Live CA-90/150 state `[31:0]` |
| `0x28` | `RAW_CA_HI` | RO | `0xCAFE_BABE` | Live CA-90/150 state `[63:32]` |
| `0x2C` | `SAMPLE_COUNT` | RO | `0x0000_0000` | Total samples emitted counter |

---

## Diagnostic Charts & Statistical Evaluation

### NIST SP 800-22 & Dieharder Battery, Weak-Seed (`64'h1`) Warmup & Zero-Bias Range

![NIST SP 800-22, Weak-Seed Warmup & Zero-Bias Range](docs/charts/nist_and_weak_seed.svg)

### Gaussian AWGN Deep-Dive (Q-Q Plot, Autocorrelation, Welch PSD)

![Gaussian AWGN Diagnostics](docs/charts/gaussian_awgn_diagnostics.svg)

### Uniform PRNG Diagnostics (64-Bin Density, 32-Bit Balance, ACF)

![Uniform PRNG Diagnostics](docs/charts/uniform_diagnostics.svg)

---

## Standard Statistical Metrics Summary (Hardware RTL Samples)

Simulated over **297,450 RTL clock cycles** (`3,738` backpressured AXI4-Stream stalls verified) via SharpTestBench + Icarus Verilog (open [`docs/report.html`](docs/report.html) for the full dashboard):

### NIST SP 800-22, Dieharder & Ljung-Box White-Noise Battery

| Seed Profile | Monobit $p$ | BlockFreq $p$ | Runs $p$ | LongestRun $p$ | CusumFwd $p$ | CusumBwd $p$ | ApEn(2) $p$ | 2D Serial $p$ | 3D Serial $p$ | Birthday $p$ | Ljung-Box $Q(20)$ $p$ | Verdict |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **Default Seed (Warmed)** | 0.274 | 0.980 | 0.891 | 0.884 | 0.368 | 0.350 | 0.791 | 0.314 | 0.207 | 0.545 | 0.848 | **11/11 PASS** |
| **Weak Seed `64'h1` (18-cyc Warmup)** | 0.467 | 0.150 | 0.217 | 0.928 | 0.737 | 0.647 | 0.090 | 0.234 | 0.369 | 0.465 | 0.826 | **11/11 PASS** |

### Continuous Distributions

| Distribution | $N$ | Mean (Exp) | StdDev (Exp) | Skew | ExKurt | KS ($p$) | $\chi^2$ ($p$) | AD $A^2$ ($p$) | JB ($p$) | Ljung-Box $p$ | Verdict |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **Gaussian $\mathcal{N}(0, 1^2)$** | 16,384 | +0.011 (0.00) | 0.991 (1.00) | −0.012 | −0.024 | 0.0092 (0.124) | 35.8 (0.618) | 0.323 (0.527) | 0.79 (0.673) | **0.882** | **PASS** |
| **Gaussian $\mathcal{N}(10, 2.5^2)$** | 8,192 | 9.996 (10.0) | 2.518 (2.50) | −0.005 | −0.084 | 0.0096 (0.435) | 30.9 (0.818) | 0.330 (0.515) | 2.43 (0.296) | **0.595** | **PASS** |
| **Exponential($\lambda=1.0$)** | 16,384 | 1.007 (1.00) | 1.006 (1.00) | +2.004 | +5.891 | 0.0081 (0.236) | 30.2 (0.843) | — | — | — | **PASS** |
| **Laplace($0, b=1.0$)** | 16,384 | +0.010 (0.00) | 1.426 (1.41) | +0.095 | +3.153 | 0.0054 (0.723) | 31.2 (0.807) | — | — | — | **PASS** |
| **Uniform `[100, 1100)`** | 8,192 | 599.7 (599.5) | 286.2 (288.7) | −0.001 | −1.183 | 0.0099 (0.396) | 37.3 (0.548) | — | — | — | **PASS** |

### Discrete Distributions

| Distribution | $N$ | Mean (Exp) | StdDev (Exp) | Pearson $\chi^2$ (df) | $p$-value | TVD | KL Divergence | Verdict |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **Zero-Bias Uniform `[0, 3)`** | 8,192 | 1.004 (1.000) | 0.813 (0.816) | 1.18 (2) | **0.555** | 0.0050 | 0.00007 nats | **PASS** |
| **Bernoulli($p=0.30$)** | 16,384 | 0.297 (0.300) | 0.457 (0.458) | 0.57 (1) | **0.451** | 0.0027 | 0.00002 nats | **PASS** |
| **Binomial($n=20, p=0.40$)** | 4,096 | 8.068 (8.000) | 2.169 (2.191) | 16.36 (13) | **0.230** | 0.0186 | 0.00235 nats | **PASS** |
| **Poisson($\lambda=4.5$)** | 8,192 | 4.486 (4.500) | 2.111 (2.121) | 11.36 (13) | **0.580** | 0.0119 | 0.00087 nats | **PASS** |
| **Geometric($p=0.25$)** | 8,192 | 2.934 (3.000) | 3.431 (3.464) | 18.13 (22) | **0.698** | 0.0139 | 0.00155 nats | **PASS** |

---

## Formal Verification Summary (VeloFormal)

| Module | Contract / Check | Proof Status | Vacuity | Covers | Highlights |
| :--- | :--- | :--- | :---: | :---: | :--- |
| `rng_clz32` | SLEC `veloformal equiv` vs `rng_clz32_ref.sv` | **EQUIVALENT** (Unbounded) | — | — | 5-level binary-tree CLZ proved bit-exact across all $2^{32}$ inputs |
| `rng_ca90_150` | [`formal/rng_ca90_150.vfc`](formal/rng_ca90_150.vfc) | **PROVED** (`k=1`) + **4-Gate Audit: `16/16` (100.0% mutation kill)** | 10/10 Non-Vacuous | 5/5 Reached | Unbounded `state_out != 0`, exact Rule 90/150 & $T^4$ laws, zero-seed clamp, 18-cycle warmup monotonicity |
| `rng_dist_gaussian` | [`formal/rng_dist_gaussian.vfc`](formal/rng_dist_gaussian.vfc) | **PROVED** (Unbounded PDR) | 8/8 Non-Vacuous | 3/3 Reached | $\pm 6.338\sigma$ bounds, exact MSB sign & zero-mean odd symmetry, unit affine identity, zero-sigma collapse |
| `rng_dist_exp` | [`formal/rng_dist_exp.vfc`](formal/rng_dist_exp.vfc) | **PROVED** (Unbounded PDR) | 6/6 Non-Vacuous | 3/3 Reached | $[0, 1453636]$ Q5.16 bound, $u=0$ safe clamp, zero-scale collapse, Laplace sign symmetry |
| `rng_dist_engine` | [`formal/rng_dist_engine.vfc`](formal/rng_dist_engine.vfc) | **PROVED** (Unbounded `k=1`) | 12/12 Non-Vacuous | 9/9 Reached | Handshake hold stability, legal FSM states, `ST_UNIF_REJ` `span >= 2`, Bernoulli/Binomial/Poisson/Geometric bounds |
| `rng_axi_top` | [`formal/rng_axi_top.vfc`](formal/rng_axi_top.vfc) | **PROVED** (Unbounded `k=1`) | 12/12 Non-Vacuous | 7/7 Reached | Full AMBA AXI4-Lite & AXI4-Stream stability, registered READY, `SLVERR`, `TKEEP=4'hF`, end-to-end `ca_nonzero` |

---

## 5-Iteration Statistician + Verilog Developer Review Log

1. **Iteration 1 — Zero-Bias Fixed-Point Rounding & Exact Ranged Uniform:** Replaced signed arithmetic-shift truncation in `rng_dist_gaussian.sv` with symmetric unsigned `32u×19u` magnitude scaling + round-half-up (zero mean bias + smaller DSP); upgraded Exponential/Poisson `ln(2)` from Q0.16 to Q0.20 (`726817`) with rounding (cutting far-tail error from 2.90 LSB to 1.15 LSB); replaced multiply-high ranged Uniform with **exact zero-bias CLZ bitmask rejection** (`u & mask < span`), eliminating both modulo bias and an entire 32×32 DSP multiplier.
2. **Iteration 2 — 1-D CA Light-Cone Diffusion Warmup & Async-Reset Timing Hygiene:** Identified that sparse seeds like `64'h1` take 64 CA steps to saturate the upper 32 cells of a 1-D CA; added automatic 18-cycle (72 CA-step) warmup (`CTRL.WARMUP_EN`, `STATUS.WARMUP_BUSY`); eliminated combinational async `aresetn` gating on AXI4-Lite READY outputs via `rst_released_q`.
3. **Iteration 3 — FPGA Timing Closure & SLEC Equivalence:** Replaced 3 duplicated 32-deep behavioral CLZ loops with a shared 5-level binary-tree `rng_clz32.sv` proved **bit-exact equivalent via VeloFormal SLEC**; added a registered output pipeline (`rand32_q`, `sign_q`) to `rng_ca90_150.sv` cutting the CA/ARX-to-ROM/DSP critical path with zero added latency.
4. **Iteration 4 — Industrial Statistical Battery & Adversarial SharpTestBench Suite:** Added full NIST SP 800-22 (Block Frequency, Longest Run, Cusum Fwd/Bwd, `ApEn(2)`), 3D Serial Lattice $\chi^2$, Marsaglia Birthday Spacings, and Ljung-Box $Q(20)$ white-noise tests (`11/11 PASS` for both default seed and weak seed `64'h1`), plus `Test03_AdversarialEdgeCasesAndWeakSeedWarmup` and `docs/charts/nist_and_weak_seed.svg`.
5. **Iteration 5 — Formal Hardening to 100.0% Mutation Kill:** Tightened all `.vfc` contracts (`ST_UNIF_REJ` progress invariant, Gaussian zero-mean odd symmetry, `T^4(1) == 0x11` leapfrog anchor), driving `rng_ca90_150` 4-Gate Trust Audit to **16/16 mutants killed (100.0%)** with all 48 invariants proved unboundedly and non-vacuous.

---

## Reproducing Everything

```powershell
# 1. Run full VeloFormal verification suite (autocheck, SLEC, 5 unbounded proofs + vacuity, 4-gate audit, SVA export)
.\scripts\run_formal.ps1

# 2. Run SharpTestBench simulation (Icarus Verilog) + NIST/Dieharder/distribution metrics + 5 SVG charts + HTML report
.\scripts\run_sim.ps1

# 3. Run the entire end-to-end verification pipeline
.\scripts\run_all.ps1
```

## License

MIT — see [LICENSE](LICENSE).
