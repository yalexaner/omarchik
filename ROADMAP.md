# Omarchik — Roadmap

Each phase lands as small, reviewable Conventional Commits directly on `master` (per v1 workflow). Every phase must pass `just lint`, `just format-check`, `just build`, and `just test`.

## Phase 0 — Project scaffold & CI (scaffold & manual IPA verified; CI hardening pending push)

- [x] Initialize colocated `jj` + `git` repository with MIT license, personal author config, tool configs, and secret scanning rules.
- [x] Author `SPEC.md`, `ROADMAP.md`, and `AGENTS.md`.
- [x] Hand-authored `Omarchik.xcodeproj` (iOS 26.0+ deployment target, Xcode 27 SDK, zero external packages, `Config/*.xcconfig`).
- [x] Minimal compiling SwiftUI shell (`OmarchikApp`, `RootView`) and Apple `Testing` smoke test target (`OmarchikTests`).
- [x] Add GitHub Actions workflows: `ci.yml` (`gitleaks` on `ubuntu-latest`; SwiftLint, format check, simulator build & tests on `xcode-27`) and manual `build-ipa.yml` (`workflow_dispatch`, unsigned `.ipa` artifact).
- [ ] Verify `ci.yml` and `build-ipa.yml` green on GitHub after CI hardening push.

## Phase 1 — Standalone Gateway v4 client & live fixture check

- [ ] Upgrade self-hosted OpenClaw Gateway to `v2026.12.4` and capture one redacted live exchange (`connect.challenge`/`hello-ok`, `sessions.list`, `chat.history`, and `event: "chat"`) as golden unit-test fixtures so the codec is verified against real frames early.
- [ ] Frame codec (`req` / `res` / `event`, `.withoutEscapingSlashes`) and strict protocol v4 models (`connect`, `hello-ok`, `sessions.list`, `sessions.create`, `chat.history`, `chat.send`, `chat.abort`, `event: "chat"`).
- [ ] Ed25519 identity manager (`CryptoKit`, SHA-256 hex `deviceId`, unpadded base64url public key/signature) + origin-scoped Keychain storage (`Security`) with reinstall cleanup and an in-memory fake store for unit tests.
- [ ] `WebSocketTransport` protocol + `URLSessionWebSocketTransport` (32 MiB+ `maximumMessageSize`, 15 s keepalive ping).
- [ ] `GatewayClient` actor: challenge-response handshake, exact-token signing invariant, challenge/tick timeouts, pending continuation failure on disconnect, `deviceToken` rotation, backoff stopping on auth errors, `scenePhase` reconnect hook, and `AsyncStream` event broadcast.
- [ ] Unit tests against a fake socket and golden fixtures covering handshake payload + public-key signature verification, `deviceToken` reconnect/rotation, disconnect continuation failure, `replace: true` streaming deltas, `seq` gaps, and error/abort transitions.

## Phase 2 — Diagnostics, Connect sheet & Chats list

- [ ] `Diagnostics/` module: `DiagnosticsFileWriter` (2 MB size-capped 2-file ring in `Application Support/Diagnostics/` + 7-day pruning), metadata-only redaction, and `DiagnosticsExport` plain-text assembler with unit tests.
- [ ] `@MainActor` `@Observable` `ChatStore` surface (`connectionState`, `sessions`, `createSession`, `messages`, `loadOlderMessages`, `streamingState`, `send`, `abort`, `refreshSessions`) and in-memory `LiveChatStore`.
- [ ] Connect / Settings sheet (Gateway URL, in-memory bootstrap token, live connection & `Pairing Pending` state, Forget / Re-pair, Export Logs via Share Sheet, Clear Logs).
- [ ] Chats list screen (`sessions.list` filtered for human chats, pull-to-refresh, `+` new chat flow, empty/error states).

## Phase 3 — Chat screen, streaming & image attachments

- [ ] Chat transcript view rendering user text/images and assistant text/thinking/tool blocks plainly, with older-history pagination and reconnect history catch-up.
- [ ] Live streaming bubble with one-line status indicator, `runId` tracking, and Stop (`chat.abort`) action.
- [ ] On-device `ImageIO` thumbnail downscaling + EXIF-stripping JPEG encoder + combined multi-image frame budget calculator (`Media/`) with unit tests verifying `maxImageBytes`, `maxBytes`, and `maxPayload` bounds.
- [ ] Composer bar with `PhotosPicker`, pending thumbnail chips, stable per-message `idempotencyKey` reuse across retries, and `UI/PasteableTextView` supporting native iOS **clipboard image paste** (`UTType.image`, `paste(itemProviders:)`, ⌘V, no premature clipboard reads).

## Phase 4 — Live device verification & unsigned IPA

- [ ] End-to-end pairing, chat, streaming, pasted screenshot, abort, background/foreground reconnect, and diagnostics export test on an iOS 27+ iPhone against the upgraded OpenClaw `v2026.12.4` Gateway.
- [ ] Confirm SwiftUI scene-lifecycle compliance on iOS 27 SDK on-device (`INFOPLIST_KEY_UIApplicationSceneManifest_Generation = YES` is configured in Phase 0; on-device launch verification per Apple TN3187 stays in Phase 4).
- [ ] Add `Assets.xcassets` (`ASSETCATALOG_COMPILER_APPICON_NAME`), app icon asset, and Launch Screen polish.
- [ ] Verify unsigned Release `.ipa` build (`just ipa` and GitHub Actions `build-ipa.yml`) installs and launches cleanly on-device via external re-signing service.

## Phase 5 — v1.1 follow-ups (deferred)

- [ ] Read-only offline cache behind `ChatStore` using `chat.history` cursor catch-up (`delta` vs `reset`).
- [ ] Collapsible thinking and tool-call message blocks.
- [ ] Markdown code-block copy and full-screen image viewer.
