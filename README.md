<p align="center"><img src="assets/icon-1024.png" width="120" alt="Internet Monitor"></p>

# Internet Monitor

Monitor internet connectivity and latency **between your own machines** — and out to any address you choose — over time.
Tiny agents run on your nodes (Raspberry Pis, servers, PCs), do the probing and keep the history; a desktop app discovers
them, pairs with them, controls them and graphs everything.

* **Distributed probing** – each node measures from its own point of view (ICMP ping, TCP connect, HTTP timing, DNS).
* **Two months of history** stored on the nodes (1-minute rollups), so graphs survive your laptop being off.
* **Discovery wizard** – scans every network the computer is on (LAN, Wi-Fi, Tailscale…), excludes the machine you're on,
  recognises agents that are already running and pairs with them.
* **One-click agent install/removal over SSH** for Linux nodes (removal deletes the binary, service, config, tokens and history).
* **Stacked graphs** per node and target with loss shading, hover, drag-to-zoom, ranges from 5 minutes to 2 months.
* **Services page** – watch 45+ popular services (Microsoft Azure/365, Google Cloud/Workspace, AWS, Oracle Cloud, Atlassian, Anthropic, OpenAI,
  GitHub, Slack, Zoom, Stripe, TD, BMO, RBC, Scotiabank…): official status feeds plus reachability measured from the nodes you choose
  (or the desktop), with desktop notifications when a service goes down or recovers. Add your own services too.
* Packet loss, jitter, p95, uptime/SLA, incidents timeline, alerts (notifications, webhook; per-target "slow above" thresholds with sensible defaults for long-haul links and cloud services), traceroute, speed tests,
  Tailscale direct/relay detection, CSV/PNG/PDF export, menu-bar / tray status, automatic updates.

## Downloads

Get them from the [latest release](https://github.com/wasim-osman/InternetMonitor/releases/latest).

| What | Files |
|---|---|
| **Desktop app – macOS** (Apple silicon + Intel, macOS 14+) | `InternetMonitor-macOS-universal.zip` |
| **Desktop app – Windows 10/11 x64** | `InternetMonitor_<ver>_x64-setup.exe` |
| **Desktop app – Linux x64** | `InternetMonitor_<ver>_amd64.AppImage`, `.deb` |
| **Agent – Linux** | `imonitord-linux-amd64`, `-386`, `-arm64`, `-arm` (Raspberry Pi) |
| **Agent – macOS** | `imonitord-darwin-arm64`, `imonitord-darwin-amd64` |
| **Agent – Windows** | `imonitord-windows-amd64.exe`, `imonitord-windows-arm64.exe` |

`SHA256SUMS` covers every file.

> The apps are not code-signed/notarized. macOS: right-click → Open the first time (or `xattr -dr com.apple.quarantine InternetMonitor.app`).
> Windows: SmartScreen may warn → *More info → Run anyway*.

## Installing an agent

Easiest: let the desktop app do it (it uses your SSH keys; the node needs passwordless `sudo`). Or by hand:

```sh
# Linux / macOS (downloads the right binary, verifies its checksum, installs the service)
curl -fsSL https://raw.githubusercontent.com/wasim-osman/InternetMonitor/main/scripts/install-agent.sh | sh
```
```powershell
# Windows, elevated PowerShell
iwr -useb https://raw.githubusercontent.com/wasim-osman/InternetMonitor/main/scripts/install-agent.ps1 | iex
```
Then `imonitord pair-code` on the node prints a 6-digit code to enter in the app. See [`agent/README.md`](agent/README.md).
Agents listen on TCP **7878**; only expose that port to networks you trust (pairing tokens are required for everything except identity).

## Building from source

```sh
cd agent && make test release         # all agents → agent/dist (Go, standard library only)
./build-app.sh                        # macOS app (SwiftUI, universal) → dist/InternetMonitor.app
cd desktop && npm ci && npx tauri build   # Windows/Linux app (Tauri 2)
```
Repository layout: `agent/` (Go), `app/` (SwiftUI macOS app), `desktop/` (Tauri app), `docs/API.md` (agent HTTP API),
`scripts/` (agent install scripts), `assets/` (icon).

## History survives a dead node

Every agent keeps a read-only copy of every other node's history (1-minute rollups and incidents, about 1.2 MB per day per node,
about 70 MB for the full 60 days), pulled incrementally every 5 minutes over a read-only token the app sets up automatically. When a
node goes dark, the app picks the live node with the freshest copy and keeps showing that node's graphs, SLA and incidents, with a banner
such as "Showing Dhaka history from Toronto's copy · synced 3 min ago". The Mac app also keeps its own copy of every node
(Settings → Offline history), so history stays readable even when no node can serve it. A copy follows the "Keep rollups (days)" setting.
What a powered-off node never measured cannot be recovered, but the other nodes' checks of it still show the outage.

## Services

Pick services on the **Services** page, then choose where to measure them from: any of your nodes (the node keeps the history
even when the app is closed) and/or the desktop app itself (only collects data while the app is running).
Official status comes from each vendor's public feed (Atlassian Statuspage, Google/AWS/Azure feeds, Slack, Stripe).
Services without a public feed, such as the banks, are watched by reachability only. The catalog lives in
[`services/catalog.json`](services/catalog.json) — pull requests adding services are welcome
(run `python3 scripts/gen-catalog.py` after editing).

## Releases & auto-update

With **Settings → Automatic updates** on, the apps check this repository's latest release, verify the download against
`SHA256SUMS`, and install it. Agents can be upgraded from the app's node *Control* page.

### Building a release on your own Mac (about 7 minutes)

```bash
# bump the version everywhere first (desktop/package.json, desktop/src-tauri/{tauri.conf.json,Cargo.toml}, build-app.sh,
# agent/Makefile + agent/cmd/imonitord/main.go + AppInfo.bundledAgentVersion if the agent changed), then:
scripts/release-local.sh                 # tests + all artifacts + SHA256SUMS into dist/release/
git tag vX.Y.Z && git push origin vX.Y.Z # the tag the release hangs off
scripts/release-local.sh --only none --publish   # uploads the already-built dist/release/ to the release
```

Options: `--only agents,mac,windows,linux`, `--skip-tests`, `--version X.Y.Z`. The script refuses to run if the version numbers disagree.
It builds the agents (Go cross-compile), the universal Mac app, the Windows installer (cross-compiled with `cargo-xwin` + NSIS) and
the Linux AppImage/`.deb` (a throwaway `linux/amd64` container in a dedicated Colima VM that is started and stopped for the build;
your default Docker/Colima setup is untouched). One-time setup: Rust (`rustup`), `cargo install cargo-xwin`, `brew install llvm`,
NSIS from a Homebrew in the default `/opt/homebrew` prefix (`/opt/homebrew/bin/brew install makensis`), and `colima` + `docker`.
Pushing a tag also still runs `.github/workflows/release.yml`, which builds the same artifacts on GitHub as a fallback.

## License

[MIT](LICENSE) © 2026 Wasim Osman — Developed by Wasim Osman · <https://github.com/wasim-osman/InternetMonitor>
