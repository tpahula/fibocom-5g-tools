# fibocom-5g-tools

Tools for monitoring, configuring, and babysitting **Fibocom FM350-GL** 5G modems in **MBIM mode** on OpenWrt.

Ported from [`vjt/quectel-5g-tools`](https://github.com/vjt/quectel-5g-tools) for the Fibocom FM350-GL (MediaTek T700) running over PCIe (`mtk_t7xx`, `/dev/wwan0mbim0`) or USB MBIM (`cdc_mbim`, `/dev/cdc-wdm0`), with an optional serial AT fallback (`/dev/wwan0at0` or `/dev/ttyUSB*`).

## How MBIM AT Tunneling Works

In MBIM mode (`option transport 'mbim'`, default), AT commands are sent through `libmbim`'s Fibocom vendor service:

```bash
mbimcli -p -d /dev/wwan0mbim0 --fibocom-set-at-command='<AT_CMD>'
```

Using `-p` (`--device-open-proxy`) lets all tools share the MBIM control channel cleanly with **ModemManager** via `mbim-proxy` without requiring a separate serial AT port.

## Features

- **`5g-info`** — One-shot CLI dump of modem, serving cell (5G NSA & SA / LTE), carrier aggregation, and neighbour cells (colored table or `--json`). Supports `--check-deps`.
- **`5g-monitor`** — Live TUI with color-coded signal bars and SINR audio beep feedback for aiming directional antennas.
- **`5g-lock`** — Declarative band locking (`mmcli --set-current-bands` with automatic `AT+GTACT` fallback) and LTE cell locking (`AT+EMMCHLCK`, single LTE cell; 5G NR cell locking is not supported by FM350-GL firmware).
- **`5g-led-bars`** — `procd` daemon driving panel 5G signal LEDs from NR/LTE RSRP.
- **`5g-watchdog`** — `procd` daemon detecting silent NSA 5G NR SCG drops via `AT+GTCCINFO?`/`AT+GTCAINFO?` and triggering `bearer_reconnect` (`ifdown`/`ifup` via `netifd`).
- **`fibocom-at`** — Lightweight AT-command wrapper (over MBIM or serial).
- **`5g-check-deps`** — Verifies Lua modules, `mbimcli` (`libmbim >= 1.30` Fibocom AT support), `mmcli`, `netifd`, and modem device nodes, printing exact `apk`/`opkg` install commands for any missing package.
- **`modem-debug`** — Diagnostics helper for testing MBIM AT tunnel or serial AT connectivity.
- **Prometheus collectors** — `lua/prometheus-collectors/fibocom.lua` and `fibocom-watchdog.lua` for `prometheus-node-exporter-lua`.

## Requirements (OpenWrt)

```bash
# OpenWrt 25.12+ (apk)
apk add lua luaposix libuci-lua luci-lib-jsonc modemmanager libmbim curl

# OpenWrt <= 24.10 (opkg)
opkg install lua luaposix libuci-lua luci-lib-jsonc modemmanager libmbim curl
```

> **Note:** MBIM AT tunneling requires `libmbim >= 1.30` (which adds `--fibocom-set-at-command`). Run `5g-check-deps` to verify your installation.

## Quick Start

```bash
git clone https://github.com/tpahula/fibocom-5g-tools.git
cd fibocom-5g-tools
ln -s "$PWD/lua/fibocom" /usr/lib/lua/fibocom
cp config/fibocom.uci /etc/config/fibocom

./bin/5g-check-deps
./bin/modem-debug /dev/wwan0mbim0 ATI   # or /dev/cdc-wdm0
./bin/5g-info
./bin/5g-monitor
```

## Configuration (`/etc/config/fibocom`)

```
config modem 'modem'
	option transport 'mbim'          # 'mbim' (default) or 'serial'
	option device 'auto'             # auto -> /dev/wwan0mbim0, then /dev/cdc-wdm0
	option mbim_proxy '1'            # pass -p to mbimcli for ModemManager coexistence
	option mm_modem 'any'            # ModemManager ID for mmcli -m <id> (e.g. '0', '1')
	option bearer_iface 'wwan'       # netifd interface for this modem
	option band_backend 'auto'       # 'auto' (mmcli + AT+GTACT fallback), 'mmcli', or 'at'
	option timeout '5.0'
	option refresh_interval '5.0'
	# list lte_bands '1'
	# list lte_bands '3'
	# list nr5g_bands '78'
	# list lte_cells '1300,358'      # earfcn,pci (max 1 on FM350-GL)
	# option cell_lock_operator '24405'
```

## Dual / Multi-Modem Support

Add a second `config modem '<name>'` section in `/etc/config/fibocom`:

```
config modem 'modem1'
	option transport 'mbim'
	option device '/dev/cdc-wdm0'
	option mbim_proxy '1'
	option mm_modem '1'
	option bearer_iface 'wwan1'
```

Each modem automatically gets its own lockfile (`/var/lock/fibocom-modem-<device>.lock`), AT cache directory, watchdog state file (`/var/run/5g-watchdog-<name>.state`), and `procd` daemon instances (`5g-watchdog`, `5g-cell-lock`). Prometheus collectors scrape all configured modems and tag every metric with `modem="<name>"`.

```bash
5g-info --all                     # Show all modems
5g-info --all --json              # JSON map keyed by modem name
5g-info --modem modem1            # Show second modem only
5g-monitor -m modem1              # Live TUI for second modem
5g-lock -m modem1 --apply         # Apply band/cell lock to second modem
fibocom-at -m modem1 ATI          # Send AT command to second modem
5g-check-deps --all               # Check dependencies for all modems
```

## OpenWrt Package Build

An OpenWrt package Makefile is provided at `openwrt/fibocom-5g-tools/Makefile`.

## Tests

```bash
./tests/run-all
```

## License

MIT — based on [`vjt/quectel-5g-tools`](https://github.com/vjt/quectel-5g-tools).
