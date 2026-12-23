# Board setup

This guide takes you from a bitstream to trades. You cable the board to your computer, configure the computer so packets reach the board, and check that the board trades. To run the full software stack (UI and backend) against the board, continue with section 2 of [`sw/docs/testing/system-testing.md`](../sw/docs/testing/system-testing.md).

## How the link works

```text
   your computer (192.168.0.2)                      AX7A200B board (192.168.0.1)
  +----------------------------+     Ethernet      +---------------------------+
  | sw/engine  make run        | ---- ITCH -----> | parse -> order book ->    |
  |   (market data, UDP 50001) |    (1 Gb/s only)  |  strategy -> risk check   |
  |                            | <--- OUCH ------  |  (orders, UDP 50001)      |
  +----------------------------+                   +---------------------------+
```

The board is not a normal network device. It has no ARP, no ping and no TCP. This table lists what that means for you.

| Because                                               | You must                                           |
| ----------------------------------------------------- | -------------------------------------------------- |
| it never answers ARP, so your OS doesn't know its MAC | add a static ARP (neighbour) entry for 192.168.0.1 |
| it sends every order to one fixed MAC (`DST_MAC`)     | make sure that MAC is your network card's (step 0) |
| its only clock comes from the Ethernet PHY            | use a gigabit link. At 100 Mb/s nothing runs       |
| it never replies to ping                              | use the activity LED and `tcpdump` instead         |

The addresses are fixed in the RTL ([`rtl/README.md`](../rtl/README.md#wire-format)).

|               | IP          | MAC                  | UDP port                           |
| ------------- | ----------- | -------------------- | ---------------------------------- |
| Board         | 192.168.0.1 | `00:0a:35:01:02:03`  | sends from 50000, listens on 50001 |
| Your computer | 192.168.0.2 | must equal `DST_MAC` | 50001                              |

## Step 0: one-time setup

Do these once per computer.

### Bitstream

Build the bitstream ([`vivado/README.md`](../vivado/README.md)) or use the checked-in `vivado/bitstream/commontrader_top.bit`. Program it with Vivado's Hardware Manager (Program Device). After programming, LED1 blinks once a second. If it doesn't, the link isn't at 1 Gb/s or the PHY isn't up.

### `DST_MAC`

The board sends every order to `DST_MAC`. The default (`8C:51:09:20:8A:75`) is the shared Realtek USB dongle, so with that dongle you can skip this. Otherwise rebuild with `DST_MAC` set to your card's MAC (a `commontrader_top` parameter), or make your card use the default MAC ([Windows: spoofing the MAC](#windows-spoofing-the-mac)).

### Windows: WSL2 in mirrored mode

The engine's online mode doesn't build on native Windows, and WSL's default (NAT) networking can't see the board. So on Windows you run it in WSL2 with mirrored networking.

1. Check that you have Windows 11 22H2 or later. `CurrentBuild` must be 22621 or higher in `Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'`. Ignore `ProductName`, which often says Windows 10.
2. In an admin PowerShell, run `wsl --install -d Ubuntu-24.04`, reboot, then run `wsl --update`. You need WSL 2.0 or later.
3. Put this in `C:\Users\<you>\.wslconfig`, then run `wsl --shutdown`:

   ```ini
   [wsl2]
   networkingMode=mirrored
   ```

4. Check that `wsl -d Ubuntu-24.04 -- wslinfo --networking-mode` prints `mirrored`.
5. In WSL, run `sudo apt update && sudo apt install -y build-essential tcpdump`.
6. Allow the board's orders through the Windows firewall, in an admin PowerShell:

   ```powershell
   New-NetFirewallRule -DisplayName "FPGA OUCH inbound" -Direction Inbound -Protocol UDP -LocalPort 50001 -RemoteAddress 192.168.0.1 -Action Allow
   ```

   `-RemoteAddress` limits the rule to the board, so nobody else on your network can send orders to the engine.

`wsl` without `-d` uses the default distro, the one marked `*` in `wsl --list --verbose`. That may not be Ubuntu-24.04, so pass `-d` or run `wsl --set-default Ubuntu-24.04`. The first `wsl` command after a boot can take over a minute.

## Step 1: configure the host link (every session)

Redo this step after every cable unplug, adapter replug or reboot, because the OS forgets the static IP and the ARP entry.

First find the right network card. It's the one that goes down when you unplug the board cable, and it must show 1 Gbps.

| OS            | List cards                                                                   | Run                                                                                                              |
| ------------- | ---------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------- |
| macOS         | `ifconfig` (USB adapters are usually `en5`, `en6`)                           | `sudo ./setup/net_setup.sh en5`                                                                                  |
| Linux         | `ip -br link`                                                                | `sudo ./setup/net_setup.sh <iface>`                                                                              |
| Windows + WSL | admin PowerShell: `Get-NetAdapter` (ignore anything Virtual, Hyper-V or TAP) | admin PowerShell: `.\setup\net_setup.ps1 -InterfaceAlias "Ethernet 3"`, then in WSL: `sudo ./setup/net_setup.sh` |

Both scripts give your card 192.168.0.2/24 and add the static ARP entry for the board. On WSL, Windows owns the address, so `net_setup.sh` only adds the Linux-side ARP entry, on whichever interface holds 192.168.0.2. Don't skip it. Without it Linux never sends anything, and the test looks like a board fault.

In PowerShell, `-InterfaceAlias` is one word. `-Interface Alias "Ethernet 3"` gives a confusing `Invalid parameter IPv4Address` error.

Then check the host state. Everything in the comments must be present.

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

Watch the board's Ethernet activity LED. It should flash with each printed line. If it doesn't, the problem is the cable, the PHY or the host not transmitting, which is usually the ARP entry. Redo step 1. The details are in [`system-testing.md`](../sw/docs/testing/system-testing.md#2-hardware-in-the-loop).

The red user LED on the small core board must stay dark. It flashes when a frame arrives with a bad CRC ([Ethernet pin timing](#ethernet-pin-timing)).

## Step 3: send market data, see orders come back

Press RESET (F15) first, and again before every new run. It empties the order book. `make flash` leaves buy orders at $100 in the book, and a finished run leaves its last two quotes, so without it the strategy would trade on false prices. RESET also restarts the Ethernet link, so wait for LED1 to blink, then check the IP and ARP entry again (step 1).

Use two terminals.

```bash
# A: watch frames from the board (use your interface: en5, eth2, ...)
sudo tcpdump -i eth2 -e -n ether src 00:0a:35:01:02:03

# B: stream the market data at the board in real time (from sw/engine)
make run SCALE=1.0 ITCH_ADDR=192.168.0.1
```

It works when terminal A shows UDP frames and terminal B ends with a non-zero trade count:

```text
Total trades:      <N>
```

The online run has no local strategy by default, so every trade came from the board. `SCALE=0` sends as fast as possible, and `FILE=<mbo.bin>` picks a dataset.

## Step 4: the full stack

Run `cd sw && ./dev.sh`, then in the UI choose Mode Online, Target Real Board, and Run ([`system-testing.md`](../sw/docs/testing/system-testing.md#2-hardware-in-the-loop)). The backend must run natively (macOS, Linux or WSL2 mirrored), never in a container or a NAT'd VM.

## Troubleshooting

Work down this chart. Each question assumes the one above it passed.

```text
LED1 blinking? --no--> link not 1 Gb/s, PHY down, or bitstream not loaded
     | yes
activity LED flashes on `make flash`? --no--> host not sending: step 1 (IP, ARP entry)
     | yes
tcpdump shows board frames? --no--> board drops the input, or strategy didn't trade
     | yes
Total trades > 0? --no--> frames go to the wrong MAC (DST_MAC) or firewall blocks 50001
```

This table lists each symptom with its usual cause.

| Symptom                                                      | Cause                                    | Fix                                                                                        |
| ------------------------------------------------------------ | ---------------------------------------- | ------------------------------------------------------------------------------------------ |
| LED1 not blinking                                            | link at 100 Mb/s, or no bitstream        | gigabit cable and port, then reprogram                                                     |
| `make flash` lines print, LED doesn't flash                  | no IP or ARP entry on the right card     | step 1, check the host state                                                               |
| `packet N FAILED to send`                                    | no route or ARP entry                    | step 1                                                                                     |
| tcpdump shows board frames, zero trades                      | `DST_MAC` ≠ your card's MAC, or firewall | step 0, `DST_MAC` and the Windows firewall rule                                            |
| worked, then cable bumped, now silent                        | link flap                                | press RESET (F15), wait for LED1, then redo step 1. If LED1 stays off, reprogram the board |
| LED2 lit, no orders                                          | trading stopped by KEY1 or a link drop   | press RESET (F15), wait for LED1, redo step 1, then start the run again                    |
| core board LED flashes during traffic                        | received frames have bad CRCs            | [Ethernet pin timing](#ethernet-pin-timing), receive                                       |
| core board LED dark, host sees CRC errors or no board frames | frames from the board arrive damaged     | [Ethernet pin timing](#ethernet-pin-timing), transmit                                      |
| WSL: single `eth0` on `172.x`                                | still NAT mode                           | step 0, `.wslconfig`, `wsl --shutdown`                                                     |
| WSL: silent after reboot                                     | WSL ARP entry doesn't persist            | rerun `sudo ./setup/net_setup.sh`                                                          |
| browser on 192.168.0.1 hangs                                 | the board doesn't speak HTTP             | expected                                                                                   |

After a cable unplug the board's clocks should recover by themselves. A watchdog on the 200 MHz board clock resets the chip and restarts the clock once the link is back at 1 Gb/s, which takes a few ms. Trading stays off and LED2 stays lit if the board had already received market data ([`rtl/README.md`](../rtl/README.md#reset-and-the-link-watchdog)). Your OS still forgets the IP and ARP entry, so redo step 1.

This is tested in simulation only so far. In the first board session, pull the cable during a run and check that LED1 stops blinking. If it keeps blinking, the PHY keeps its clock running without a link and the watchdog cannot see the drop. Tell the hardware team.

To find out which MAC the loaded bitstream sends to, read the destination MAC in the `tcpdump -e` output. The RTL source may not match what's loaded.

### Ethernet pin timing

The timing between the FPGA and the Ethernet chip has been checked on paper and in timing analysis. This version of the design has not run on a board yet, so the first board session is the test ([`TODO.md`](../TODO.md), "Latency measurement on the board"). A flash of the core board LED while the cable is being plugged in doesn't count.

There are two ways it can fail.

On receive, the core board LED flashes during traffic. Frames arrive with bad CRCs, so the board samples the data pins at the wrong moment.

1. Rebuild with a different `RX_IDELAY_TAPS` (a parameter of `commontrader_top.sv`, default 11, about 78 ps per step). Timing analysis passes for 6 to 16. Try 8 and 14 first.
2. Find the lowest and highest value that work, and use the middle. A value works when the LED stays dark and `tcpdump` shows orders from the board in a step 3 run. A dark LED alone proves nothing, because the chip drops a frame without a flash when it misreads the frame's start.
3. If no value is clean, the tap is not the problem. Suspect the Ethernet chip's receive delay setting (strap `RXDLY`).

On transmit, the LED is dark but the host gets CRC errors, or no frames from the board at all. With no frames at all, try two other receive values first, because a receive side that is far off looks the same. Then check the host's receive error counters (Linux: `ethtool -S <interface>`). The board sends clock and data on the same edges and relies on the Ethernet chip delaying the clock by 2 ns (strap `TXDLY`). The board manual says that strap is on, and nobody has checked. If it is off, the fix is in the RTL, which must send the transmit clock a quarter period late. Tell the hardware team.

### Windows: spoofing the MAC

Instead of rebuilding with your MAC, you can make your card use `DST_MAC`. Do it in Windows, not WSL, because Windows owns the card in mirrored mode.

```powershell
Set-NetAdapterAdvancedProperty -Name "Ethernet 3" -RegistryKeyword NetworkAddress -RegistryValue "8C5109208A75"
Restart-NetAdapter -Name "Ethernet 3"
.\setup\net_setup.ps1 -InterfaceAlias "Ethernet 3"    # the restart wipes the IP and ARP entry
```

Undo it with `-RegistryValue ""` and another restart. Only do this on a point-to-point cable, because two cards with one MAC on a shared network break both.
