# Board Setup: from bitstream to trades

How to cable the board to your computer, configure the computer so packets
reach it, and check that the board trades. For the full software stack (UI,
backend) against the board, continue with
[`sw/docs/testing/system-testing.md`](../sw/docs/testing/system-testing.md) §2.

## How the link works

```text
   your computer (192.168.0.2)                      AX7A200B board (192.168.0.1)
  +----------------------------+     Ethernet      +---------------------------+
  | sw/engine  make run        | ---- ITCH -----> | parse -> order book ->    |
  |   (market data, UDP 50001) |    (1 Gb/s only)  |  strategy -> risk check   |
  |                            | <--- OUCH ------  |  (orders, UDP 50001)      |
  +----------------------------+                   +---------------------------+
```

The board is not a normal network device. It has **no ARP, no ping, no TCP**:

| Because… | …you must |
|---|---|
| it never answers ARP, so your OS doesn't know its MAC | add a **static ARP (neighbour) entry** for 192.168.0.1 |
| it sends every order to one fixed MAC (`DST_MAC`) | make sure that MAC is **your** network card's (step 0) |
| its only clock comes from the Ethernet PHY | use a **gigabit** link; at 100 Mb/s nothing runs |
| it never replies to ping | use the activity LED and `tcpdump` instead |

Addresses (fixed in the RTL, see [`rtl/README.md`](../rtl/README.md#wire-format)):

| | IP | MAC | UDP port |
|---|---|---|---|
| Board | 192.168.0.1 | `00:0a:35:01:02:03` | sends from 50000, listens on 50001 |
| Your computer | 192.168.0.2 | must equal `DST_MAC` | 50001 |

---

## Step 0: one-time setup

**Bitstream.** Build it ([`vivado/README.md`](../vivado/README.md)) or use the
checked-in `vivado/bitstream/commontrader_top.bit`. Program it with Vivado
Hardware Manager → Program Device. After programming, **LED1 blinks once a
second**; if it doesn't, the link isn't at 1 Gb/s or the PHY isn't up.

**`DST_MAC`.** The default (`8C:51:09:20:8A:75`) is the shared Realtek USB
dongle. If you use that dongle, skip this. Otherwise either rebuild with
`DST_MAC` set to your card's MAC (a `commontrader_top` parameter), or spoof
your card's MAC (Windows: [below](#windows-spoofing-the-mac)).

**Windows only: WSL2 in mirrored mode.** The engine's online mode doesn't build
on native Windows, and WSL's default (NAT) networking can't see the board.

1. Windows 11 22H2 or later (`CurrentBuild` ≥ 22621 in
   `Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'`;
   ignore `ProductName`, it often says Windows 10).
2. Admin PowerShell: `wsl --install -d Ubuntu-24.04`, reboot, then
   `wsl --update` (needs WSL ≥ 2.0).
3. Put this in `C:\Users\<you>\.wslconfig`, then run `wsl --shutdown`:

   ```ini
   [wsl2]
   networkingMode=mirrored
   ```

4. Check: `wsl -d Ubuntu-24.04 -- wslinfo --networking-mode` prints `mirrored`.
5. In WSL: `sudo apt update && sudo apt install -y build-essential tcpdump`.
6. Allow the board's orders through the Windows firewall (admin PowerShell):

   ```powershell
   New-NetFirewallRule -DisplayName "FPGA OUCH inbound" -Direction Inbound -Protocol UDP -LocalPort 50001 -Action Allow
   ```

> **WSL traps.** `wsl` without `-d` uses the *default* distro (the one marked `*`
> in `wsl --list --verbose`), which may not be Ubuntu-24.04: pass `-d` or run
> `wsl --set-default Ubuntu-24.04`. The first `wsl` command after boot can take
> over a minute.

---

## Step 1: configure the host link (every session)

Redo this after every cable unplug, adapter replug or reboot: the OS forgets the
static IP and ARP entry.

**Find the right network card.** It's the one that goes down when you unplug
the board cable, and it must show **1 Gbps**.

| OS | List cards | Run |
|---|---|---|
| macOS | `ifconfig` (USB adapters are usually `en5`, `en6`) | `sudo ./setup/net_setup.sh en5` |
| Linux | `ip -br link` | `sudo ./setup/net_setup.sh <iface>` |
| Windows + WSL | admin PowerShell: `Get-NetAdapter` (ignore anything *Virtual*, *Hyper-V*, *TAP*) | 1. admin PowerShell: `.\setup\net_setup.ps1 -InterfaceAlias "Ethernet 3"`<br>2. then in WSL: `sudo ./setup/net_setup.sh` |

Both scripts give your card 192.168.0.2/24 and add the static ARP entry for the
board. On WSL, `net_setup.sh` only adds the Linux-side ARP entry (Windows owns
the address), on whichever interface holds 192.168.0.2. **Don't skip it**:
without it Linux never sends anything and the test looks like a board fault.

> PowerShell: `-InterfaceAlias` is one word. `-Interface Alias "Ethernet 3"`
> gives a confusing `Invalid parameter IPv4Address` error.

**Check host state.** Everything here must be present:

```bash
# macOS
ifconfig en5 | grep -E 'inet |status|media'   # inet 192.168.0.2, status: active, 1000baseT
arp -n 192.168.0.1                             # 0:a:35:1:2:3, permanent
# Linux / WSL
ip -br addr                                    # your iface UP with 192.168.0.2/24
ip neigh show 192.168.0.1                      # lladdr 00:0a:35:01:02:03 PERMANENT
```

```powershell
# Windows
Get-NetAdapter -Name "Ethernet 3" | Select Name, Status, LinkSpeed, MacAddress
Get-NetNeighbor -InterfaceAlias "Ethernet 3" -IPAddress 192.168.0.1   # Permanent
```

## Step 2: check that frames reach the board

```bash
cd sw/engine
make flash              # sends a few ITCH packets a second; Ctrl-C to stop
```

Watch the board's Ethernet activity LED. It should flash with each printed line.
If it doesn't, the problem is the cable, the PHY or the host not transmitting
(usually the ARP entry): redo step 1. Details:
[`system-testing.md`](../sw/docs/testing/system-testing.md#2-hardware-in-the-loop).

The red user LED on the small core board must stay dark. It flashes when a
frame arrives with a bad CRC: see [Ethernet pin timing](#ethernet-pin-timing).

## Step 3: send market data, see orders come back

Two terminals:

```bash
# A: watch frames from the board (use your interface: en5, eth2, ...)
sudo tcpdump -i eth2 -e -n ether src 00:0a:35:01:02:03

# B: stream the market data at the board in real time (from sw/engine)
make run SCALE=1.0 ITCH_ADDR=192.168.0.1
```

Success: UDP frames in terminal A, and at the end of terminal B a non-zero

```text
Total trades:      <N>
```

The online run has no local strategy by default, so every trade came from the
board. `SCALE=0` sends as fast as possible; `FILE=<mbo.bin>` picks a dataset.

## Step 4: the full stack

`cd sw && ./dev.sh`, then in the UI: Mode → Online, Target → Real Board, Run.
See [`system-testing.md`](../sw/docs/testing/system-testing.md#2-hardware-in-the-loop).
The backend must run natively (macOS, Linux or WSL2 mirrored), never in a
container or NAT'd VM.

---

## Troubleshooting

Start from the left: each column assumes the one before it works.

```text
LED1 blinking? --no--> link not 1 Gb/s, PHY down, or bitstream not loaded
     | yes
activity LED flashes on `make flash`? --no--> host not sending: step 1 (IP, ARP entry)
     | yes
tcpdump shows board frames? --no--> board drops the input, or strategy didn't trade
     | yes
Total trades > 0? --no--> frames go to the wrong MAC (DST_MAC) or firewall blocks 50001
```

| Symptom | Cause | Fix |
|---|---|---|
| LED1 not blinking | link at 100 Mb/s, or no bitstream | gigabit cable and port; reprogram |
| `make flash` lines print, LED doesn't flash | no IP or ARP entry on the right card | step 1, check host state |
| `packet N FAILED to send` | no route / ARP entry | step 1 |
| tcpdump shows board frames, zero trades | `DST_MAC` ≠ your card's MAC, or firewall | step 0; Windows firewall rule |
| worked, then cable bumped, now silent | link flap | wait for LED1, redo step 1; if LED1 stays off, press RESET (F15), then reflash |
| core board LED flashes during traffic | received frames have bad CRCs | [Ethernet pin timing](#ethernet-pin-timing), receive |
| core board LED dark, host sees CRC errors or no board frames | frames from the board arrive damaged | [Ethernet pin timing](#ethernet-pin-timing), transmit |
| WSL: single `eth0` on `172.x` | still NAT mode | step 0, `.wslconfig`, `wsl --shutdown` |
| WSL: silent after reboot | WSL ARP entry doesn't persist | rerun `sudo ./setup/net_setup.sh` |
| browser on 192.168.0.1 hangs | the board doesn't speak HTTP | expected |

**After a cable unplug** the board should recover by itself: a watchdog on the
200 MHz board clock resets the chip and restarts the clock once the link is
back at 1 Gb/s (a few ms). Your OS still forgets the IP and ARP entry, so redo
step 1. Board recovery is tested in simulation only so far.

**Which MAC is the loaded bitstream sending to?** Read the destination MAC in
the `tcpdump -e` output. That's authoritative; the RTL source may not match
what's loaded.

### Ethernet pin timing

The timing between the FPGA and the Ethernet chip has been checked on paper
and in timing analysis, never on a board ([TODO.md](../TODO.md), "RGMII timing
margin"). The first board run is the test. A flash of the core board LED
while the cable is being plugged in doesn't count.

**Receive: the core board LED flashes during traffic.** Frames arrive with
bad CRCs, so the board samples the data pins at the wrong moment.

1. Rebuild with a different `RX_IDELAY_TAPS` (a parameter of
   `commontrader_top.sv`, default 11, about 78 ps per step). Timing analysis
   passes for 6 to 16. Try 8 and 14 first.
2. Find the lowest and highest value where the LED stays dark under
   `make flash`, and use the middle.
3. If no value is clean, the tap is not the problem: suspect the chip's
   receive delay setting (strap `RXDLY`).

**Transmit: the LED is dark but the host gets CRC errors, or no frames from
the board at all.** Check the host's receive error counters (Linux:
`ethtool -S <interface>`). The board sends clock and data on the same edges
and relies on the Ethernet chip delaying the clock by 2 ns (strap `TXDLY`).
The board manual says that is on; nobody has checked. If it is off, the fix
is in the RTL (send the transmit clock a quarter period late), not on the
bench: tell the hardware team.

### Windows: spoofing the MAC

Instead of rebuilding with your MAC, make your card use `DST_MAC`. Do it in
Windows, not WSL (Windows owns the card in mirrored mode):

```powershell
Set-NetAdapterAdvancedProperty -Name "Ethernet 3" -RegistryKeyword NetworkAddress -RegistryValue "8C5109208A75"
Restart-NetAdapter -Name "Ethernet 3"
.\setup\net_setup.ps1 -InterfaceAlias "Ethernet 3"    # the restart wipes the IP and ARP entry
```

Undo with `-RegistryValue ""` and another restart. Only do this on a
point-to-point cable: two cards with one MAC on a shared network break both.
