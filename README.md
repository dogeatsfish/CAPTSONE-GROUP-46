# CommonTrader

FPGA-based high-frequency trading teaching platform.
ECE 498A/B Capstone — Group 2026.46
Target: AMD Artix-7 XC7A200T (Alinx AX7A200B)

## Repository Structure

| Path | Contents |
|---|---|
| `rtl/` | SystemVerilog sources, one directory per subsystem |
| `rtl/common/` | Shared interface definitions and parameters |
| `tb/` | Testbenches (mirrors `rtl/`) |
| `sim/` | Simulation harness — see [`sim/README.md`](sim/README.md) for the verification flow |
| `vivado/` | Tcl build scripts and XDC constraints |
| `sw/` | Market simulation, matching engine, FastAPI backend, React UI |
| `docs/` | Design documents and reference material |

## Important

**Do not commit Vivado project files.** The project is regenerated from the Tcl
scripts in `vivado/`. Only sources, constraints, and build scripts are tracked.

## Board Status LEDs

The four carrier-board user LEDs (BANK15, 3.3V) indicate the following system statuses:

| LED | Pin | Name | Description |
|---|---|---|---|
| **LED1** | `L13` | Heartbeat | Blinks at ~1Hz when the core clock is running and MMCM is locked. |
| **LED2** | `M13` | Kill Switch | Lights up solid when the hardware kill switch (KEY1, `L19`) is pressed. |
| **LED3** | `K14` | Order Dropped | Flashes for ~100ms whenever an order is dropped by the Pre-Trade Risk Gateway. |
| **LED4** | `K13` | TX Overflow | Latches ON if the outbound TX FIFO overflows. Cleared only by a hard reset. |

## Getting Started

```bash
git clone <repo-url>
cd commontrader
```

Run the RTL regression locally before pushing (needs Vivado xsim on `PATH`):

```bash
./sim/run_all_tb.sh
```

### Running the engine + FastAPI service

The backend runs natively: the C++ matching engine is compiled into a Python
extension module that the FastAPI service imports.

```bash
cd sw/engine && make pymodule          # builds engine_sim*.so (needs g++ + pybind11)
cd ../service/src && uvicorn app:app --port 8000
```

The API is then at `http://127.0.0.1:8000`, which is exactly what
`sw/ui/vite.config.js`'s dev-server proxy targets -- run the UI natively
(`npm run dev` in `sw/ui/`) alongside it.

Or skip doing both by hand: `sw/dev.sh` builds + starts the backend, waits
for it to actually answer, then starts the UI dev server -- with a clear
error message (and the backend's logs) if any step fails instead of a silent
hang. Stopping it (Ctrl-C) tears the backend back down too.

```bash
cd sw && ./dev.sh          # macOS, Linux, or WSL2
```

Native Windows isn't supported for the backend: `sw/engine/Makefile` only
compiles the online/hardware path off `Windows_NT`, and the engine needs
`g++`. Use WSL2 (with `networkingMode=mirrored` in `.wslconfig` if you also
want to reach the board) and run `dev.sh` from there.

**Testing against the real board?** Run `sw/dev.sh` on macOS, Linux, or WSL2
and work through [`docs/connection-test.md`](docs/connection-test.md) first --
the host NIC needs a static IP and a static ARP entry before anything reaches
the board. For the full cold-start sequence (bitstream → link → board →
software), see [`docs/board-test-checklist.md`](docs/board-test-checklist.md).

## Subsystem Owners

| Subsystem | Owner |
|---|---|
| RX MAC Core | |
| Cut-through Stream Parser | |
| Order Book Array | |
| Alpha Engine Core | |
| Pre-Trade Risk Gateway | |
| Outbound TX Generator | |
| Market Simulation | |
| Matching Engine | |
| FastAPI Backend | |
| UI | |

## Branching

- `main` is always buildable and is protected.
- Branch off `main`: `name/short-description`
- Open a PR, get one approval, merge, delete the branch.
- Keep branches short-lived.

## Branching and Pull Requests

`main` is protected — you can't push to it directly. All work goes through a branch and a pull request.

**1. Start from the latest `main`:**
```bash
git checkout main
git pull
```

**2. Make your branch:**
```bash
git checkout -b yourname/what-youre-doing
```

**3. Work, and commit as you go:**
```bash
git add .
git commit -m "What you did"
```

**4. Push:**
```bash
git push -u origin yourname/what-youre-doing
```

**5. Open the PR** — click the link the push prints, or use the banner on GitHub. Wait for the green CI check and one approval, then **Merge** and **Delete branch**.

**6. Clean up:**
```bash
git checkout main
git pull
```

### Notes
- Keep branches and PRs small and short-lived.
- `rtl/common/ct_pkg.sv` and `rtl/top/commontrader_top.sv` are shared by everyone — flag any changes to them in your PR description.
- Stuck? Ask in the group chat before running anything with `--force` in it.