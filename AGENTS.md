# Omarchik — Agent & Contributor Guide

## Project essentials

- **What this is:** Independent, minimal native SwiftUI iOS chat client for a self-hosted OpenClaw Gateway (`v2026.12.4`, WebSocket protocol `4`).
- **Source of truth:** Read [SPEC.md](SPEC.md) for v1 behavior, diagnostics rules, and wire invariants, and [ROADMAP.md](ROADMAP.md) for current phase scope.
- **Dependencies:** Use Apple frameworks and the approved SwiftPM packages swift-markdown 0.9.0 and HighlightSwift 1.2.0. Review additional dependencies with the owner.
- **Xcode project hygiene:** `Omarchik.xcodeproj/project.pbxproj` is hand-authored using Xcode 16+ `PBXFileSystemSynchronizedRootGroup` folders (`Omarchik/`, `OmarchikTests/`, `Config/`). Adding or deleting `.swift` files inside `Omarchik/` or `OmarchikTests/` requires no `pbxproj` edit. Keep build settings in `Config/*.xcconfig` and commit the shared SwiftPM `Package.resolved` when changing dependency pins.
- **Deployment target vs. SDK:** Built with Xcode 27 (`iOS 27` SDK) and `IPHONEOS_DEPLOYMENT_TARGET = 26.0` so the app uses modern Liquid Glass APIs on iOS 27+ devices while still running simulator tests on machines with an iOS 26.5 simulator runtime installed.

## Code style & testing

- **Swift 6 strict concurrency:** `SWIFT_DEFAULT_ACTOR_ISOLATION = nonisolated` is set explicitly in `Config/Shared.xcconfig`. Keep all cross-actor types `Sendable`-clean; isolate UI state and `ChatStore` to `@MainActor` and networking/diagnostics I/O to dedicated actors.
- **Testing framework:** Use Swift Testing (`import Testing`, `@Test`, `#expect`) in `OmarchikTests`. Test protocol framing, Ed25519 payload construction and public-key signature verification, multi-image frame budgeting, diagnostics, scene lifecycle, and store transitions against fakes. Test Markdown, timestamps and attachment provenance with deterministic fixtures.
- **Lint & format:** Never commit code that fails `just lint` (`swiftlint lint --strict`) or `just format-check` (Xcode's bundled `swift format lint --recursive --strict Omarchik OmarchikTests`). Avoid force unwraps (`!`) and implicitly unwrapped optionals.
- **Simulator note:** `justfile` auto-selects an available iOS 26.0+ iPhone simulator; override explicitly with `just destination='platform=iOS Simulator,id=<UDID>' build` (or inspect destinations with `just destinations`). Back-to-back `xcodebuild test` runs can occasionally hit `FBSOpenApplicationServiceErrorDomain Code=1` (busy simulator). Shut down the selected simulator with `xcrun simctl shutdown <UDID>` and rerun. Use the command exit code to determine whether tests passed.

## Version control & secret hygiene

- **Jujutsu (`jj`):** This repository uses colocated Jujutsu on `master` with repo-local author `Alexander Yachmenev <alexander@yachmenev.dev>`. Use `jj` commands non-interactively (`--no-pager`, `-m` or heredoc `--stdin`); do not run `git add` or `git commit`.
- **Commits:** Concise lowercase Conventional Commits (`feat:`, `fix:`, `refactor:`, `chore:`, `docs:`, `test:`, `ci:`, `build:`), subject <= 50 characters, no trailing period.
- **Secrets & logs:** Never commit real Tailscale hostnames (`*.ts.net`), Gateway URLs, bootstrap tokens, device tokens, or private keys. Use `wss://example.tail0000.ts.net` and `REDACTED_TEST_TOKEN` in docs and tests. Diagnostics exports must log metadata only (never secrets, raw base64 images, or chat message text).

## Local commands

```bash
just build                                                # Unsigned iOS Simulator build
just test                                                 # Run OmarchikTests in an iOS Simulator
just destination='platform=iOS Simulator,id=<UDID>' build # Explicit simulator override
just ipa                                                  # Build unsigned Release build/Omarchik.ipa
just lint                                                 # SwiftLint (--strict)
just format                                               # Apply Xcode's bundled swift format in place
just format-check                                         # Verify Xcode's bundled swift format compliance
just clean                                                # Remove local DerivedData and build directories
```
