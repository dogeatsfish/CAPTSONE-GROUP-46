# System Testing

End-to-end testing of the whole stack: FPGA, engine, backend service, and
browser UI. This page is about testing the pieces **together**. For the engine
on its own see [engine-testing.md](engine-testing.md); for how the engine is
built internally see [engine-architecture.md](../design/engine-architecture.md).

---

## The stack

```mermaid
flowchart LR
    subgraph Browser
        UI["React UI<br/>:5173 (Vite dev server)"]
    end
    subgraph Host
        API["FastAPI service<br/>:8000"]
        ENG["engine_sim*.so<br/>C++ engine via pybind11"]
        DB[("SQLite<br/>run history")]
    end
    FPGA["FPGA board<br/>192.168.0.1"]

    UI -- "HTTP + SSE<br/>(Vite proxies /simulate, /datasets, /runs, /compile)" --> API
    API -- "import engine_sim" --> ENG
    API --> DB
    ENG -- "ITCH market data<br/>UDP :50001" --> FPGA
    FPGA -- "OUCH orders<br/>UDP :50001" --> ENG
```

Four layers, four places a failure can come from. Test them bottom-up — a
browser-level symptom is almost never a browser-level bug.

| Layer    | Test it with                                                                          | Doc                                                   |
| -------- | ------------------------------------------------------------------------------------- | ----------------------------------------------------- |
| Engine   | `make test` (C++), `make test-python` (`sw/service/tests/`)                           | [engine-testing.md](engine-testing.md)                |
| Backend  | `curl` against `:8000`                                                                | below                                                 |
| Frontend | the browser, against a known-good backend                                             | below                                                 |
| Hardware | `make flash` (LED check), then `make run SCALE=1.0 ITCH_ADDR=192.168.0.1` + `tcpdump` | below + [`setup/README.md`](../../../setup/README.md) |

---

## Where things live

```
sw/
  engine/       the C++ engine
    shared/       types everyone shares (common.h, feed.h, telemetry.h)
    exchange/     the order book: matching, depth, queue position
    simcore/      what makes it simulated: scheduler, latency, accounts
    participants/ the Participant interface; agents/ holds the bots
    strategy/     the player's strategy (src/ fixed, templates/ editable)
    runner/       OfflineSimulation and OnlineSimulation
    network/      ITCH/OUCH wire protocol and the socket layer
    bindings/     the pybind11 wrapper -> engine_sim*.so
    tools/        CLI programs: online_run, link_flash, bench_scheduler
    tests/src/    C++ unit tests
  service/      the FastAPI backend
    src/        app.py, routes, managers
    include/    request/response models, metrics
    config/     config.py -- all paths resolve from here
    tests/      Python tests, including the engine_sim binding tests
  ui/           the React dashboard
  data_pipeline/data/   the committed .bin market-data books
```

## 1. Software-only full stack

No board involved. This is the common case and the one to get working first.

### One command

```bash
cd sw && ./dev.sh
```

That creates `sw/service/.venv`, installs the API dependencies, builds
`engine_sim`, verifies the venv can import it, starts uvicorn, waits for it to
answer, then starts the UI dev server. Ctrl-C stops both.

Backend only — if you run the UI yourself, or don't have Node installed:

```bash
./dev.sh --no-ui
```

**Platform:** macOS, Linux, or WSL2. Native Windows is not supported (the
script needs `g++` and `make`, and the engine's online path only compiles off
`Windows_NT`). Windows users should work in WSL2.

### By hand

If something in `dev.sh` fails, the same steps individually:

```bash
# 1. Build the engine's Python module
cd sw/engine && make pymodule

# 2. Set up and start the API  (the venv path matters: dev.sh expects
#    sw/service/.venv)
cd ../service && python3 -m venv .venv
.venv/bin/pip install -r requirements.txt
cd src && ../.venv/bin/uvicorn app:app --reload

# 3. Start the UI (second terminal)
cd sw/ui && npm install && npm run dev
```

### Verifying the backend without the browser

```bash
curl -sf http://127.0.0.1:8000/                 # health
curl -sf http://127.0.0.1:8000/datasets         # lists .bin files in data_pipeline/data
curl -sf -X POST http://127.0.0.1:8000/simulate \
     -H 'content-type: application/json' \
     -d '{"data_file": "synthetic_mbo_stream.bin", "trade_limit": 5, "pnl_limit": 5}'
curl -sf "http://127.0.0.1:8000/runs?limit=1"   # the run above must have been logged
```

If `/simulate` returns trades and a PnL curve, the engine, the bindings and the
service are all fine. Anything wrong after this point is the UI or the proxy.

### Verifying the UI

Open `http://localhost:5173`. The Vite dev server proxies `/simulate`,
`/datasets`, `/compile` and `/runs` to port 8000 (`sw/ui/vite.config.js`), so
no CORS setup is needed — both just have to be running.

Three routed pages:

| Page                        | What it exercises                                                                           |
| --------------------------- | ------------------------------------------------------------------------------------------- |
| **Online Simulation** (`/`) | the whole offline and loopback-online path                                                  |
| **Strategy Compiler**       | `/compile/software` — compiles the user's `on_market_update` to a native binary and runs it |
| **Alpha Engine Compiler**   | `/compile` — out-of-context Vivado synthesis. Needs Vivado on `PATH`; will fail without it  |

On the Online Simulation page:

1. **Mode = Offline** → POSTs `/simulate`, blocks, renders when the run
   finishes. Expect a populated order blotter and PnL curve.
2. **Mode = Online, target loopback** → opens `/simulate/online/stream` (SSE)
   and updates live. The Top of Book card ticks every simulated second; the
   rest renders from the terminal `complete` event.

> Loopback online runs **do** produce trades — the service sets
> `enable_local_strategy = True` for them (`stream_manager.py`), because no
> board is attached to send orders. A _hardware_-target run deliberately leaves
> it off, so every trade you see there came from the real board.

---

## 2. Hardware in the loop

Everything above still applies; the board replaces the local strategy as the
source of orders.

**Before anything else**, work through the cold-start sequence in
[`setup/README.md`](../../../setup/README.md): build and
program the bitstream, set up the host link, and confirm the physical link.
Do not skip the `make flash` step — if the board's activity LED doesn't blink,
the problem is cabling, PHY or host TX, and no amount of software debugging
will find it.

The one thing worth repeating here, because it causes silent failures:

> **The backend must run natively, not in a container or a NAT'd VM.** Either
> one puts the service on its own virtual network, where its UDP traffic never
> reaches the host's physical NIC and the board's replies never arrive. It
> looks like it "works" on loopback — the service talking to itself — and then
> receives nothing from real hardware. `dev.sh` runs natively for exactly this
> reason. On WSL2 you also need `networkingMode=mirrored` in `.wslconfig`.

### Is anything reaching the board at all?

The narrowest possible check, before any replay: send packets and watch the
board's green receive LED.

```bash
cd sw/engine
make flash                      # 5 packets/sec at 192.168.0.1, Ctrl-C to stop
make flash FLASH_RATE=1         # one per second, easy to count against the LED
make flash FLASH_COUNT=10       # exactly ten, then stop
```

Each line it prints is one real ITCH Add Order put on the wire. **Verification
is your eyes** — the board has no ARP, ICMP or TCP, so it never acknowledges
anything and no tool can confirm delivery for you. That is also why this isn't
in CI.

| What you see                               | What it means                                                                                                                                                                                                                          |
| ------------------------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| LED flashes in time with the printed lines | frames are reaching the board; anything still broken is inside the FPGA                                                                                                                                                                |
| lines print, LED does nothing              | the host isn't transmitting, or that LED is FPGA-driven and the parser is rejecting the frames. Re-check step 1 of [`setup/README.md`](../../../setup/README.md): an `inet` address on the board's subnet **and** the static ARP entry |
| `packet N FAILED to send`                  | the host couldn't put it on the wire at all — almost always the missing ARP entry or no route                                                                                                                                          |

Sanity-check the tool itself against loopback first if you like:
`make flash FLASH_ADDR=127.0.0.1 FLASH_COUNT=3`.

### Engine ↔ board, without the UI

The narrowest hardware test. Before every run:

1. Press RESET (F15) on the board and wait for LED1 to blink. RESET empties the order book
   and the positions, and after a link drop nothing trades until you press it.
2. Set up the host link again, with the command for your OS in step 1 of
   [`setup/README.md`](../../../setup/README.md). RESET restarts the Ethernet link, and the
   OS can then forget the address and the ARP entry.

Then use two terminals:

```bash
# Terminal A — watch for frames the board sends (use your interface)
sudo tcpdump -i en5 -e -n ether src 00:0a:35:01:02:03

# Terminal B — stream market data at the board, in real time
cd sw/engine && make run SCALE=1.0 ITCH_ADDR=192.168.0.1
```

OUCH frames appearing in Terminal A is the only real proof the board received,
parsed and acted on the data. A final summary with a non-zero trade count means
the engine matched those orders.

### Full stack against the board

1. Press RESET (F15) on the board and wait for LED1 to blink, before every run.
2. Set up the host link again, with the command for your OS in step 1 of
   [`setup/README.md`](../../../setup/README.md).
3. `cd sw && ./dev.sh`.
4. In the UI: **Mode = Online**, target **Real Board**, run.

Trades appearing in the blotter means the whole chain worked: UI → service →
engine → ITCH over the wire → FPGA → OUCH back → matched → streamed to the
browser.

---

## 3. Narrowing a failure

Work inward from the symptom.

| Symptom                                                          | Most likely layer       | Next step                                                                                                                                                                                          |
| ---------------------------------------------------------------- | ----------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `ImportError: Could not import the compiled 'engine_sim' module` | engine build            | `make pymodule` in `sw/engine`; check `pybind11` is installed for the `python3` on `PATH`                                                                                                          |
| `engine_sim` built but the venv can't import it                  | Python version mismatch | delete `sw/service/.venv` and re-run `dev.sh` — the module is built against whatever `python3` resolves to                                                                                         |
| `ModuleNotFoundError: fastapi`                                   | API deps                | use `.venv/bin/pip`, not the system `pip`                                                                                                                                                          |
| Dataset list empty in the UI                                     | data files              | confirm `.bin` files exist in `sw/data_pipeline/data`; `/datasets` lists exactly what's there                                                                                                      |
| UI shows "Simulation failed: …"                                  | backend or engine       | read the API terminal — the real traceback is there                                                                                                                                                |
| `Address already in use` on 8000 or 5173                         | host                    | stop the other process, or move the port and update `API_TARGET` in `vite.config.js`                                                                                                               |
| Offline run works, loopback online shows no trades               | service config          | check `enable_local_strategy` is being set for loopback targets                                                                                                                                    |
| Hardware run completes with **zero trades**                      | board or link           | If LED2 is lit, trading is off: press RESET and start again. Otherwise the board isn't sending OUCH, so go back to `tcpdump` + the activity LED; see [`setup/README.md`](../../../setup/README.md) |
| `tcpdump` shows nothing from the board, LED blinks               | FPGA internals          | bitstream loaded? Put an ILA on the RGMII RX or `rx_mac_core`'s outputs; a rising `rx_bad_frame_count` (the red core board LED flashes) points at the RGMII RX clock-delay issue                   |
| `/compile` (Alpha Engine) fails                                  | Vivado                  | not installed or not on `PATH` — expected outside a Vivado machine                                                                                                                                 |

Two traps worth knowing:

- **You cannot `ping` the board to test connectivity.** It has no ARP, no ICMP
  and no TCP. 100% packet loss is the correct result; you're watching the
  activity LED, not the ping output.
- **`tcpdump` taps before the wire.** Seeing packets leave proves the kernel
  queued them, not that they reached the board. Only board-return traffic or
  the activity LED confirms delivery.

---

## 4. What CI covers

`.github/workflows/software-ci.yml`, on every PR touching `sw/`:

| Job                         | Covers                                                                                                                                                                                |
| --------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Engine** (ubuntu + macOS) | builds the CLI and the Python module, runs all C++ unit tests, the Python binding tests, an offline simulation, a loopback `online_run`, and the hardware's profit tool (ubuntu only) |
| **API**                     | builds the module, starts the service, exercises `/`, `/datasets`, `/simulate` and `/runs`                                                                                            |
| **UI**                      | `npm ci && npm run build`                                                                                                                                                             |

CI does **not** cover the hardware path, the SSE streaming path, the Vivado
endpoint, or the browser itself. Those are manual, and this page is how you do
them.
