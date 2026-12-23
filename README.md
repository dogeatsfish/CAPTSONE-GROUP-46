# CommonTrader

CommonTrader is an FPGA trading platform for teaching high-frequency trading. A host computer streams market data over Ethernet. The FPGA keeps an order book, runs a trading strategy, checks every order against risk limits and sends orders back. Students write the strategy (`rtl/alpha_engine/`).

It is the ECE 498A/B capstone of Group 2026.46. The board is an Alinx AX7A200B (AMD Artix-7 XC7A200T).

```text
  market simulator (sw/)                FPGA board (rtl/)
 +-----------------------+   ITCH    +----------------------------------------+
 | historical / synthetic | -------> | parse -> order book -> strategy ->     |
 | market data, matching  |  UDP over | risk checks -> order out               |
 | engine, FastAPI, UI    | <------- |   all in hardware                      |
 +-----------------------+   OUCH    +----------------------------------------+
```

## Repository

Each folder has a README that explains it.

| Path               | Contents                                                                                                                                         |
| ------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------ |
| `rtl/`             | the SystemVerilog design, one folder per block. [`rtl/README.md`](rtl/README.md) covers how it works, the wire format, keys and LEDs, and timing |
| `verif/`           | the testbenches and the scripts that run them ([`verif/README.md`](verif/README.md))                                                             |
| `vivado/`          | the constraints and the bitstream build ([`vivado/README.md`](vivado/README.md))                                                                 |
| `setup/`           | network setup scripts. [`setup/README.md`](setup/README.md) covers running on the board                                                          |
| `sw/`              | market simulation, matching engine, FastAPI backend, React UI ([`sw/docs/`](sw/docs/README.md))                                                  |
| `TODO.md`          | known problems and planned work, each with an owner                                                                                              |
| `VERILOG_STYLE.md` | how RTL and testbench SystemVerilog is written                                                                                                   |

## Quick start

Simulate the hardware after every change to `rtl/` or `verif/`. The script runs in any terminal.

```bash
python verif/run_tb.py --sim verilator   # about 3 minutes once built (up to 9 the first time), needs Verilator (setup in verif/README.md)
python verif/run_tb.py -j 4              # on xsim, two benches also with the real Xilinx primitives, about 14 minutes, needs Vivado 2025.2
```

GitHub runs the Verilator suite on every pull request that touches `rtl/` or `verif/`. What to run before a push is in [`verif/README.md`](verif/README.md).

To build the bitstream, follow [`vivado/README.md`](vivado/README.md). To run on the board, follow [`setup/README.md`](setup/README.md).

### Running the software

The backend runs natively. The C++ matching engine is compiled into a Python extension module, and the FastAPI service imports it.

```bash
cd sw/engine && make pymodule          # builds engine_sim*.so (needs g++ and pybind11)
cd ../service/src && uvicorn app:app --port 8000
```

The API is then at `http://127.0.0.1:8000`. The dev-server proxy in `sw/ui/vite.config.js` points at that address, so run the UI natively next to it with `npm run dev` in `sw/ui/`.

`sw/dev.sh` does both steps for you. It builds and starts the backend, waits until the backend answers, then starts the UI dev server. If a step fails, it prints an error and the backend's logs. Ctrl-C stops the backend too.

```bash
cd sw && ./dev.sh          # macOS, Linux, or WSL2
```

The backend does not run on native Windows. `sw/engine/Makefile` leaves the online and hardware path out on `Windows_NT`, and the engine needs `g++`. Use WSL2 and run `dev.sh` there. To reach the board from WSL2, also set `networkingMode=mirrored` in `.wslconfig`.

Before you test against the real board, work through [`setup/README.md`](setup/README.md). The host's network card needs a static IP and a static ARP entry before anything reaches the board.

## Working on the repo

- `main` is protected. Branch as `yourname/what-youre-doing`, open a pull request, get one approval, merge, then delete the branch. If you touched `sw/`, the software CI check must pass too.
- Keep branches small and short-lived.
- `rtl/common/ct_pkg.sv` and `rtl/top/commontrader_top.sv` are shared by everyone. Call out changes to them in the pull request.
- Don't commit Vivado project or run files (`vivado/*.xpr`, run folders, reports). They're gitignored.
- If you're stuck, ask in the group chat before you run anything with `--force` in it.

```bash
git checkout main && git pull
git checkout -b yourname/what-youre-doing
# ... work, git add, git commit ...
git push -u origin yourname/what-youre-doing      # then open the PR from the printed link
```
