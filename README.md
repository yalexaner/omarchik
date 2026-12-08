# Omarchik

Independent, minimal, zero-dependency native SwiftUI iOS chat client for a self-hosted [OpenClaw](https://github.com/openclaw/openclaw) Gateway.

Omarchik (*омарчик* — "little lobster") is a focused daily chat replacement for the official OpenClaw iOS app: direct Gateway WebSocket protocol v4, chat session list, streaming replies, photo picker, and clipboard image paste — with no voice/Talk mode, no camera/location node bloat, and no third-party Swift packages.

## Status

Early scaffold (v1 in progress). See [SPEC.md](SPEC.md) for the v1 design and Gateway wire contract, and [ROADMAP.md](ROADMAP.md) for the delivery phases.

## Requirements

- macOS with Xcode 27+ (iOS 27 SDK; deployment target iOS 26.0+)
- Self-hosted OpenClaw Gateway (`v2026.12.4` / WebSocket protocol `4`) reachable over HTTPS/WSS (e.g., Tailscale)
- [`just`](https://github.com/casey/just) and [`swiftlint`](https://github.com/realm/SwiftLint) for local commands

## Commands

```bash
just build         # Build for an available iOS Simulator (unsigned)
just test          # Run unit tests in an iOS Simulator
just ipa           # Build an unsigned Release .ipa into build/Omarchik.ipa
just lint          # Run SwiftLint (--strict)
just format-check  # Check swift-format compliance
```

## License

[MIT](LICENSE)
