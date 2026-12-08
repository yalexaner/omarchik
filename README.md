# Omarchik

Independent, minimal, zero-dependency native SwiftUI iOS chat client for a self-hosted [OpenClaw](https://github.com/openclaw/openclaw) Gateway.

Omarchik (*омарчик* — "little lobster") is designed as a focused daily chat replacement for the official OpenClaw iOS app. Planned v1 features include direct Gateway WebSocket protocol v4 support, a chat session list, streaming replies, a photo picker, and clipboard image paste — with no voice/Talk mode, no camera/location node bloat, and no third-party Swift packages.

## Status

Phase 0 scaffold only: the repository currently ships a minimal SwiftUI shell (`OmarchikApp`, `RootView`), Apple `Testing` smoke tests, unsigned Release `.ipa` packaging, and CI workflows. Gateway networking, chats, streaming, and image attachments are planned roadmap goals for Phases 1–4. See [SPEC.md](SPEC.md) for the v1 design and Gateway wire contract, and [ROADMAP.md](ROADMAP.md) for the delivery phases.

## Requirements

### Local build & verification (Phase 0+)

- macOS with Xcode 27+ (iOS 27 SDK; deployment target iOS 26.0+) and an installed iOS 26.0+ Simulator runtime
- `python3` (used by `justfile` to pick an available iOS 26.0+ iPhone simulator)
- [`just`](https://github.com/casey/just) (tested with `1.59.0`; requires `set lazy` support)
- [`swiftlint`](https://github.com/realm/SwiftLint) (`0.65.1` in CI)
- Xcode's bundled `swift format` (used by `just format` and `just format-check`)

### Runtime (Phase 1+)

- Self-hosted OpenClaw Gateway (`v2026.12.4` / WebSocket protocol `4`) reachable over HTTPS/WSS (e.g., Tailscale)

## Commands

```bash
just build         # Build for an available iOS 26.0+ Simulator (unsigned)
just test          # Run unit tests in an iOS 26.0+ Simulator
just ipa           # Build an unsigned Release .ipa into build/Omarchik.ipa
just lint          # Run SwiftLint (--strict)
just format-check  # Check Xcode swift-format compliance
just clean         # Remove local DerivedData and build artifacts
```

## License

[MIT](LICENSE)
