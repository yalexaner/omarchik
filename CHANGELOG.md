# Changelog

All notable changes to Omarchik are documented in this file.

## [1.4.1] - 2027-01-02

### Added
- Sticky bottom-follow in the chat transcript (`isFollowingBottom`) that arms on initial bottom open, tapping **Scroll to bottom**, or manually scrolling down to real bottom, disarms immediately on Send or genuine upward drags, and keeps streaming growth and short replies visible above the composer.
- Long-press menu on the recording bar's `✓` button (**Transcribe & Send**, plus VoiceOver custom action) with attempt-bound auto-send lifecycle safety and recovery.
- HTML `<details>` / `<summary>` parsing and interactive disclosures with slot-scoped expansion state and incremental streaming parity.
- Trailing horizontal scroll fade/tint cues on horizontally scrollable fenced code blocks and GFM tables.
- App-owned per-chat transcript UI state preservation (`ChatTranscriptUIStateManager`) across back/re-enter navigation, cleared on connection scope reset and incognito sessions.
- Persistent per-page full-screen image gallery (`ChatGalleryController`) with Frame-0 cached preview handoff, concurrent `selection ± 1` neighbor previews, active-only full-resolution pixel retention, double-tap `1× ↔ 2.5×` zoom, off-page zoom reset, `1×` vertical swipe-to-dismiss, and a `44×44` circular Liquid Glass close button.

### Changed
- Turn 2+ Send-to-top now animates smoothly into place and ratchets bottom scroll reserve down live during upward drags even while a run is active.
- Tapping Send now clears the composer and dismisses the keyboard immediately once synchronous store admission succeeds, queuing failed or inconclusive submissions safely in `Chat.restorableDrafts`.
- Raised composer input `maxHeight` to `240 pt`, improved enabled Dictate microphone icon contrast to `.primary`, removed the duplicate `ProgressView` spinner during **Transcribing…**, and hoisted a shared 3-slot `GlassEffectContainer` morph between the composer and recording bar.
- Expanded `.thinking` reasoning blocks now render formatted Markdown (`.workTrail` typography), and GFM table cells wrap cleanly within a `220 pt` max text width.
- Removed the redundant `bubble.left` circle icon on Chats list rows and added smooth opacity cross-fades when `New Chat` resolves to an auto-derived title.

### Fixed
- Eliminated `"Worked for"` / live trail / tool disclosure overlap during expand and collapse via `VerticalRevealLayout` + lazy `CollapsibleDisclosure` synchronized with UIKit batch updates on a `0.24 s` zero-bounce spring.
- Removed live status header double-dimming and retained the newest chronological live narration/reasoning line across `150 ms` empty clears until replaced or settled.
- Fixed user bubble collapse top-reveal and `UIContextMenuInteraction` lift dimming and outer-bounds clipping.
- Prevented trailing `model-fallback` operational notices from overwriting real chat previews in the Chats list while preserving freshness precedence for newer real or exact-template previews and consulting cached transcripts across normal cache lag.

## [1.4.0] - 2027-01-02

### Added
- Native batch voice dictation inside the chat composer using `AVFoundation` (16 kHz mono AAC `.m4a`) and direct HTTPS calls to Google's `gemini-transcribe-1` Interactions API (`store: false`, `background: false`).
- Isolated voice Keychain storage (`dev.yachmenev.omarchik.voice`), `VoiceSettingsSection` in Settings (API key, Smart Cleanup toggle, bounded Custom Vocabulary), and metadata-only voice diagnostics events.
- 3-slot Liquid Glass `VoiceRecordingBar`, `< 5 s` instant discard vs `5 s+` pause-and-confirm safety guard, failed-upload clip retention with **Retry**, caret-preserving UTF-16 text insertion, active-run **Stop response** pill, and incognito dictation exclusion.

## [1.3.0] - 2026-12-29

### Added
- UIKit diffable `UICollectionView` transcript architecture with hoisted `ChatTranscriptUIState`, borderless Liquid Glass soft scroll edges, zero-jump prepend anchoring, and consolidated collapsible user message bubbles.
- Cancellable Send-to-top viewport anchoring with `contentInset.bottom` reserve, composer-origin local send entrance, centered Liquid Glass **Scroll to bottom** pill, and Send ↔ Stop Liquid Glass morph.
- Incremental prefix-freezing GFM Markdown parsing with `ElementID` rebasing, live delimiter buffering, and word/cluster-paced streaming reveal (`StreamingRevealClock`).
- Memory-only optimistic local user turns with stable presentation IDs and explicit send outcome reconciliation.

### Fixed
- Hardened `AUTH_SCOPE_MISMATCH` (`Scope Upgrade Required`) handling, origin-scoped pending credential replacement markers, and request-scoped bootstrap token clearing.
- Fixed `ChatStore.open` / `restoreTranscript` races via open-generation and baseline-applied merging, staged empty `replace: true` clears before finalization, and surfaced operational notices outside the `"Worked for"` work trail.

## [1.2.0] - 2026-12-21

### Added
- Pinned `swift-markdown 0.9.0` and `HighlightSwift 1.2.0` for GFM tables, nested formatting, task checkboxes, and syntax-highlighted selectable code blocks.
- Requested and signed the `operator.admin` Gateway scope for owner-authored Dreaming turns.
- Compact minute-granularity session timestamps, multi-image attachment strips, and a swipeable full-screen image gallery.

### Fixed
- Suspended WebSocket connections in the background while preserving server retry backoff, shared keepalive and foreground pings per link, and completed each pong once.
- Cached decoded thumbnails off `@MainActor`, downloaded authenticated media in bounded chunks through one ephemeral session, and stabilized transcript tail following and assistant prose identity across finalization.

## [1.1.0] - 2026-12-19

### Added
- Read-only `OfflineChatCache` behind `ChatStore` using `chat.history` delta cursor catch-up (`delta` vs `windowReset`) with strict incognito exclusion.
- Multi-step assistant turn grouping (`ChatTurn`) with live one-line thinking/tool activity, collapsed `"Worked for Xs ›"` completed-turn disclosure, and `openclaw.nested-tool.v1` decoding.
- Native Markdown rendering, full-screen pinch-zoom image viewer, reading-column transcript layout, Liquid Glass capsule composer, and top-bar `ConnectionStatusPill`.

### Fixed
- Eliminated `seq`-gap `chat.history` thrash via coalesced per-session refreshes, authoritative terminal reply reconciliation, foreground liveness probing, and a `3 s` reconnect grace window.

## [1.0.0] - 2026-12-16

### Added
- Standalone OpenClaw Gateway protocol `4` WebSocket client with Ed25519 `v3` device identity signing, origin-scoped Keychain credentials, challenge/tick timeouts, and reconnect backoff.
- Connect / Settings sheet, Chats list, and Chat screen with live streaming, stop (`chat.abort`), older-history pagination, `PhotosPicker` + clipboard image paste (`ImageIO` downscaling, EXIF stripping, multi-image frame budgeting), and stable `idempotencyKey` retries.
- Built-in diagnostics ring writer (`2 MB` cap, 7-day pruning, strict metadata-only redaction) with one-tap Share Sheet export, app icon, Launch Screen, unsigned Release `.ipa` build recipe, and CI workflows.
