# Omarchik — Roadmap

Each phase lands as small, reviewable Conventional Commits directly on `master` (per v1 workflow). Every phase must pass `just lint`, `just format-check`, `just build`, and `just test`.

## Phase 0 — Project scaffold & CI (complete)

- [x] Initialize colocated `jj` + `git` repository with MIT license, tool configs, and secret scanning rules.
- [x] Author `SPEC.md`, `ROADMAP.md`, and `AGENTS.md`.
- [x] Hand-authored `Omarchik.xcodeproj` (iOS 26.0+ deployment target, Xcode 27 SDK, zero external packages, `Config/*.xcconfig`).
- [x] Minimal compiling SwiftUI shell (`OmarchikApp`, `RootView`) and Apple `Testing` smoke test target (`OmarchikTests`).
- [x] GitHub Actions workflows: `ci.yml` (gitleaks, SwiftLint, format check, simulator build & tests on `xcode-27`) and manual `build-ipa.yml` (unsigned `.ipa` artifact).

## Phase 1 — Standalone Gateway v4 client

- [ ] Frame codec (`req` / `res` / `event`) and strict protocol v4 models (`connect`, `hello-ok`, `sessions.list`, `sessions.create`, `chat.history`, `chat.send`, `chat.abort`, `event: "chat"`).
- [ ] Ed25519 identity manager (`CryptoKit`) + Keychain storage (`Security`) with in-memory fake store for unit tests.
- [ ] `WebSocketTransport` protocol + `URLSessionWebSocketTransport` implementation.
- [ ] `GatewayClient` actor: challenge-response handshake, exact-token signing invariant, reconnect backoff, tick handling, RPC request/response matching, and `AsyncStream` event broadcast.
- [ ] Unit tests against a fake socket covering handshake signing, reconnect with `deviceToken`, `replace: true` streaming deltas, session filtering, and error/abort transitions.

## Phase 2 — Connect sheet & Chats list

- [ ] `ChatStore` protocol and in-memory `LiveChatStore`.
- [ ] Connect / Settings sheet (Gateway URL, one-time bootstrap token, live connection state, Forget / Re-pair).
- [ ] Chats list screen (`sessions.list` filtered for human chats, pull-to-refresh, `+` new chat flow, empty/error states).

## Phase 3 — Chat screen, streaming & image attachments

- [ ] Chat transcript view rendering user text/images and assistant text/thinking/tool blocks plainly.
- [ ] Live streaming bubble with one-line status indicator and Stop (`chat.abort`) action.
- [ ] On-device image downscaling + JPEG budget encoder (`Media/`) with unit tests verifying `maxImageBytes` and `maxPayload` bounds.
- [ ] Composer bar with `PhotosPicker`, pending thumbnail chips, and `UITextView` wrapper supporting native iOS **clipboard image paste** (`origin: "paste"` vs `origin: "file"`).

## Phase 4 — Live Gateway verification & unsigned IPA

- [ ] End-to-end pairing and chat test against upgraded self-hosted OpenClaw `v2026.12.4` Gateway (verify one live `chat.history` payload, streaming reply, pasted screenshot, and abort).
- [ ] App icon asset and Launch Screen polish.
- [ ] Verify unsigned Release `.ipa` build (`just ipa` and GitHub Actions `build-ipa.yml`) installs cleanly via re-signing service on iOS 27+ iPhone.

## Phase 5 — v1.1 follow-ups (deferred)

- [ ] Read-only offline cache behind `ChatStore` using `chat.history` cursor catch-up (`delta` vs `reset`).
- [ ] Collapsible thinking and tool-call message blocks.
- [ ] Markdown code-block copy and full-screen image viewer.
