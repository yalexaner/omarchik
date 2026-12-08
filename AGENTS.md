# Omarchik — Agent & Contributor Guide

## Project essentials

- **What this is:** Independent, minimal, zero-dependency native SwiftUI iOS chat client for a self-hosted OpenClaw Gateway (`v2026.12.4`, WebSocket protocol `4`).
- **Source of truth:** Read [SPEC.md](SPEC.md) for v1 behavior and wire invariants, and [ROADMAP.md](ROADMAP.md) for current phase scope.
- **Zero external dependencies:** Do not add SwiftPM packages, CocoaPods, or Carthage dependencies. Use Apple system frameworks only (`SwiftUI`, `UIKit`, `PhotosUI`, `Foundation`, `CryptoKit`, `Security`, `OSLog`, `Testing`).
- **Xcode project hygiene:** `Omarchik.xcodeproj/project.pbxproj` is hand-authored using Xcode 16+ `PBXFileSystemSynchronizedRootGroup` folders (`Omarchik/`, `OmarchikTests/`, `Config/`). Adding or deleting `.swift` files inside `Omarchik/` or `OmarchikTests/` requires no `pbxproj` edit; put build settings in `Config/*.xcconfig`, never inline in `project.pbxproj`.
- **Deployment target vs. SDK:** Built with Xcode 27 (`iOS 27` SDK) and `IPHONEOS_DEPLOYMENT_TARGET = 26.0` so the app uses modern Liquid Glass APIs on iOS 27+ devices while still running simulator tests on machines with an iOS 26.5 simulator runtime installed.

## Code style & testing

- **Swift 6 strict concurrency:** Keep all new types `Sendable`-clean; isolate UI state to `@MainActor` and networking state to actors.
- **Testing framework:** Use Swift Testing (`import Testing`, `@Test`, `#expect`) in `OmarchikTests`. Test protocol framing, Ed25519 signing, image budgeting, and store state transitions against fakes without hitting a real network.
- **Lint & format:** Never commit code that fails `just lint` (`swiftlint lint --strict`) or `just format-check` (`swift format lint --recursive --strict Omarchik OmarchikTests`). Avoid force unwraps (`!`) and implicitly unwrapped optionals.
- **Simulator note:** Back-to-back `xcodebuild test` runs can occasionally hit `FBSOpenApplicationServiceErrorDomain Code=1` (busy simulator). Run `xcrun simctl shutdown all` and re-run; always judge test results by exit code, not `-quiet` output length.

## Version control & secret hygiene

- **Jujutsu (`jj`):** This repository uses colocated Jujutsu on `master`. Use `jj` commands non-interactively (`--no-pager`, `-m` or heredoc `--stdin`); do not run `git add` or `git commit`.
- **Commits:** Concise lowercase Conventional Commits (`feat:`, `fix:`, `refactor:`, `chore:`, `docs:`, `test:`, `ci:`, `build:`), subject <= 50 characters, no trailing period.
- **Secrets:** Never commit real Tailscale hostnames (`*.tail*.ts.net`), Gateway URLs, bootstrap tokens, device tokens, or private keys. Use `wss://example.tail0000.ts.net` and `REDACTED_TEST_TOKEN` in docs and tests.

## Local commands

```bash
just build         # Unsigned iOS Simulator build
just test          # Run OmarchikTests in an iOS Simulator
just ipa           # Build unsigned Release build/Omarchik.ipa
just lint          # SwiftLint (--strict)
just format        # Apply swift-format in place
just format-check  # Verify swift-format compliance
```
