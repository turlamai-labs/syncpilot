# SyncPilot

A native desktop shell for [Resilio Sync](https://www.resilio.com/individuals/) (`rslsync`) on Linux — it embeds the **official Resilio Web UI** in a desktop window, so the interface and workflow are exactly the official Windows/macOS client experience, with everything Linux was missing on top: daemon lifecycle, autostart, crash watchdog and a first-run installer for the official binary.

[![release](https://img.shields.io/github/v/release/turlamai-labs/syncpilot)](https://github.com/turlamai-labs/syncpilot/releases/latest) ![platform](https://img.shields.io/badge/platform-Linux-lightgrey) ![built with](https://img.shields.io/badge/built%20with-Rivet-9333ea) [![CI](https://github.com/turlamai-labs/syncpilot/actions/workflows/ci.yml/badge.svg)](https://github.com/turlamai-labs/syncpilot/actions/workflows/ci.yml) [![License](https://img.shields.io/badge/license-AGPL--3.0-blue)](LICENSE)

**English** · [中文](README.zh-CN.md)

SyncPilot runs and manages the official `rslsync` daemon behind a native window that shows the official Resilio Web UI. It talks to the daemon over loopback only — its control channel stays local; the official daemon transfers configured files to peers.


SyncPilot is built on [Rivet](https://github.com/turlamai-labs/rivet): one Racket domain core (daemon manager, conf generation, auth-injecting proxy, settings) driving a first-party GTK4 host over typed RPC — the host only renders and interacts, all logic lives in the backend.

## Start here

Free Linux maintenance project under AGPL-3.0. Resilio’s separate licence and service limits still apply; no SyncPilot paid tier. Linux only. The official rslsync binary and its own terms are separate from SyncPilot; Windows/macOS ports are not planned deliveries.

[Installation, first use, privacy, backup and recovery](docs/USER-GUIDE.md) · [简体中文](docs/USER-GUIDE.zh-CN.md)

## Features

- **Official interface, zero drift** — folders, peers, transfers, preferences, activation: every screen and interaction is the official Web UI, version-matched to your rslsync build. Nothing to re-learn, nothing to re-implement
- **Daemon lifecycle** — one-click start/stop, adopt an already-running daemon (systemd, previous session), crash watchdog with exponential backoff, optional keep-running-on-exit
- **First-run install of rslsync** — if no official binary is found, SyncPilot downloads it from Resilio's CDN (sha256-pinned) into `~/.local/bin`
- **Online updates** — a daily background check against an Ed25519-signed release manifest (key id `syncpilot-2026-10`); SyncPilot asks before downloading, verifies the signed size and SHA-256, and hands you the verified tar.gz — your rslsync data is never touched
- **Desktop integration** — tray presence, hide-to-tray on close, launch at login (XDG autostart), single-instance restore
- **Safe by construction** — the Web UI stays bound to `127.0.0.1` with app-generated credentials; the backend serves it through a loopback auth-injecting proxy so you never see a login prompt, and the daemon never serves an unauthenticated request
- **Drop-in upgrade** — data paths and formats are byte-identical with 0.4.x (`~/.local/share/site.jrtx.syncpilot`); settings, device identity and the daemon config carry over untouched

## Honest gaps

- **Updates don't self-replace** — the updater downloads and signature-verifies the new tar.gz, but applying it stays a manual step per install format: extract for tar.gz/zip, package install for deb/rpm, file swap for AppImage

## Install

Grab an installer from the [product page](https://syncpilot.jrtx.site/), which serves packages through `dl.jrtx.site` ([GitHub Releases](https://github.com/turlamai-labs/syncpilot/releases/latest) is the fallback and carries the release notes). Every release ships the same matrix for **x64** and **arm64**:

| Format | Files (per version) | Notes |
|---|---|---|
| deb | `syncpilot-<version>-linux-amd64.deb` · `…-arm64.deb` | installs under `/opt/syncpilot` with a desktop entry and icon |
| rpm | `syncpilot-<version>-linux-x86_64.rpm` · `…-aarch64.rpm` | same payload as the deb |
| AppImage | `syncpilot-<version>-linux-x86_64.AppImage` · `…-aarch64.AppImage` | carries its own GTK4 dependency closure — runs on distributions older than the build image |
| tar.gz | `syncpilot-<version>-linux-x64.tar.gz` · `…-arm64.tar.gz` | unpack and run `RivetHost`; also the update payload the in-app updater downloads and verifies |
| portable zip | `syncpilot-<version>-linux-x64.zip` · `…-arm64.zip` | same layout as the tar.gz |
| flatpak | `syncpilot-<version>-linux-x64.flatpak` · `…-arm64.flatpak` | sandboxed bundle of the same payload (app id `site.jrtx.syncpilot`); installs with `flatpak install ./syncpilot-<version>-linux-<arch>.flatpak` and pulls the GNOME Platform runtime from your Flatpak remote on first install |

Every release publishes one verified `SHA256SUMS` for its versioned packages, a CycloneDX SBOM and third-party notices per architecture, and the Ed25519-signed `update-manifest.json` (with a byte-identical `update-stable.json` alias for pre-switch installs) for in-app updates. Individual checksum sidecars remain CI artifacts rather than extra release downloads. Ubuntu 24.04+ ships the required GTK 4 / WebKitGTK 6.0; everything else is bundled or base-system.

The flatpak form shares the host network namespace and your home directory so the managed daemon can sync your folders; within that sandbox two desktop integrations degrade, by construction: the tray icon and launch-at-login (the StatusNotifier watcher is unreachable through the filtered session bus, and an XDG autostart entry written from inside the sandbox carries an `Exec` path the host cannot launch), and the app data starts fresh under `~/.var/app/site.jrtx.syncpilot`. Synced folders outside home (external drives) need one extra grant, e.g. via Flatseal. Daemon management itself needs no bus: rslsync runs as a child process driven over loopback HTTP, which works unchanged inside the sandbox.

If the official `rslsync` binary is not found (auto-detection covers `~/.local/bin`, `/usr/bin`, `/usr/local/bin`, `/opt/resilio-sync`, `$PATH`), SyncPilot offers to download it from Resilio's CDN on first launch (sha256-pinned, installed to `~/.local/bin`) — or install it yourself and point SyncPilot at it in **Settings**.

## Updates

SyncPilot has an in-app updater; the full contract lives in [docs/UPDATE.md](docs/UPDATE.md). In short:

- it checks the signed `update-manifest.json` feed **once a day** (silent startup auto-check, throttled to one check per 24 h; a manual check in the UI always runs),
- an available update is downloaded **in-app** and its size and SHA-256 are verified against the signed manifest before it is offered,
- **applying it stays manual, per install format**: extract the verified tar.gz over the app directory (tar.gz/zip), install the new package (deb/rpm), or replace the AppImage — rslsync data and settings are never touched. The per-format handoff and the recovery playbook live in [docs/UPDATE.md](docs/UPDATE.md).

## Building from source

Linux (or WSL2) with Racket CS 9.x, CMake, and the GTK4/WebKitGTK 6.0 dev packages:

```bash
raco pkg install --auto --no-docs https://github.com/turlamai-labs/rivet.git
raco rivet build        # generates clients, compiles the backend bundle, builds the host
raco rivet dev          # develop loop: rebuild + relaunch on change
raco test racket/       # domain-core tests
```

Details and manual CMake steps: [linux/README.md](linux/README.md).

## How it works

```
┌────────────────────────────┐  spawn --nodaemon  ┌───────────────┐
│ GTK4 host (RivetHost)      │───────────────────▶│  rslsync      │
│  boot page / web view      │◀───────────────────│  (official)   │
│  ┌──────────────────────┐  │                    └───────────────┘
│  │ Racket backend (CS)  │  │   loopback auth-injecting
│  │  manager · conf      │  │        proxy (ephemeral port)
│  │  proxy · settings    │  │  ┌───────────────┐
│  └──────────────────────┘  │▶ │  official     │
│       typed RPC (RVT1)     │  │  Web UI       │
└────────────────────────────┘  └───────────────┘
```

The Racket backend generates an `rslsync.conf` (loopback-only Web UI, random credentials, no API key — rslsync 3.x rejects locally generated ones) and launches the official binary in the foreground. The window loads the official Web UI through a second loopback listener that injects the basic-auth credentials, so the interface is pixel-for-pixel the official one and the daemon never serves an unauthenticated request. All Resilio Sync traffic (P2P, trackers, relays) is handled by the official binary itself; file transfer and external discovery/relay traffic are owned by that daemon.

## Command line (for scripts and agents)

Next to the desktop app there is a one-shot CLI that uses the same settings file and data directory, so it sees the same daemon and folders:

```bash
racket cli/main.rkt status          # daemon phase, port, version, binary, who holds the lock
racket cli/main.rkt start           # start rslsync detached (adopts a compatible running daemon)
racket cli/main.rkt stop            # graceful shutdown through the daemon API
racket cli/main.rkt folders         # sync folders; every *secret* key is removed
racket cli/main.rkt check-config    # validate settings and binary without changing anything
racket cli/main.rkt operations      # the operation table itself
```

Every command prints one JSON object; exit codes are 0 success · 1 failure · 2 usage error · 3 settings/config invalid. Read commands never write anything. While the desktop app is running, `start`/`stop` refuse with the reason instead of racing it — use the app's tray menu then. The table of use cases, inputs and output shapes is [docs/AGENT-OPERATIONS.md](docs/AGENT-OPERATIONS.md).

## Status

CI builds the host on ubuntu-24.04 and integration-smokes the real chain: `initialize` spawns the pinned rslsync daemon, its Web UI listens on `127.0.0.1:38889`, and the auth-injecting proxy answers for `/gui/`. The daemon-facing client targets the Web UI action API verified live against rslsync 3.1.2 — protocol facts in [docs/api-verified.md](docs/api-verified.md).

## License

[AGPL-3.0](LICENSE). Not affiliated with Resilio, Inc. "Resilio Sync" is a trademark of its respective owner.
