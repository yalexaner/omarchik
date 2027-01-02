# Omarchik — Roadmap

Each phase uses small, reviewable Conventional Commits. Release revisions require `just lint`, `just format-check`, `just build`, `just test`, and `just ipa`.

## Phase 0 — Project scaffold & CI

- [x] Initialize colocated `jj` + `git` repository with MIT license, personal author config, tool configs, and secret scanning rules.
- [x] Author `SPEC.md`, `ROADMAP.md`, and `AGENTS.md`.
- [x] Hand-authored `Omarchik.xcodeproj` (iOS 26.0+ deployment target, Xcode 27 SDK, zero external packages, `Config/*.xcconfig`).
- [x] Minimal compiling SwiftUI shell (`OmarchikApp`, `RootView`) and Apple `Testing` smoke test target (`OmarchikTests`).
- [x] Add GitHub Actions workflows: `ci.yml` (`gitleaks` on `ubuntu-latest`; SwiftLint, format check, simulator build & tests on `xcode-27`) and manual `build-ipa.yml` (`workflow_dispatch`, unsigned `.ipa` artifact).
- [x] Verify `ci.yml` and `build-ipa.yml` on GitHub for the Phase 0 commit `334a4a53`.

## Phase 1 — Standalone Gateway v4 client & live fixture check

- [x] Capture redacted frames from an isolated running OpenClaw 2026.12.4 Gateway and add the protocol 4 fixtures.
- [ ] Upgrade the home Gateway for the device acceptance check.
- [x] Frame codec (`req` / `res` / `event`, `.withoutEscapingSlashes`) and strict protocol v4 models (`connect`, `hello-ok`, `sessions.list`, `sessions.create`, `chat.history`, `chat.send`, `chat.abort`, `event: "chat"`).
- [x] Ed25519 identity manager (`CryptoKit`, SHA-256 hex `deviceId`, unpadded base64url public key/signature) + origin-scoped Keychain storage (`Security`) with reinstall cleanup and an in-memory fake store for unit tests.
- [x] `WebSocketTransport` protocol + `URLSessionWebSocketTransport` (32 MiB+ `maximumMessageSize`, 15 s keepalive ping).
- [x] `GatewayClient` actor: challenge-response handshake, exact-token signing invariant, challenge/tick timeouts, pending continuation failure on disconnect, `deviceToken` rotation, backoff stopping on auth errors, `scenePhase` reconnect hook, and `AsyncStream` event broadcast.
- [x] Unit tests against a fake socket and golden fixtures covering handshake payload + public-key signature verification, `deviceToken` reconnect/rotation, disconnect continuation failure, `replace: true` streaming deltas, `seq` gaps, and error/abort transitions.

## Phase 2 — Diagnostics, Connect sheet & Chats list

- [x] `Diagnostics/` module: `DiagnosticsFileWriter` (2 MB size-capped 2-file ring in `Application Support/Diagnostics/` + 7-day pruning), metadata-only redaction, and `DiagnosticsExport` plain-text assembler with unit tests.
- [x] `@MainActor` `@Observable` `ChatStore` surface for connection state, sessions, transcripts, streaming, sending, and stopping with an in-memory implementation.
- [x] Connect / Settings sheet (Gateway URL, in-memory bootstrap token, live connection & `Pairing Pending` state, Forget / Re-pair, Export Logs via Share Sheet, Clear Logs).
- [x] Chats list screen (`sessions.list` filtered for human chats, pull-to-refresh, `+` new chat flow, empty/error states).

## Phase 3 — Chat screen, streaming & image attachments

- [x] Chat transcript view rendering user text/images and assistant text/thinking/tool blocks plainly, with older-history pagination and reconnect history catch-up.
- [x] Live streaming bubble with one-line status indicator, `runId` tracking, and Stop (`chat.abort`) action.
- [x] On-device `ImageIO` thumbnail downscaling + EXIF-stripping JPEG encoder + combined multi-image frame budget calculator (`Media/`) with unit tests verifying `maxImageBytes`, `maxBytes`, and `maxPayload` bounds.
- [x] Composer bar with `PhotosPicker`, pending thumbnail chips, stable per-message `idempotencyKey` reuse across retries, and `UI/PasteableTextView` supporting native iOS **clipboard image paste** (`UTType.image`, `paste(itemProviders:)`, ⌘V, no premature clipboard reads).

The implementation checkboxes indicate code present in the checkout. Physical iPhone acceptance is pending.

## Phase 4 — Live device verification & unsigned IPA

- [ ] End-to-end pairing, chat, streaming, pasted screenshot, abort, background/foreground reconnect, and diagnostics export test on an iOS 27+ iPhone against the upgraded OpenClaw `v2026.12.4` Gateway.
- [ ] Confirm SwiftUI scene-lifecycle compliance on iOS 27 SDK on-device (`INFOPLIST_KEY_UIApplicationSceneManifest_Generation = YES` is configured in Phase 0; on-device launch verification per Apple TN3187 stays in Phase 4).
- [x] Add `Assets.xcassets` (`ASSETCATALOG_COMPILER_APPICON_NAME`), app icon asset, and Launch Screen polish.
- [x] Run lint, format check, simulator build, and the 10-test suite for v1.
- [x] Exercise WSS pairing, Keychain reconnect, session switching, streaming, two pasted images, history image retrieval, Stop, and diagnostics export on the iOS 26.5 simulator against an isolated OpenClaw 2026.12.4 Gateway on Linux.
- [x] Build and verify the unsigned Release IPA locally.
- [ ] Re-sign the release IPA and verify installation and launch on the iPhone.

## Phase 5 — v1.1 runtime fixes, offline cache & chat UX

- [x] Fix `seq`-gap `chat.history` thrash and coalesce per-session refreshes (`RefreshIntent`, bounded reconnect follow-up, `chat.send` `logicalID` aliasing).
- [x] Add foreground liveness probe (`<2 s` freshness skip, `2.5 s` non-blocking ping probe, `isProbing` mutating RPC gating) and `3 s` reconnect grace UI.
- [x] Decode `__openclaw.runId`, `recordTimestampMs`, `stopReason`, and defensive `openclaw.nested-tool.v1` metadata; reconcile replies with authoritative terminal predicates and bounded `completedRunIDs` / `finishedReplies`.
- [x] Read-only offline cache (`OfflineChatCache`, `schemaVersion = 2`, strict incognito exclusion/purge) behind `ChatStore` using `chat.history` delta cursor catch-up (`delta` vs `windowReset`).
- [x] Multi-step turn grouping (`ChatTurn`) with live one-line thinking/tool activity and collapsed `"Worked for Xs ›"` completed-turn disclosure with vertical guide rail.
- [x] Native zero-dependency block + inline Markdown (`ChatMarkdownView`) with copyable fenced code blocks and full-screen pinch-zoom image viewer (`FullScreenChatImage`).
- [x] Reading-column transcript layout, Liquid Glass capsule composer (`GlassEffectContainer`), and subtle top-bar connection status pill (`ConnectionStatusPill`).
- [ ] Physical iPhone acceptance pass for v1.1 (multi-step `openclaw.nested-tool.v1` layout, live streaming activity blocks, and iOS 27 Liquid Glass visual tuning).

## Phase 6 — v1.2 stability and chat polish

- [x] Pin swift-markdown 0.9.0 and HighlightSwift 1.2.0 with a shared SwiftPM lockfile.
- [x] Request and sign the `operator.admin` scope for owner-authored Dreaming turns.
- [x] Complete each pong once, share keepalive and foreground pings per link, and suspend sockets in the background while preserving server backoff.
- [x] Isolate composer state, throttle tail following, preserve assistant prose identity through finalization, and add a scroll-to-bottom control.
- [x] Cache decoded thumbnails off the main actor, fetch media in bounded chunks through one ephemeral session, and reduce disk cache bookkeeping.
- [x] Render GFM tables, nested formatting, task lists, and selectable highlighted code.
- [x] Display compact minute-granularity session timestamps, image strips, and a swipeable full-screen gallery.
- [ ] Verify keyboard streaming, cold chat open, scroll behavior, gallery paging and zoom, and lock/unlock on a physical iPhone.
- [ ] Re-sign and install the v1.2 IPA. Re-approve device pairing and complete the owner’s Dec 16–19 Dreaming backfill after merge.

## Phase 7 — v1.3 transcript reliability, send-to-top & streaming polish

- [x] Distinguish `AUTH_SCOPE_MISMATCH` (`Scope Upgrade Required`) with Settings upgrade guidance, coordinate origin-scoped pending replacement markers with offline cache eligibility, and acquire only request-scoped `AuthToken` for challenge/sign/send while clearing actor bootstrap memory on validated bootstrap `hello-ok` (even on missing/empty token or save failure).
- [x] Fix `ChatStore.open` / `restoreTranscript` race via open-generation + baseline-applied merging, and add memory-only optimistic local user turns with stable presentation IDs and explicit send outcomes.
- [x] Replace SwiftUI transcript scrolling with a UIKit diffable `UICollectionView` (`UIHostingConfiguration` rows), hoisted `ChatTranscriptUIState`, borderless Liquid Glass soft edges, measured composer insets, zero-jump prepend anchoring, and cancellable manual-reading scroll policy.
- [x] Add cancellable send-to-top viewport anchoring with shrink-safe footer spacer retirement, composer-origin local send cell float (with Reduce Motion bypass), centered Liquid Glass `"Scroll to bottom"` pill (`48 pt` / `20 pt` hysteresis), and Send ↔ Stop Liquid Glass morph.
- [x] Add incremental prefix-freezing GFM Markdown with recursive `ElementID` rebasing, fence-closed `HighlightSwift` eligibility, live delimiter buffering with cancellable deadlines, word/cluster-paced streaming reveal (`StreamingRevealClock` + `TextRenderer`), and consolidated collapsible user message bubbles.
- [ ] Physical iOS 27 iPhone acceptance pass for v1.3 (scroll/blank timing, soft edges, interactive keyboard dismissal, send-to-top float feel, streaming reveal pacing, VoiceOver, and scope-upgrade flow).

## Phase 8 — v1.4 voice dictation (`gemini-transcribe-1`)

- [x] Parameterize `KeychainCredentials` for an isolated voice Keychain service (`dev.yachmenev.omarchik.voice`, install sentinel `voice.install.initialized`), add metadata-only `DiagnosticEvent.voice` telemetry, and implement `VoicePreferencesStore` (Keychain API key + isolated provisional `Smart Cleanup` toggle and bounded `Custom Vocabulary` field), `GeminiTranscribeClient` + `VoiceURLSessionTransport` (`POST /v1beta/interactions`, `store: false`, `background: false`, redirect denial, request/response byte caps, strict completion predicate), and `VoiceTextInsertion` UTF-16 caret insertion with unit tests.
- [x] Add `NSMicrophoneUsageDescription`, implement `VoiceAudioRecorder` (16 kHz mono AAC `.m4a` under `tmp/OmarchikVoice/` with `.completeUntilFirstUserAuthentication`, launch orphan sweep, `AVAudioApplication` permission, `.record` + `.allowBluetoothHFP`, ~15 Hz metering, frozen active duration, `0.4 s` / `600 s` bounds, and one-shot `stop()` finalization + audio readability validation) and `(connectionVersion, sessionKey)`-scoped `VoiceDictationController` / `VoiceDictationManager` (`< 5 s` instant discard vs `5 s+` pause-and-confirm, failed-upload clip retention + Retry, `.readyToInsert` commit handoff, controller-enforced incognito gate) with unit tests.
- [x] Integrate 3-slot Liquid Glass `VoiceRecordingBar` (`[ × ] [ Waveform + timer ] [ ✓ ]`), Reduce Motion rendering, `"Stop response"` pill during active assistant runs, failed-upload recovery bar (Retry / Settings / Discard), `VoiceSettingsSection` in `SettingsSheet`, `PasteableTextView` selection tracking + one-shot monotonic `VoiceSelectionRequest`, `ChatComposerView` `draftInstanceID` + `textRevision` Retry safety (preserving selected newer draft text), `ChatStore` scope-reset/incognito callbacks, and UI integration tests.
- [x] Update `SPEC.md` and `ROADMAP.md` for v1.4 batch voice dictation.
- [ ] Physical iOS 27 iPhone acceptance pass for v1.4:
  - [ ] Live `gemini-transcribe-1` `POST /v1beta/interactions` probe (`store: false`, `background: false`, inline `audio/m4a`, silence and invalid-key error envelopes) and real latency check.
  - [ ] Multilingual RU+EN code-switched dictation in both `Smart Cleanup` (ON) and `Verbatim` (OFF) modes, plus `Custom Vocabulary` biasing.
  - [ ] 3-slot Liquid Glass recording bar geometry and inset stability in Light/Dark mode, Dynamic Type, Reduce Motion, and VoiceOver.
  - [ ] Both recording safety guards: `< 5 s` instant `×` discard vs `5 s+` pause-and-confirm `Discard`/`Continue`, and Airplane Mode failed-upload clip retention + **Retry** recovery (including updating an invalid API key in Settings and retrying without losing the clip).
  - [ ] Caret-preserving insertion on multilingual/emoji drafts (preserving highlighted newer text on Retry) alongside pending photo attachments and active-run `"Stop response"` abort access.
  - [ ] Incoming phone call / screen lock / app background capture finalization (`.pausedCaptured`), force-quit orphan cleanup on next launch, and AirPods Bluetooth HFP capture with background audio handoff/resume.
  - [ ] Dedicated Keychain survival across Gateway **Forget / Re-pair**, incognito session dictation block, and `omarchik-diagnostics.txt` metadata-only redaction verification.

## Phase 9 — v1.4.1 bugfixes and daily-use polish

- [x] Add explicit sticky bottom-follow (`isFollowingBottom`, armed on bottom open, `"Scroll to bottom"` tap, or genuine downward scroll to real bottom; disarmed on Send or genuine upward drag), smooth animated Turn 2+ Send-to-top (`450 ms` completion watchdog), and live upward-drag downward `bottomReserveInset` ratcheting + immediate past-real-bottom `sendAnchor` retirement during active runs.
- [x] Fix `"Worked for"` / live / tool disclosure overlap with `VerticalRevealLayout` + lazy `CollapsibleDisclosure` on a synchronized `0.24 s` zero-bounce spring, remove live status header double-dimming, retain the newest chronological live narration/thinking line (`liveRetainedSteps`, FIFO-bounded) after `150 ms`, add user bubble collapse top-reveal and opaque unclipped `UIContextMenuInteraction` preview, and preserve per-chat UI state & viewport/follow intent across back/re-enter via `ChatTranscriptUIStateManager`.
- [x] Clear the composer and dismiss the keyboard immediately on Send after synchronous `ChatStore.admitSend(...)` staging with typed queued `Chat.restorableDrafts` recovery (`.unsent` vs immutable original-UUID `.inconclusiveAmbiguous` retry), raise composer `maxHeight` to `240 pt`, raise active mic contrast to `.primary`, add long-press `✓` → **Transcribe & Send** with attempt-bound `autoSendAttemptID`, remove duplicate `"Transcribing…"` spinner, and hoist a shared 3-slot `GlassEffectContainer` morph.
- [x] Render Markdown inside expanded `.thinking` steps (`.workTrail` typography), wrap GFM table cells (`MaxWidthCappedLayout`, `220 pt` max cell width) with trailing horizontal overflow fade/tint cues on wide tables and code blocks, and parse/render HTML `<details>`/`<summary>` blocks with slot-scoped disclosure state and incremental split parity.
- [x] Refactor full-screen image gallery (`ChatGalleryController` + persistent `ChatGalleryPage` / `ZoomableChatImage`, `SynchronizedImageCache`, concurrent `selection ± 1` previews, active-only `3,072 px` retention, double-tap zoom, `1×` vertical swipe-to-dismiss, `44×44` circular glass close button), remove Chats list `bubble.left` circle icons, filter `model-fallback` session previews via `ChatPreviewResolver`, smooth `New Chat` → derived title opacity cross-fade, add `CHANGELOG.md`, and release `1.4.1`.
- [ ] Physical iOS 27 iPhone acceptance pass for v1.4.1:
  - [ ] 120 Hz ProMotion sticky bottom-follow, short-reply visibility above the composer, simultaneous software keyboard hide + tall-composer collapse + animated Send-to-top glide, and active-run upward-drag reserve release.
  - [ ] User bubble `UIContextMenuInteraction` lift & dimming contrast in Light/Dark mode on short and tall bubbles (evaluate `UIEditMenuInteraction` fallback if needed), `"Worked for"` expand/collapse cadence, and back/re-enter state preservation.
  - [ ] Long-press `✓` → **Transcribe & Send** circular Liquid Glass menu feel, hoisted 3-slot composer ↔ recording bar morph, and `240 pt` composer ergonomics with software keyboard.
  - [ ] Horizontal scroll cue contrast in Light/Dark mode, full-screen gallery 120 Hz opening/paging/zoom/vertical-dismiss feel, and live OpenClaw `v2026.12.4` Gateway `sessions.list` fallback notice filtering.

## Phase 10 — Deferred follow-ups

- [ ] Home-first launch into `agent:main:main` with secondary Chats sheet.
- [ ] Compaction boundary dividers in the transcript.
- [ ] Inline exec approval UI (`operator.approvals`).
- [ ] Live reasoning and tools redesign, follow-up steer and queue, chat info and management controls.
- [ ] QR and Bonjour pairing.
- [ ] Live realtime voice call (`gemini-transcribe-live-1`) and removal of provisional Voice Settings evaluation controls (`Custom Vocabulary`, optionally `Smart Cleanup`) after owner evaluation.
