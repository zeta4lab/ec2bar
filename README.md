# ec2bar

[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-000000?logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Swift 6](https://img.shields.io/badge/Swift-6.0-F05138?logo=swift&logoColor=white)](https://www.swift.org/)
[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)
[![Built by Zeta4Lab](https://img.shields.io/badge/Built_by-Zeta4Lab-111827)](https://zeta4.net)

A lightweight, zero-dependency macOS menu bar app **and AI-agent-friendly CLI** to monitor, start/stop, wait for SSH readiness, and run remote commands on AWS EC2 instances — crafted by **[Kangyou Choi](https://github.com/zeta4lab)** at **[Zeta4Lab](https://zeta4.net)**.

---

## Why ec2bar?

Spinning up an EC2 dev box or GPU server shouldn't require opening the AWS Console, guessing when `sshd` is actually ready, or writing brittle polling scripts for AI agents.

- **For humans**: `ec2bar.app` sits quietly in your macOS menu bar (`LSUIElement`, no Dock icon) with one-click start/stop and Terminal SSH.
- **For AI agents & scripts**: `ec2bar` CLI shares the exact same `config.json`, emits versioned `--json` envelopes (including structured errors), uses deterministic exit codes, supports idempotent `start --wait` / `stop --yes --wait`, and executes remote commands in one call via `exec --ensure-running`.

| Indicator | Meaning |
| :---: | :--- |
| 🟢 | Instance is `running` and SSH port is reachable |
| 🟡 | Transitioning (`pending` / `stopping`) or `running` while waiting for SSH |
| ⚪️ | Instance is `stopped` |
| 🔴 | AWS CLI / status check error |

---

## Features

- **Multi-instance menu bar control**: Monitor a single instance with a minimal flat menu, or manage multiple instances with per-instance submenus and live running counts (`🟢 2/3`).
- **AI-agent-native CLI**: Structured `--json` output (or `EC2BAR_OUTPUT=json`), self-describing `ec2bar describe --json`, deterministic exit codes (`0`–`5`), `--dry-run`, and `--yes` safety guard for `stop`.
- **Two-stage readiness check**: Combines EC2 API state with an optional TCP SSH port probe (`Network.NWConnection`) so you know when the OS, VPN/Tailscale, and `sshd` are actually ready.
- **Hybrid cost visibility**:
  - **Free real-time estimates ($0 API cost)**: Shows uptime, hourly On-Demand rate (cached from AWS Price List API with built-in fallback), current session estimated spend, and monthly projections in both the menu bar and CLI (`status`, `estimate`).
  - **On-demand actual billed cost (Cost Explorer)**: Query real MTD / 7d / 30d AWS spend by service via `ec2bar cost` or the menu bar's manual button — never polled automatically and cached locally for 6 hours to prevent repeated `$0.01` API charges.
- **One-shot remote execution**: `ec2bar exec <target> --ensure-running -- <cmd...>` boots the instance if stopped, waits for SSH readiness, runs the command with `BatchMode=yes`, and returns `stdout`/`stderr`/`remoteExitCode`.
- **AWS profile & instance auto-discovery**: Parses `~/.aws/config` and `~/.aws/credentials` automatically and imports EC2 instances via `aws ec2 describe-instances`.
- **Flexible SSH host resolution**: Connect via manual host / `~/.ssh/config` alias (great for Tailscale MagicDNS), EC2 Public IP (auto-updated on restart), or Private IP.
- **Batched adaptive polling**: Groups instances sharing the same `(profile, region)` into a single `describe-instances` call and adjusts poll frequency (5s transitioning → 10s waiting for SSH → 30s error → 60s steady).
- **Zero external dependencies**: Pure Swift 6 (`SwiftUI`, `AppKit`, `Observation`, `Network`, `ServiceManagement`) wrapping your existing AWS CLI.

---

## Requirements

- macOS 14 (Sonoma) or later
- Swift 6.0+ toolchain (Xcode or Command Line Tools) to build from source
- [AWS CLI v2](https://aws.amazon.com/cli/) configured with at least one profile (`~/.aws/config` / `~/.aws/credentials`)

`ec2bar` automatically searches for `aws` in `/opt/homebrew/bin/aws`, `/usr/local/bin/aws`, `~/.local/bin/aws`, `/usr/bin/aws`, and `PATH`. You can also set a custom binary path in **Settings… (`⌘,`)** or pass `--aws-cli <path>`.

---

## Build & Install

```zsh
git clone https://github.com/zeta4lab/ec2bar.git
cd ec2bar
chmod +x build.sh
./build.sh --install
open /Applications/ec2bar.app
```

`./build.sh --install` installs:
- `/Applications/ec2bar.app` (macOS menu bar app + bundled `ec2bar-cli`)
- `~/.local/bin/ec2bar` (symlink to the bundled CLI; override with `CLI_INSTALL_DIR=/usr/local/bin`)

Other build options:

```zsh
./build.sh                  # Build build/ec2bar.app without installing
./build.sh --cli-only       # Build only build/ec2bar CLI
swift test                  # Run unit tests
```

### Code Signing Note

By default, `./build.sh` uses ad-hoc signing (`SIGN_IDENTITY="-"`). If you rebuild and reinstall with ad-hoc signing, macOS may reset Automation (Terminal) or Login Item permissions because the binary's code signature changes. For persistent permissions across rebuilds, sign with a local certificate or Apple Developer ID:

```zsh
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" ./build.sh --install
```

---

## CLI & AI Agent Usage

```zsh
# Show ec2bar version, author, Zeta4Lab links, license, and local paths
ec2bar about
ec2bar info --json

# Self-discover commands, flags, and exit codes in JSON
ec2bar describe --json

# Verify aws CLI, config file, and AWS profiles
ec2bar doctor --json

# Check live EC2 state + SSH reachability across all targets
ec2bar status --json

# Idempotently start an instance and wait until SSH port is reachable
ec2bar start dev-box --wait --timeout 180 --json

# Boot if stopped, wait for SSH, and execute a remote command in one shot
ec2bar exec dev-box --ensure-running --json -- uname -a

# Print resolved SSH command & structured host/port/args
ec2bar ssh-cmd dev-box --json

# Free real-time EC2 uptime, hourly rate, session & monthly cost estimates ($0 API cost)
ec2bar estimate --json

# On-demand AWS Cost Explorer actual billed cost ($0.01/request, cached locally for 6h)
ec2bar cost --period mtd --json
ec2bar cost --period 7d --refresh --json

# Stop an instance safely (--yes is required to prevent accidental shutdowns)
ec2bar stop dev-box --yes --wait --json

# Manage targets from CLI (automatically picked up by the running menu bar app)
ec2bar config import --profile dev --all --json
ec2bar config add --name gpu --id i-0123456789abcdef0 --host-mode publicIP --user ubuntu --json
ec2bar config remove gpu --json
```

### JSON Envelope & Exit Codes

Pass `--json` (or set `EC2BAR_OUTPUT=json`) on any command to receive a versioned JSON envelope on stdout:

```json
{
  "schemaVersion": 1,
  "ok": true,
  "command": "start",
  "data": {
    "target": "dev-box",
    "instanceID": "i-0123456789abcdef0",
    "state": "running",
    "reachable": true,
    "alreadyInDesiredState": false,
    "sshHost": "dev-box",
    "sshCommand": "ssh dev-box",
    "elapsedSeconds": 24.3
  }
}
```

| Exit Code | Meaning |
| :---: | :--- |
| `0` | Success (for `exec`, remote command exited `0`) |
| `1` | Runtime / AWS / SSH error or non-zero remote exit |
| `2` | Invalid arguments or missing `--yes` on `stop` |
| `3` | Target not found or ambiguous |
| `4` | Timeout waiting for state / SSH readiness |
| `5` | Missing prerequisite (`aws` CLI or `ssh`) |

---

## Configuration

Settings are shared between the GUI and CLI as human-readable JSON at:

```
~/Library/Application Support/ec2bar/config.json
```

Override the config path in the CLI with `--config <path>` or `EC2BAR_CONFIG=<path>`.

---

## Architecture

```
ec2bar
├── Sources/EC2BarCore     # Shared core library (models, JSON store, AWS CLI & profile discovery,
│                          # process-safe CLI runner, TCP reachability, waiter, SSH executor, monitor)
├── Sources/EC2BarCLICore  # Testable CLI parser, subcommands, JSON envelopes, and exit codes
├── Sources/ec2bar-cli     # Lightweight CLI executable (installed as `ec2bar`)
├── Sources/EC2Bar         # SwiftUI / AppKit macOS menu bar UI & Settings window
└── Tests/EC2BarTests      # Unit tests for EC2BarCore and EC2BarCLICore
```

---

## Author & Zeta4Lab

Built and maintained by **Kangyou Choi** ([@zeta4lab](https://github.com/zeta4lab)) — AI Architect & Software Engineer building clean, pragmatic developer infrastructure at **[Zeta4Lab](https://zeta4.net)**.

- 🌐 Website: [zeta4.net](https://zeta4.net)
- 🐙 GitHub: [github.com/zeta4lab](https://github.com/zeta4lab)

### More Projects from Zeta4Lab

| Project | Description |
| :--- | :--- |
| [**Zeta4G**](https://github.com/zeta4lab/zeta4g-releases) | Zeta4G platform releases, [CLI & protocol tools](https://github.com/zeta4lab/zeta4g-tools), and [Homebrew tap](https://github.com/zeta4lab/homebrew-tap) |
| [**Zeta4j**](https://github.com/zeta4lab/zeta4j) | Graph database (community edition) |
| [**Zeta4s**](https://github.com/zeta4lab/zeta4s) | Runtime engine executing AI-agent-generated contracts as a Step Graph on Airflow or Prefect |
| [**Zeta4 Now**](https://github.com/zeta4lab/zeta4now) | Public engineering notes and writings from Zeta4Lab |

If you find `ec2bar` useful, consider giving it a ⭐ on GitHub or exploring more tools at **[zeta4.net](https://zeta4.net)**.

---

## License

Copyright 2026 Kangyou Choi ([Zeta4Lab](https://zeta4.net))

Licensed under the Apache License, Version 2.0 — see [LICENSE](LICENSE) for details.
