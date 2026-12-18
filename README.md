# ec2bar

A lightweight, zero-dependency macOS menu bar utility to monitor, start/stop, and SSH into AWS EC2 instances.

## Features

- **Multi-instance menu bar control**: Monitor one or more EC2 instances directly from the macOS menu bar (`LSUIElement`, no Dock icon).
- **Two-stage readiness check**: Combines EC2 instance state with an optional TCP SSH port reachability check so you know when the machine is actually ready for SSH (`🟡` booting / waiting for SSH → `🟢` ready).
- **AWS profile & instance auto-discovery**: Reads `~/.aws/config` and `~/.aws/credentials` profiles and imports EC2 instances via `aws ec2 describe-instances`.
- **Flexible SSH host resolution**: Connect via manual host / `~/.ssh/config` alias (e.g. Tailscale MagicDNS), EC2 Public IP (auto-updated on restart), or Private IP.
- **Batched adaptive polling**: Groups instances sharing the same `(profile, region)` into a single `describe-instances` call and adjusts poll frequency (5s transitioning → 10s waiting for SSH → 30s error → 60s steady).
- **Native macOS UX**: Built with Swift 6, SwiftUI `MenuBarExtra`, `Observation`, `Network`, and `ServiceManagement` (Launch at Login).

## Requirements

- macOS 14 (Sonoma) or later
- Swift 6.0+ toolchain (Xcode or Command Line Tools) to build from source
- [AWS CLI v2](https://aws.amazon.com/cli/) configured with at least one profile (`~/.aws/config` / `~/.aws/credentials`)

`ec2bar` automatically searches for `aws` in `/opt/homebrew/bin/aws`, `/usr/local/bin/aws`, `~/.local/bin/aws`, `/usr/bin/aws`, and `PATH`. You can also set a custom path in Settings.

## Build & Install

```zsh
chmod +x build.sh
./build.sh --install
open /Applications/ec2bar.app
```

Build only (outputs `build/ec2bar.app`):

```zsh
./build.sh
```

Run tests:

```zsh
swift test
```

### Code Signing Note

By default, `./build.sh` uses ad-hoc signing (`SIGN_IDENTITY="-"`). If you rebuild and reinstall with ad-hoc signing, macOS may reset Automation (Terminal) or Login Item permissions because the binary's code signature changes. For persistent permissions across rebuilds, sign with a local certificate or Apple Developer ID:

```zsh
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" ./build.sh --install
```

## Configuration

Settings are stored as JSON at:

```
~/Library/Application Support/ec2bar/config.json
```

Use **Settings… (`⌘,`)** from the menu bar to:
- Import EC2 instances from any `~/.aws` profile
- Add or edit instances manually (Instance ID, profile, region, SSH host mode, user, port)
- Configure the `aws` CLI path and Launch at Login

## Architecture

- `Sources/EC2BarCore`: Pure Swift core library (models, JSON config store, AWS CLI & profile discovery, process-safe AWS CLI client with timeouts/cancellation, TCP reachability, multi-instance adaptive monitor).
- `Sources/EC2Bar`: SwiftUI / AppKit macOS menu bar app and Settings UI.
- `Tests/EC2BarTests`: Unit tests for config persistence, AWS profile parsing, CLI resolution, EC2 JSON parsing, SSH command quoting, and batched monitor logic.

## License

Apache License 2.0 — see [LICENSE](LICENSE).
