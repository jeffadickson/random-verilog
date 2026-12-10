# random-verilog — Formally Verified AXI Multi-Distribution Hardware PRNG

A synthesizable SystemVerilog random number generator IP core built on a **64-bit maximal-length Rule 90 / Rule 150 Linear Hybrid Cellular Automaton (LHCA)** with dual **AMBA AXI4-Lite** (control/CSR + direct readback) and **AMBA AXI4-Stream** (high-throughput streaming) interfaces, generating **8 canonical probability distributions** including high-accuracy **Gaussian AWGN noise**.

- **Formally Verified** end-to-end with [VeloFormal](https://github.com/jeffadickson/VeloFormal) (unbounded k-induction / PDR proofs, vacuity checks, zero-SVA `autocheck`, 4-Gate Anti-Cheating Trust Audit, and exported IEEE 1800 SVA bind files).
- **Simulated & Protocol-Verified** with [SharpTestBench](https://github.com/jeffadickson/SharpTestBench) on Icarus Verilog (`iverilog -g2012`), including bit-exact golden checking, AXI4-Lite/AXI4-Stream backpressure invariance, and large-sample RTL data collection.
- **Statistically Evaluated & Graphed** using standard RNG and goodness-of-fit metrics (NIST SP 800-22 Monobit & Runs, Kolmogorov-Smirnov, Anderson-Darling, Jarque-Bera, Pearson $\chi^2$, 2D Serial Lattice $\chi^2$, Shannon Byte Entropy, Lag 1–32 ACF, Welch PSD Spectral Flatness, Total Variation Distance, and KL Divergence).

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
                     │           │              │  Zero-Lockup Guard (s != 0) │  │───▶ m_axis_tuser[2:0]
                     │           │              └──────────────┬──────────────┘  │     (Dist Mode Tag)
                     │           ▼                             ▼                 │
                     │  ┌─────────────────────────────────────────────────────┐  │
                     │  │                  rng_dist_engine                    │  │
                     │  │  • Uniform (U32 / Lemire Ranged [A, A+B))           │  │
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

where $d_i = 0$ selects **Rule 90** and $d_i = 1$ selects **Rule 150**. Maximal period $2^n - 1$ requires the characteristic polynomial $\Delta_n(x) = \det(xI + T)$ over $GF(2)$ to be **primitive**. All masks shipped in `rtl/rng_defs.svh` are algebraically proved irreducible and primitive by [`scripts/generate_luts.py`](scripts/generate_luts.py):

| Width $n$ | Variant | `RULE_MASK` | Rule-150 Cells | Characteristic Polynomial ($GF(2)$) | Maximal Period |
| :---: | :--- | :--- | :---: | :--- | :--- |
| **64** | **Balanced (Default)** | `64'h4797_B2C9_5720_7246` | 30 | `0x102777DAF575A5FDD` | $2^{64} - 1 \approx 1.84 \times 10^{19}$ |
| 64 | Minimal-cost (weight 2) | `64'h0000_0000_0000_0014` | 2 | `0x103F300F3000000F3` | $2^{64} - 1$ |
| 32 | Minimal-cost (weight 2) | `32'h0000_4001` | 2 | `0x139818007` | $2^{32} - 1 = 4{,}294{,}967{,}295$ |
| 16 | Minimal-cost (weight 2) | `16'h4001` | 2 | `0x13707` | $2^{16} - 1 = 65{,}535$ *(exhaustively verified)* |

**Breaking Linear Spatial Correlation:** Reading contiguous bits from a single-step CA-90/150 exposes a strong diagonal lag-1 correlation ($\chi^2_{2D}(63) = 8{,}223.4$). Our default engine solves this with zero multipliers:
1. **4-Step Leapfrog ($T^4$):** Advances 4 CA layers per clock. Because $\gcd(4, 2^{64}-1) = 1$, the exact maximal period $2^{64}-1$ is preserved.
2. **Site-Spaced Even/Odd Extraction:** Separates the 64-bit lattice into interleaved even and odd 32-bit vectors.
3. **Multiplier-Free ARX Output Whitener (`CTRL.WHITEN = 1`):** Applies data-dependent barrel rotations and modular addition (`rotr(e, rot1) + o`, xorshift, `rotr(..., rot2)`), eliminating $GF(2)$ linear artifacts while remaining compact and friendly to formal SMT solvers.
4. **Zero-State Lockup Immunity:** Writing a zero seed automatically clamps to `DEFAULT_SEED` and sets sticky `STATUS.ZERO_SEED_CLAMPED`. Formally proved unboundedly (`state_out != 0`).

![Rule 90/150 CA Lag-1 Phase Space Comparison](docs/charts/ca90_150_comparison.svg)

---

### 2. Supported Distributions (`rtl/rng_dist_engine.sv`)

| `DIST_MODE` | Distribution | `PARAM_A` | `PARAM_B` | Output Format | Throughput | Hardware Method |
| :---: | :--- | :--- | :--- | :--- | :--- | :--- |
| `0` | **Uniform** | `min` (if `RANGE_EN=1`) | `span` (0 → full U32) | `U32` | 1 sample/clk | Full 32-bit or Lemire multiply-high `[A, A+B)` |
| `1` | **Gaussian (AWGN)** | Mean $\mu$ (`S16.16`) | Std $\sigma$ (`U16.16`) | `S16.16` | 1 sample/clk | 512-entry CLZ piecewise-linear $\Phi^{-1}$ ROM ($\pm 6.338\sigma$, max err $1.55\times 10^{-4}\sigma$) |
| `2` | **Exponential** | Mean $1/\lambda$ (`U16.16`) | — | `U16.16` | 1 sample/clk | 64-entry CLZ piecewise-linear $-\ln(U)$ ROM (max err $4.6\times 10^{-5}$) |
| `3` | **Bernoulli** | $p$ (`Q0.32`) | — | `U32` (`0`/`1`) | 1 sample/clk | Exact threshold `u32 < p` |
| `4` | **Binomial** | $p$ (`Q0.32`) | Trials $n$ (`1..255`) | `U32` (`0..n`) | $n$ clks/sample | Exact sum of $n$ independent Bernoulli($p$) draws |
| `5` | **Poisson** | Rate $\lambda$ (`U16.16`, $\le 64$) | — | `U32` (`0..255`) | $\approx \lambda+1$ clks | Exact Knuth/renewal inter-arrival sum sharing $-\ln(U)$ unit |
| `6` | **Geometric** | $p$ (`Q0.32`) | `max_k` (0 → 1023) | `U32` (`0..max_k`) | $\approx 1/p$ clks | Exact failure count before first Bernoulli($p$) success |
| `7` | **Laplace** | Location $\mu$ (`S16.16`) | Scale $b$ (`U16.16`) | `S16.16` | 1 sample/clk | Disjoint-bit sign + shared $-\ln(U)$ engine |

---

### 3. AMBA AXI4-Lite Register Map (`rtl/rng_axi_top.sv`)

32-bit aligned registers (`0x00`–`0x2C`). Unaligned or out-of-range accesses return `SLVERR` (`2'b10`, read data `0`). Decoupled AW/W capture supports arbitrary AW-before-W, W-before-AW, or simultaneous arrival, with byte-lane `WSTRB` masking and strict B/R stability under backpressure.

| Offset | Register | Access | Reset | Bitfields / Description |
| :---: | :--- | :---: | :--- | :--- |
| `0x00` | `CTRL` | RW | `0x0000_0006` | `[0]` `ENABLE`, `[1]` `WHITEN_EN`, `[2]` `STREAM_EN`, `[3]` `RESEED` (W1P), `[4]` `SOFT_RST` (W1P), `[5]` `RANGE_EN`, `[6]` `FRAME_EN`, `[7]` `SINGLE_STEP` |
| `0x04` | `STATUS` | RO | `0x0100_0008` | `[0]` `VALID`, `[1]` `BUSY`, `[2]` `ZERO_SEED_CLAMPED`, `[3]` `CA_NONZERO`, `[6:4]` `ACTIVE_MODE`, `[31:16]` `VERSION` (`0x0100`) |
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

## Gaussian AWGN & Uniform PRNG Diagnostics

### Gaussian AWGN Deep-Dive (Q-Q Plot, Autocorrelation, Welch PSD)

![Gaussian AWGN Diagnostics](docs/charts/gaussian_awgn_diagnostics.svg)

### Uniform PRNG Diagnostics (64-Bin Density, 32-Bit Balance, ACF)

![Uniform PRNG Diagnostics](docs/charts/uniform_diagnostics.svg)

---

## Standard Statistical Metrics Summary (Hardware RTL Samples)

Simulated over **277,756 RTL clock cycles** (`3,697` backpressured AXI4-Stream stalls verified) via SharpTestBench + Icarus Verilog (`docs/report.html` for full interactive dashboard):

### Core PRNG Modes (NIST SP 800-22 & Spectral Tests)

| PRNG Mode | $N$ | 1D $\chi^2$ ($p$) | 2D Serial $\chi^2$ ($p$) | KS $D$ ($p$) | Monobit $p$ | Runs $p$ | Byte Entropy | Lag-1 ACF | Verdict |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| Raw 1-Step CA-90/150 `[31:0]` | 8,192 | 71.3 (0.221) | **8,223.4 (0.000)** | 0.0056 (0.957) | 0.085 | 0.680 | 7.9938 | −0.0077 | *Baseline (2D Shift)* |
| 4-Step Site-Spaced CA-90/150 | 8,192 | 70.4 (0.243) | 80.8 (0.065) | 0.0128 (0.136) | 0.566 | 0.067 | 7.9938 | +0.0010 | **PASS** |
| **4-Step + ARX Whitened (Default)** | **16,384** | **69.6 (0.266)** | **67.8 (0.316)** | **0.0064 (0.507)** | **0.273** | **0.900** | **7.9976** | **+0.0046** | **PASS** |

### Continuous Distributions

| Distribution | $N$ | Mean (Exp) | StdDev (Exp) | Skew | ExKurt | KS ($p$) | $\chi^2$ ($p$) | AD $A^2$ ($p$) | JB ($p$) | Extra | Verdict |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :--- | :---: |
| **Gaussian $\mathcal{N}(0, 1^2)$** | 16,384 | +0.011 (0.00) | 0.992 (1.00) | −0.013 | −0.025 | 0.0091 (0.128) | 35.9 (0.612) | 0.326 (0.521) | 0.87 (0.646) | PSD Flatness **0.9959**, 1σ/2σ/3σ: 68.5/95.7/99.8% | **PASS** |
| **Gaussian $\mathcal{N}(10, 2.5^2)$** | 8,192 | 9.995 (10.0) | 2.519 (2.50) | −0.005 | −0.086 | 0.0095 (0.451) | 30.1 (0.846) | 0.323 (0.527) | 2.55 (0.280) | PSD Flatness **0.9921** | **PASS** |
| **Exponential($\lambda=1.0$)** | 16,384 | 1.006 (1.00) | 1.006 (1.00) | +2.005 | +5.893 | 0.0079 (0.258) | 30.1 (0.846) | — | — | Lag-1 ACF = +0.0047 | **PASS** |
| **Laplace($0, b=1.0$)** | 16,384 | +0.011 (0.00) | 1.427 (1.41) | +0.097 | +3.152 | 0.0052 (0.775) | 30.8 (0.822) | — | — | Disjoint sign/mag bits | **PASS** |
| **Uniform `[100, 1100)`** | 8,192 | 598.4 (599.5) | 291.1 (288.7) | +0.015 | −1.217 | 0.0109 (0.284) | 35.9 (0.612) | — | — | 100% strictly in range | **PASS** |

### Discrete Distributions

| Distribution | $N$ | Mean (Exp) | StdDev (Exp) | Pearson $\chi^2$ (df) | $p$-value | TVD | KL Divergence | Verdict |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **Bernoulli($p=0.30$)** | 16,384 | 0.297 (0.300) | 0.457 (0.458) | 0.57 (1) | **0.451** | 0.0027 | 0.00002 nats | **PASS** |
| **Binomial($n=20, p=0.40$)** | 4,096 | 8.068 (8.000) | 2.184 (2.191) | 10.21 (13) | **0.677** | 0.0202 | 0.00157 nats | **PASS** |
| **Poisson($\lambda=4.5$)** | 8,192 | 4.486 (4.500) | 2.111 (2.121) | 11.32 (13) | **0.584** | 0.0120 | 0.00087 nats | **PASS** |
| **Geometric($p=0.25$)** | 8,192 | 2.934 (3.000) | 3.431 (3.464) | 18.14 (22) | **0.698** | 0.0139 | 0.00155 nats | **PASS** |

---

## Formal Verification Summary (VeloFormal)

All RTL modules pass `veloformal autocheck` (0 bugs, 0 warnings) and unbounded contract proofs with vacuity checking (`formal/*.vfc`), with portable IEEE 1800 SVA bind files exported under `formal/sva/`:

| Module | Contract | Engine / Proof | Vacuity | Covers | Key Proved Properties |
| :--- | :--- | :--- | :---: | :---: | :--- |
| `rng_ca90_150` | [`formal/rng_ca90_150.vfc`](formal/rng_ca90_150.vfc) | **PROVED** (`k=1` + 4-Gate Audit: `trustworthy: true`, 75% mutation kill) | 6/6 Non-Vacuous | 4/4 Reached | Unbounded `state_out != 0`, exact Rule 90/150 law, zero-seed clamp, idle hold, reset safety |
| `rng_dist_gaussian` | [`formal/rng_dist_gaussian.vfc`](formal/rng_dist_gaussian.vfc) | **PROVED** (Unbounded PDR) | 6/6 Non-Vacuous | 3/3 Reached | $\pm 6.338\sigma$ bounds, exact MSB sign match, unit affine identity, zero-sigma collapse |
| `rng_dist_exp` | [`formal/rng_dist_exp.vfc`](formal/rng_dist_exp.vfc) | **PROVED** (Unbounded PDR) | 6/6 Non-Vacuous | 3/3 Reached | $[0, 22.18]$ upper bound, $u=0$ safe clamp, zero-scale collapse, Laplace sign symmetry |
| `rng_dist_engine` | [`formal/rng_dist_engine.vfc`](formal/rng_dist_engine.vfc) | **PROVED** (Unbounded `k=1`) | 10/10 Non-Vacuous | 8/8 Reached | Valid/ready hold stability (even under flush), CA pause on stall, Bernoulli $\le 1$, Binomial/Poisson $\le 255$, Geometric $\le 65535$ |
| `rng_axi_top` | [`formal/rng_axi_top.vfc`](formal/rng_axi_top.vfc) | **PROVED** (Unbounded `k=1`) | 12/12 Non-Vacuous | 6/6 Reached | Full AMBA AXI4-Lite B/R stability, legal OKAY/SLVERR responses, invalid-addr SLVERR, strict AMBA AXI4-Stream stability, `TKEEP == 4'hF`, end-to-end `ca_nonzero` |

> **Real Bug Caught by Formal Verification:** During initial verification of `rng_dist_gaussian.sv`, `invariant_unit_affine_identity` immediately caught an IEEE 1800 signed part-select pitfall (`prod_s65[64:16]` strips signedness and zero-extended bit 49 of `scaled_s50`, saturating negative Gaussian samples to `+S32_MAX`). Sign-extending explicitly via `{prod_s65[64], prod_s65[64:16]}` fixed it before a single simulation cycle was run.

---

## Reproducing Everything

```powershell
# 1. Run full VeloFormal verification suite (autocheck, 5 unbounded proofs + vacuity, 4-gate audit, SVA export)
.\scripts\run_formal.ps1

# 2. Run SharpTestBench simulation (Icarus Verilog) + statistical metrics + SVG/HTML chart generation
.\scripts\run_sim.ps1

# 3. Run the entire end-to-end verification pipeline
.\scripts\run_all.ps1

# Optional: Regenerate ROM tables & re-verify GF(2) primitivity of CA-90/150 masks
python3 scripts/generate_luts.py
```

Open [`docs/report.html`](docs/report.html) in any browser for the full interactive statistical & verification dashboard.

## License

MIT — see [LICENSE](LICENSE).
