# CommonTrader

An FPGA trading platform for teaching high-frequency trading.
ECE 498A/B Capstone, Group 2026.46. Board: Alinx AX7A200B (AMD Artix-7 XC7A200T).

```text
  market simulator (sw/)                FPGA board (rtl/)
 +-----------------------+   ITCH    +----------------------------------------+
 | historical / synthetic | -------> | parse -> order book -> strategy ->     |
 | market data, matching  |  UDP over | risk checks -> order out               |
 | engine, FastAPI, UI    | <------- |   all in hardware                      |
 +-----------------------+   OUCH    +----------------------------------------+
```

The host streams market data over Ethernet; the FPGA keeps an order book,
runs a trading strategy, checks every order against risk limits and sends
orders back. Students write the strategy (`rtl/alpha_engine/`).

## Repository

| Path | Contents |
|---|---|
| `rtl/` | SystemVerilog design, one folder per block; [`rtl/README.md`](rtl/README.md): how it works, wire format, timing |
| `verif/` | testbenches and the scripts that run them ([`verif/README.md`](verif/README.md)): `verif/tb/` (benches), `verif/tb/sva/` (assertions), `verif/tb/common/` (shared test code) |
| `vivado/` | constraints and the bitstream build ([`vivado/README.md`](vivado/README.md)) |
| `setup/` | network setup scripts; [`setup/README.md`](setup/README.md): running on the board |
| `sw/` | market simulation, matching engine, FastAPI backend, React UI ([`sw/docs/`](sw/docs/README.md)) |
| `TODO.md` | known problems and planned work |
| `VERILOG_STYLE.md` | how RTL and testbench SystemVerilog is written |

## Quick start

**Simulate the hardware** (there is no RTL CI, so run this before pushing RTL
changes; any terminal, Vivado 2025.2 installed; `--sim verilator` is the fast
second simulator, see [`verif/README.md`](verif/README.md)):

```bash
python verif/run_tb.py
```

**Build the bitstream:** [`vivado/README.md`](vivado/README.md).
**Run on the board:** [`setup/README.md`](setup/README.md).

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

**Testing against the real board?** Work through
[`setup/README.md`](setup/README.md) first -- the host NIC needs a
static IP and a static ARP entry before anything reaches the board.

## Board LEDs

| LED | Pin | Meaning |
|---|---|---|
| LED1 | L13 | blinks once a second: core clock running (needs a gigabit link) |
| LED2 | M13 | kill key (KEY1, L19) held. The kill latches until reset |
| LED3 | K14 | flashes 100 ms when an order is dropped because the gateway's order queue was full |
| LED4 | K13 | TX FIFO overflowed (should never light); cleared by reset |
| core board LED | W5 | flashes 100 ms when a received frame has a bad CRC (should stay dark) |

## Working on the repo

- `main` is protected. Branch as `yourname/what-youre-doing`, open a PR, get one
  approval (and the software CI check if you touched `sw/`), merge, delete the branch.
- Keep branches small and short-lived.
- `rtl/common/ct_pkg.sv` and `rtl/top/commontrader_top.sv` are shared by
  everyone: call out changes to them in the PR.
- Don't commit Vivado project or run files (`vivado/*.xpr`, run folders,
  reports); they're gitignored.
- Stuck? Ask in the group chat before running anything with `--force` in it.

```bash
git checkout main && git pull
git checkout -b yourname/what-youre-doing
# ... work, git add, git commit ...
git push -u origin yourname/what-youre-doing      # then open the PR from the printed link
```
