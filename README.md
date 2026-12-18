# ec2bar

[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-000000?logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Swift 6](https://img.shields.io/badge/Swift-6.0-F05138?logo=swift&logoColor=white)](https://www.swift.org/)
[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)
[![Built by Zeta4Lab](https://img.shields.io/badge/Built_by-Zeta4Lab-111827)](https://zeta4.net)

A lightweight, zero-dependency macOS menu bar utility to monitor, start/stop, and SSH into AWS EC2 instances — crafted by **[Kangyou Choi](https://github.com/zeta4lab)** at **[Zeta4Lab](https://zeta4.net)**.

---

## Why ec2bar?

Spinning up an EC2 dev box or GPU server shouldn't require opening the AWS Console, waiting to guess when `sshd` is actually ready, and copying a newly assigned Public IP every time. `ec2bar` sits quietly in your macOS menu bar (`LSUIElement`, no Dock icon) and gives you one-click control over all your EC2 instances.

| Indicator | Meaning |
| :---: | :--- |
| 🟢 | Instance is `running` and SSH port is reachable |
| 🟡 | Transitioning (`pending` / `stopping`) or `running` while waiting for SSH |
| ⚪️ | Instance is `stopped` |
| 🔴 | AWS CLI / status check error |

---

## Features

- **Multi-instance menu bar control**: Monitor a single instance with a minimal flat menu, or manage multiple instances with per-instance submenus and live running counts (`🟢 2/3`).
- **Two-stage readiness check**: Combines EC2 API state with an optional TCP SSH port probe (`Network.NWConnection`) so you know when the OS, VPN/Tailscale, and `sshd` are actually ready.
- **AWS profile & instance auto-discovery**: Parses `~/.aws/config` and `~/.aws/credentials` automatically and imports EC2 instances via `aws ec2 describe-instances`.
- **Flexible SSH host resolution**: Connect via manual host / `~/.ssh/config` alias (great for Tailscale MagicDNS), EC2 Public IP (auto-updated on restart), or Private IP.
- **Batched adaptive polling**: Groups instances sharing the same `(profile, region)` into a single `describe-instances` call and adjusts poll frequency (5s transitioning → 10s waiting for SSH → 30s error → 60s steady).
- **Zero external dependencies**: Pure Swift 6 (`SwiftUI`, `AppKit`, `Observation`, `Network`, `ServiceManagement`) wrapping your existing AWS CLI.

---

## Requirements

- macOS 14 (Sonoma) or later
- Swift 6.0+ toolchain (Xcode or Command Line Tools) to build from source
- [AWS CLI v2](https://aws.amazon.com/cli/) configured with at least one profile (`~/.aws/config` / `~/.aws/credentials`)

`ec2bar` automatically searches for `aws` in `/opt/homebrew/bin/aws`, `/usr/local/bin/aws`, `~/.local/bin/aws`, `/usr/bin/aws`, and `PATH`. You can also set a custom binary path in **Settings… (`⌘,`)**.

---

## Build & Install

```zsh
git clone https://github.com/zeta4lab/ec2bar.git
cd ec2bar
chmod +x build.sh
./build.sh --install
open /Applications/ec2bar.app
```

Build the `.app` bundle without installing (outputs `build/ec2bar.app`):

```zsh
./build.sh
```

Run unit tests:

```zsh
swift test
```

### Code Signing Note

By default, `./build.sh` uses ad-hoc signing (`SIGN_IDENTITY="-"`). If you rebuild and reinstall with ad-hoc signing, macOS may reset Automation (Terminal) or Login Item permissions because the binary's code signature changes. For persistent permissions across rebuilds, sign with a local certificate or Apple Developer ID:

```zsh
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" ./build.sh --install
```

---

## Configuration

Settings are stored as human-readable JSON at:

```
~/Library/Application Support/ec2bar/config.json
```

Open **Settings… (`⌘,`)** from the menu bar to:
- Import EC2 instances directly from any `~/.aws` profile
- Add or edit instances manually (Instance ID, profile, region, SSH host mode, user, port)
- Configure the `aws` CLI path and Launch at Login (`SMAppService`)

---

## Architecture

```
ec2bar
├── Sources/EC2BarCore   # Pure Swift core library (models, JSON store, AWS CLI & profile discovery,
│                        # process-safe CLI runner, TCP reachability, batched adaptive monitor)
├── Sources/EC2Bar       # SwiftUI / AppKit macOS menu bar UI & Settings window
└── Tests/EC2BarTests    # Unit tests (config persistence, INI parsing, JSON decoding, monitor logic)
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
