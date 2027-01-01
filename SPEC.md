# Omarchik — Specification (v1.4)

**Omarchik** is an independent, minimal native SwiftUI iOS chat client for a self-hosted [OpenClaw](https://github.com/openclaw/openclaw) Gateway.

## 1. Product goals & scope

### Goals

- Replace the official OpenClaw iOS app for daily text + image chat with a fast, uncluttered native client.
- Use Apple system frameworks, swift-markdown 0.9.0 for GitHub Flavored Markdown, and HighlightSwift 1.2.0 for code highlighting. The shared SwiftPM lockfile pins the transitive cmark-gfm dependency.
- Target modern Apple platforms: deployment target **iOS 26.0+** (Liquid Glass baseline), build SDK **Xcode 27 / iOS 27 SDK** (no legacy compatibility shims), and simulator testing on **iOS 26.5+** locally and the newest available **iOS 26.0+** simulator on GitHub's `xcode-27` runner (targeting iOS 27+ iPhones on device).
- Unsigned `.ipa` distribution (`CODE_SIGNING_ALLOWED=NO`) for external re-signing and sideloading.
- Built-in diagnostics log collection with one-tap Share Sheet export so device issues can be handed straight to a debugging agent.
- Read-only offline disk cache (`OfflineChatCache`) behind `ChatStore` using `chat.history` delta cursor catch-up, with strict incognito exclusion.
- Native batch voice dictation inside the chat composer using Apple `AVFoundation` capture and direct HTTPS calls to Google’s `gemini-transcribe-1` Interactions API (`POST /v1beta/interactions`), with zero additional third-party dependencies.

### Non-goals (v1.4)

- No live realtime Talk / voice call mode (`gemini-transcribe-live-1`), direct-send during recording, or speech synthesis.
- No device-node capabilities (camera capture, location, screen recording, canvas).
- No offline send queue (offline cache is strictly read-only; non-empty drafts stay mounted until reconnected, and optimistic local user turns are memory-only overlays never written to disk).
- No App Store submission or paid provisioning setup.
- Home-first navigation, inline approval UI, and the live reasoning redesign are deferred.

---

## 2. User experience (3 screens)

### 2.1 Connect / Settings sheet

- Presented automatically on first launch when no Gateway URL or saved device token exists; always reachable via the toolbar gear button in the Chats list.
- Connection controls:
  - **Gateway URL:** `wss://...` endpoint (placeholder: `wss://example.tail0000.ts.net`), normalized to `scheme://host[:port][/path]` (trimming trailing slashes and query/fragment) and persisted in `UserDefaults`.
  - **Gateway Token:** Secure entry field held in `GatewayClient` actor memory from Connect (never persisted to disk); only the request-scoped `AuthToken` is acquired for the short challenge/sign/send path. Settings clears its submitted `SecureField` copy on handoff or matching completion without erasing newer edits. A validated bootstrap `hello-ok` clears the actor's bootstrap copy even when the response omits/empties `deviceToken` or Keychain save fails; pending approval **Retry** and eligible pre-hello retries retain the actor copy until cleared or replaced.
  - **Connection Status:** Live indicator (`Disconnected`, `Connecting`, `Pairing Pending`, `Scope Upgrade Required`, `Connected`, or explicit error message) with manual **Retry** exclusive to pairing approval. When the Gateway rejects a device token with `AUTH_SCOPE_MISMATCH`, Settings guides the user through Gateway Token → Connect → approve if requested → Retry while preserving the device identity and preventing empty-token resubmission.
  - **Forget / Re-pair:** Deletes the origin's Keychain `deviceToken` and any pending replacement marker, clears scope-upgrade state, and purges offline cache while preserving the device Ed25519 identity.
  - **Credential Replacement:** Replacing credentials on an origin persists an origin-scoped pending replacement marker after purge and keeps offline cache access blocked until a matching endpoint and credential attempt succeeds. After a definitive pre-hello `AUTH_INVALID` on a bootstrap attempt, only a newly created pending marker is reverted; a subsequent explicit tokenless Connect requires a saved device token that remains eligible with no remaining pending replacement marker or scope block.
- Voice Dictation controls (`VoiceSettingsSection`, between `Gateway` and `Diagnostics`):
  - **Gemini API Key:** `SecureField` entry with **Save Key** and confirmation-guarded **Clear Key**, stored in a dedicated Keychain service (`dev.yachmenev.omarchik.voice`, account `gemini-api-key`, install sentinel `voice.install.initialized`) isolated from Gateway credentials so Gateway **Forget / Re-pair** never removes it while fresh reinstalls purge stale entries via `prepareInstall()`.
  - **Provisional evaluation controls** (isolated in `VoiceSettingsSection` and `VoicePreferencesStore` for clean later removal): **Smart Cleanup** toggle (`UserDefaults`, default ON = `smart` filler removal and punctuation cleanup; OFF = `verbatim`) and **Custom Vocabulary** multi-line field (`UserDefaults`, comma/newline-separated terms bounded to `1,000` terms and `32 KiB` UTF-8 bytes).
  - **Data-use notice:** Footer discloses that recorded audio and optional custom vocabulary are sent directly to Google Gemini (`gemini-transcribe-1`) with `store: false`, and that message drafts and photo attachments are never sent.
- Diagnostics controls:
  - **Export Logs:** Flushes the diagnostics writer, assembles `omarchik-diagnostics.txt`, and opens the iOS Share Sheet.
  - **Clear Logs:** Truncates retained diagnostics files so the user can start clean before reproducing an issue.

### 2.2 Chats list

- Displays active chat sessions sorted by `lastInteractionAt` descending. A compact timestamp sits at the right of the single-line title. The last-message preview occupies its own line.
- Timestamps refresh once a minute and use `now` under one minute, `3m` under one hour, `1h 19m` under one day (or `2h` on an exact hour), and `2d` under seven days. Older dates display as `Dec 12` in the same calendar year or `Dec 2025` in a prior year, localized to the device.
- Filters out background noise (`excludeSubagents: true`, `excludeCron: true`, `excludeSystem: true`).
- Supports pull-to-refresh and a `+` toolbar button to start a new chat session.
- Tapping a row pushes the Chat screen for that `sessionKey`.

### 2.3 Chat screen

- Scrollable reading-column transcript built from grouped `ChatTimelineItem` entries (`ChatTurn`):
  - **User messages:** Consolidated visible user text in one right-aligned pure-UIKit soft rounded bubble (`TranscriptUserCell` + `UserBubbleView`: `22 pt` continuous corner radius, subtle secondary fill, ~75% max width, no `"You"` label) with instant tap-to-toggle ~4-line collapse (`⌄`, synchronous width-locked measurement with locked collapsible width and fixed-frame cross-fading labels inside a top-pinned clip container, persisted in `ChatTranscriptUIState` across cell reuse/ACK/history, driven by one interruptible UIKit spring animation owner with minimal pill-aware viewport reveal), a single VoiceOver surface, a rounded `UIContextMenuInteraction` offering `"Copy"` and a provisional `"Select Text"` sheet (avoiding inline `.textSelection(.enabled)` gesture contention), and a lazy right-aligned `ChatImageStripView` host `4 pt` above when images exist.
  - **Optimistic local send:** Local sends appear immediately as a bounded, memory-only overlay outside `Chat.messages` (never serialized to disk; previews released on reconciliation, rollback, or reset), maintaining stable user and assistant presentation IDs across UUID, ACK alias, and history catch-up, with explicit separation of local encode/validation failure, definitive rejection, ambiguous post-dispatch outcomes, and stale-connection outcomes.
  - **Assistant turns:** Full-width reading column (`16 pt` horizontal padding, no `"Assistant"` label or card background). Contiguous same-`runId` rows (thinking, intermediate narration, tool calls/results, and nested tool activity) fold into one turn.
  - **Live streaming & completed-turn disclosure:** While a run is active, a compact tappable one-liner (`ProgressView` + non-regressing status progression: `"Preparing…"` → server phases → `"Working…"` after cleared tool steps or staged post-clear silence / `"Writing…"` during prose output, or explicit tool/thinking activity) expands to show live thinking/tool activity beside a `2 pt` guide rail, with streaming Markdown prose below. Presentation-only cleared-preamble projection stages each empty `replace: true` clear without advancing `stepRevision` or appending to `clearedPreambles` until post-clear prose, visible `.thinking`/`.tool` activity, or corroborated active-history reconciliation confirms an intermediate step (discarding uncorroborated staged steps and never fabricating fallback prose or narration work from an unconfirmed staged step), stripping confirmed earlier tool-step preambles from live aggregate replacements and pending terminal overlays while keeping raw wire buffers intact and falling back to raw output on history error or unconfirmed refresh. Once completed, intermediate work collapses behind a quiet `"Worked for Xs ›"` (computed from `finalMessage.recordTimestampMs - user.timestamp`, or step-count fallback at pagination boundaries) disclosure above the final reply. Operational and model-switch notices (`openclawDeliveryMirror.kind` and legacy equivalents) are excluded from the final reply and work trail and rendered visibly below the final reply outside `"Worked for Xs ›"`.
  - **Markdown & streaming reveal:** Parse GitHub Flavored Markdown off the main actor using incremental prefix-freezing with recursive `ElementID` coordinate rebasing, conservative full-parse fallback, and authoritative full parses on terminal/abort/replace transitions. Primary stream-context slots retain parsed output across same-turn terminal and history commits (inheriting non-zero step revisions on committed history and holding an active same-step empty clear in `ChatTranscriptUIState` for up to `150 ms`—cancelling immediately on terminal transition, next-step prose, live activity, or reset, and invalidating `"prose-0"` to `"Working…"` on expiry so pre-final empty clears never drop a frame or flash unstripped preambles) while independent per-block settled parsing prevents cross-block fence bleed and suppresses raw fallback flashes on live-to-terminal secondary slots. Render aligned scrollable tables, nested lists and quotes, task checkboxes, headings, horizontal rules, inline styles and links, and selectable fenced code; defer `HighlightSwift` until a fence closes or settles (preserving parsed code on copy, resetting copy confirmation after two seconds). A live delimiter buffer with a cancellable per-generation deadline withholds incomplete inline syntax (extending an idle-only hold for active `[label](url...` link destinations and never showing raw unfiltered fallback during live first parse), and a deterministic word/cluster-paced reveal (`StreamingRevealClock` + scoped `TextRenderer`) fades only the active trailing prose block—settling immediately on `final`/`abort` to restore `.textSelection(.enabled)` and bypassing under Reduce Motion or VoiceOver.
  - **Image attachments:** Group each message’s images 4 pt above its text. A single attachment uses a rounded preview. Multiple attachments use a horizontal strip with 140 pt tiles, 6 pt gaps, and a partial tile visible. User attachments align with the trailing bubble and assistant attachments with the leading reading column. The full-screen gallery starts on the tapped image and pages through its message’s attachments. Each selected page can load the original while retaining its thumbnail as a fallback and supports 1×–5× pinch zoom.
  - **Scrolling & send-to-top:** Rendered by a UIKit diffable `UICollectionView` (top-pinned width-locked `TranscriptRowCell` hosting controllers and pure-UIKit `TranscriptUserCell`s with `.enabled` self-sizing, coalesced non-animated layout flushes, passive straddling offset protection, and legal-range past-maximum clamping) with hoisted per-row state (`ChatTranscriptUIState`), borderless Liquid Glass soft scroll edges (`setContentScrollView` + `topEdgeEffect`/`bottomEdgeEffect`), pull-to-refresh, and measured composer `additionalSafeAreaInsets.bottom`. Reading is strictly manual (zero scroll-stealing during streaming or on completion): initial open, local send-to-top, and explicit pill jump are cancellable operations invalidated immediately by manual scrolling in either direction. Short chats open top-aligned with zero trailing reserve and bidirectional rubber-band bounce; long chats open at the real transcript bottom. Accepted sends resign composer first responder (while failed/ambiguous/stale outcomes preserve draft and focus), and focusing the composer while pinned at real bottom keeps the real bottom visible as the keyboard shrinks `bounds.height` without stealing scroll from mid-transcript readers. Turn 1 local sends add zero reserve and glide smoothly into view; Turn 2+ sends anchor the user bubble near the top via a single synchronous `contentInset.bottom` reserve (`bottomReserveInset`, kept strictly separate from `composerOcclusion` and `verticalScrollIndicatorInsets`) backed by a row-keyed `sendAnchor` that reconciles synchronously across tall-composer collapse, keyboard frame changes, and row growth/shrink, stays dormant at zero reserve while untouched, freezes reductions while actively scrolling, and ratchets/retires cleanly on post-completion manual scroll (or on scope reset/reopen, pill tap, anchor removal, or next send). A persistent UIKit Liquid Glass capsule button (`"Scroll to bottom"` + trailing `chevron.down`, `>= 44 pt` hit target pinned `12 pt` above the bottom safe area, hysteresis `show > 48 pt` / `hide <= 20 pt`, immediate hide on tap/send/bottom, shown only when real content extends below the viewport) halts momentum deceleration on first tap, clears any reserve, and jumps to the real transcript bottom. Loading earlier history preserves the reader’s position across self-sizing. Draft edits are confined to the composer.
- **Subtle status pill:** Compact Liquid Glass toolbar pill (`ConnectionStatusPill`) shown only when reconnecting or offline without shifting layout.
- **Liquid Glass composer bar:**
  - `.safeAreaInset(edge: .bottom)` `GlassEffectContainer` over a non-interactive full-width `systemBackground` backdrop with an `18 pt` top vertical fade band masking transcript bleed through side gutters and the bottom bezel, holding a circular **Photo picker button** (`PhotosPicker`, `origin: "file"`), clear-background **multi-line input** (`UI/PasteableTextView.swift`, with a native `secondaryLabel` `UILabel` placeholder, native iOS clipboard image paste `origin: "paste"`, ⌘V, accepted-send first-responder resignation, caret selection tracking + one-shot monotonic `VoiceSelectionRequest` UIKit selection placement inside `applyConfiguration(to:)` without mutating SwiftUI state during `updateUIView`, and no premature `UIPasteboard` reads) with a trailing **Dictate** microphone button inside the pill, removable pending attachment chips, and a circular **Send ↔ Stop button** (Liquid Glass morph via `glassEffectID` + atomic `.identity` symbol swap) preserving distinct `canSend` and `canStop` gates on `connectionState == .connected && !isProbing`.
  - **Voice dictation UX (`VoiceRecordingBar`):** Tapping **Dictate** (disabled during `chat.sending`, while a non-idle/failed clip exists, or in incognito sessions via `ChatStore.isIncognito`, covering both non-cacheable key patterns and Gateway `incognito: true` flags; prompting **Open Settings** when no Gemini API key is saved or mic permission is denied) resigns composer focus via a separate `micFocusResignToken` (preserving `draftGeneration` and in-flight image pastes) and replaces the composer row with a 3-slot Liquid Glass recording bar (`[ × ] [ Waveform + timer ] [ ✓ ]`, `44×44 pt` circular controls and `22 pt` center pill; static red dot + `"Recording"` under Reduce Motion; `"Captured · m:ss"` when finalized by background/interruption/navigation; `"Transcribing…"` spinner while uploading). Always returns transcribed text into the editable composer draft before sending. While `chat.run != nil` during active dictation, a compact red Liquid Glass `"Stop response"` pill appears above the bar so `store.abort` stays reachable.
  - **Recording safety guards & insertion:** Tapping `×` discards immediately under `5 s`, or freezes active duration, pauses recording, and confirms `Discard` / `Continue` at `5 s+` (cancelling an in-flight upload retains a `5 s+` clip in `.failed` state and discards `< 5 s`). On transcription failure, the composer restores with a Liquid Glass recovery bar above it showing the safe error message, **Retry** (reading the latest Keychain key, disabled while `chat.sending`), **Settings** shortcut on `401`/`403`/missing-key/ambiguous-`400`, and `×` Discard (`5 s+` guard). Completed transcripts wait in `.readyToInsert(clip:, transcript:)` until a mounted matching composer with `!chat.sending` commits the draft on `@MainActor` outside `updateUIView` and calls `confirmInsertionCommitted()`, which deletes the local `.m4a`. Insertion aligns UTF-16 ranges on composed-character boundaries with smart spacing (`VoiceTextInsertion`) and reuses a captured full selection range only when both per-mount `draftInstanceID` and `textRevision` match and the range is valid; otherwise it inserts at a valid zero-width caret or appends at end without deleting highlighted text.
  - Stays mounted during the 3 s reconnect grace window (paused while the app is backgrounded so screen lock/unlock never tears down the composer before foreground recovery), whenever a draft is non-empty, or whenever voice dictation is active/holding a clip (`hasActiveDictation`); collapses to a quiet `"Offline · Read-only"` footer only when offline past grace in the foreground with an empty draft and idle dictation.

---

## 3. OpenClaw Gateway wire contract (`v2026.12.4`, protocol `4`)

The Swift Gateway client accepts an injected WebSocket transport for tests. The checked-in fixtures are redacted frames captured from an isolated running `v2026.12.4` Gateway.

### 3.1 Transport & framing

- WebSocket over TLS (`URLSessionWebSocketTask`) speaking protocol version `4` (`minProtocol: 4`, `maxProtocol: 4`).
- **Receive message size:** Set `task.maximumMessageSize` to `max(policy.maxPayload, 32 * 1024 * 1024)` (initial default **32 MiB** before the first `receive()`, raised again if `hello-ok.policy.maxPayload` is larger). Apple's default 1 MiB cap would break `chat.history` pages containing images.
- Keep `receive()` re-armed after every delivered message until the socket closes or is cancelled.
- Encode outgoing JSON with `JSONEncoder` using `.withoutEscapingSlashes` so base64 `/` characters do not expand to `\/`.
- Three JSON frame types:
  - Request: `{ "type": "req", "id": "<uuid>", "method": "<rpc>", "params": { ... } }`
  - Response: `{ "type": "res", "id": "<uuid>", "ok": true|false, "payload": ..., "error": ... }`
  - Event: `{ "type": "event", "event": "<name>", "payload": ..., "seq": <int?> }`
  - These examples show the v1 subset; decoders must ignore unknown or optional upstream fields.

### 3.2 Handshake, Ed25519 identity & Keychain scoping

Verified against upstream `openclaw/openclaw@v2026.12.4` (`DeviceIdentity.swift`, `device-auth.ts`, `frames.ts`):

- **Device keypair:** Generate a persistent Ed25519 signing key (`CryptoKit.Curve25519.Signing.PrivateKey`) stored in iOS Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`).
- **Exact encodings:**
  - `deviceId`: 64-character lowercase hex `SHA-256` digest of the raw 32-byte Ed25519 public key (`publicKey.rawRepresentation`).
  - `device.publicKey`: unpadded **base64url** (`+` -> `-`, `/` -> `_`, `=` stripped) of the raw 32-byte public key.
  - `device.signature`: unpadded **base64url** of the raw 64-byte Ed25519 signature over the UTF-8 bytes of the canonical payload string.
- **Canonical signing payload (`v3`):**
  - `v3|<deviceId>|<clientId>|<clientMode>|<role>|<scopes>|<signedAtMs>|<token>|<nonce>|ios|`
  - `scopes`: comma-separated (`"operator.read,operator.write,operator.admin"`).
  - `signedAtMs`: integer milliseconds taken from `connect.challenge` `ts` (avoids client clock-skew rejections).
  - `token`: exact active auth secret (`""` if none). **Invariant:** send **exactly one** auth field per `connect` frame — `auth.token` during initial pairing with the Gateway shared token, or `auth.deviceToken` on paired reconnects — and embed that exact same value in the signed payload, or the Gateway rejects with `device signature invalid`.
- **Client metadata (closed schema enums):**
  - `client.id`: `"openclaw-ios"`, `client.mode`: `"ui"`, `client.platform`: `"ios"`, `client.version`: app `MARKETING_VERSION`.
  - `role`: `"operator"`, `scopes`: `["operator.read", "operator.write", "operator.admin"]`. The admin scope grants the paired device expanded Gateway authority and lets OpenClaw treat Omarchik turns as owner-authored for Dreaming. If a previously paired device token lacks the requested scopes, the Gateway returns `AUTH_SCOPE_MISMATCH` (`connectionCanRetry == false`), surfacing `Scope Upgrade Required` in Settings so the user can re-authorize with the Gateway Token while preserving device identity.
- **`device` object in `connect.params`:**
  - `{ "id": deviceId, "publicKey": base64url(pub32), "signature": base64url(sig64), "signedAt": signedAtMs, "nonce": nonce }`.
- **Handshake flow:**
  1. Open WebSocket and wait for `event: "connect.challenge"` (`nonce`, `ts`), with a **10 s** challenge timeout (30 s overall handshake timeout).
  2. Use the in-memory Gateway token held in `GatewayClient` actor memory when the user explicitly supplies one (`auth.token`), acquiring only the request-scoped `AuthToken` for the short challenge/sign/send path. Otherwise use the saved Keychain token for the current origin (`auth.deviceToken`) if credential eligibility checks pass (no unresolved origin-scoped pending replacement marker or scope block). After a definitive pre-hello `AUTH_INVALID` on a bootstrap attempt, only a newly created pending marker is reverted; a subsequent explicit tokenless Connect requires a saved device token that remains eligible with no remaining pending replacement marker or scope block.
  3. Sign the `v3` payload and send `req` `connect`.
  4. If the Gateway responds with a pairing-pending state/error, transition UI to `Pairing Pending` (stopping automatic retries while keeping the actor's bootstrap token for manual **Retry** after `openclaw devices approve`). If the Gateway responds with `AUTH_SCOPE_MISMATCH`, transition to `Scope Upgrade Required` before recording rejection and stop automatic retries until a valid Gateway Token is supplied. Because the initial Gateway token is never persisted to disk, force-quitting while approval is pending requires re-entering it.
  5. On `hello-ok`, cache `hello-ok.policy` (`tickIntervalMs`, `maxPayload`, `maxBufferedBytes`, `attachments.maxBytes`, `attachments.maxImageBytes`). A validated bootstrap `hello-ok` always clears the bootstrap token from actor memory, requires a nonempty `hello-ok.auth.deviceToken`, saves it to the origin-scoped Keychain record, and clears the pending replacement marker; if that bootstrap token is missing or empty, or saving it fails, the client stays disconnected and retains the marker. A valid device handshake rotates the origin-scoped Keychain `deviceToken` only when `hello-ok.auth.deviceToken` is nonempty and keeps its existing stored token absent rotation; if a rotation save fails, the client stays disconnected.
- **Keychain scoping & reinstall/re-signing behavior:**
  - Key `deviceToken` records by normalized Gateway origin (`scheme://host[:port]`) so switching URLs never sends a token to the wrong server.
  - Because iOS Keychain survives app deletion while `UserDefaults` does not, detect a fresh install via a `UserDefaults` install sentinel and purge stale Keychain credentials on first launch.
  - Re-signing an unsigned `.ipa` under a different signing team / application-identifier prefix changes the app's Keychain access group; stored keys and tokens will not carry over and the device will simply re-pair once.

### 3.3 Connection lifecycle & recovery

- **Background suspension:** On a SwiftUI `.background` transition, close the WebSocket and fail pending RPCs. On `.active`, resume eligible connections, preserving any server retry deadline. Pairing-pending and terminal failures remain stopped until explicit action.
- **Foreground liveness probe & grace UI:** When a connection is already present and SwiftUI `scenePhase` becomes `.active`, avoid tearing down healthy sockets unconditionally: skip probing and emit `.foregroundAlive` if an inbound server frame arrived within `<2 s`, immediately restart if `lastFrame` age is `>= tickDeadline`, and otherwise send a single coalesced liveness ping with a `2.5 s` timeout guarded by `(generation, link.id, nonce)` using independent unstructured actor tasks (never hanging on an uncooperative `sendPing`). Any fresh inbound frame supersedes probe failure and delivers `.foregroundAlive`; pong never mutates `lastFrame` (preserving the server-frame watchdog). Mutating RPCs (`chat.send`, `chat.abort`, `sessions.abort`, `sessions.create`) are gated while probing. Transient `.connected -> .connecting` drops activate a `3 s` reconnect grace window in the UI (paused while backgrounded and resumed on foreground activation).
- **Keepalive & dead-link detection:** Send an outbound WebSocket ping every **15 s**. Keepalive and the foreground probe share one in-flight ping per link. Completion and cancellation use the same one-shot continuation. Treat the link as dead if no server tick/frame arrives within **2× `policy.tickIntervalMs`** (with a 30 s floor).
- **Pending RPC continuations:** On any socket close or transport error, immediately fail every in-flight `CheckedContinuation` with a cancellation/disconnect error — never leave callers suspended indefinitely.
- **State catch-up & run reconciliation:** Non-chat/tool events legitimately advance `seq`, so clients must **not** treat non-contiguous `seq` jumps as gaps or refetch `chat.history` per jump. Instead, apply strict per-run monotonic deduplication (`event.seq <= stream.sequence`), coalesce per-session `chat.history` refreshes (at most one in-flight + one trailing OR-merged intent), reconcile completed replies using authoritative terminal predicates (`role == "assistant"`, `stopReason != "toolUse"`, primary `__openclaw.runId` match with explicit mismatch vetoing legacy fallback), and catch up on reconnect or foreground epoch via `chat.history` delta cursors (falling back to a full replacing `.tail` on `windowReset` or schema upgrade).
- **Read-only offline cache:** `OfflineChatCache` persists non-incognito sessions, transcripts (`schemaVersion = 3`, `.completeFileProtection`, stored under `Caches/`, 32 MiB oldest-mtime LRU trim, cursor clearing on trim), and image thumbnails scoped by origin + full URL digest; incognito sessions (by key pattern or `incognito: true` flag) are strictly excluded and purged on flag. Optimistic local user turns are kept strictly in memory outside `Chat.messages` and are never written to disk. Opening a chat tracks open generation and baseline readiness so cached baseline merges safely into live/run-only state without clobbering newer history or live runs.
- **Backoff termination:** Use bounded exponential backoff for transient network drops, but **stop reconnecting** on non-retryable auth/protocol errors (invalid signature, revoked token, unsupported protocol version) and surface the error in the Connect / Settings sheet.

### 3.4 RPC surface

1. **`sessions.list`**:
   - Parameters: `excludeSubagents: true`, `excludeCron: true`, `excludeSystem: true`, `includeDerivedTitles: true`, `includeLastMessage: true`, `sortBy: "lastInteractionAt"`.
2. **`sessions.create`**:
   - Creates an empty chat session with an idempotency key held across retries. The composer sends the first message separately.
3. **`chat.history`**:
   - Supports four page modes (`HistoryPage`): `.tail` (`sessionKey`, `offset: 0`, `limit: 40`), `.older(cursor)` (`sessionKey`, `cursor`, `limit: 40`), `.offset(offset)` (`sessionKey`, `offset`, `limit: 40`), and `.delta(cursor)` (`sessionKey`, `cursor`).
   - On reconnect or foreground catch-up, prefers `.delta(cursor)` when a valid cursor is present and falls back to a full replacing `.tail` on `windowReset` (invalidating cursors immediately before fallback) or cache schema upgrade. Tail responses also restore the current run and its buffered text.
   - Image history fetches authenticated same-origin media using the scoped device token in two variants: `.thumbnail` (`8 MiB` ceiling, cached in `OfflineChatCache` for non-incognito sessions) for inline previews and `.original` (`32 MiB` ceiling) on demand for the selected gallery page. Both variants use the source message ID and a shared ephemeral HTTP session that rejects redirects and enforces byte ceilings as chunks arrive.
4. **`chat.send`**:
   - Parameters: `sessionKey`, `message`, `idempotencyKey`, and optional `attachments`:
     - **`idempotencyKey`:** Generate one UUID per logical outgoing user message and reuse that exact key on every retry of that message (never regenerate per attempt).
     - **Draft & outcome handling:** The composer clears the draft only on a matching `.accepted` outcome. Ambiguous post-dispatch outcomes (cancellation, timeout, or disconnect after dispatch) reconcile through coalesced `chat.history` on the current or next link without auto-resending (preserving the same `idempotencyKey` UUID if the user explicitly retries unchanged), while stale-connection outcomes surface an explicit disconnect error without clearing the draft.
     - Each image attachment: `{ "type": "image", "mimeType": "image/jpeg", "fileName": "...", "origin": "paste" | "file", "content": "<base64>", "sizeBytes": <int>, "width": <int>, "height": <int> }`.
   - **Image pipeline & multi-image budget (`Media/`):**
     - Decode and downscale via `ImageIO` (`CGImageSourceCreateThumbnailAtIndex` with `kCGImageSourceCreateThumbnailWithTransform: true`) so full multi-megapixel images are never loaded uncompressed into RAM, EXIF orientation is applied, and EXIF/GPS metadata is stripped when writing JPEG bytes.
     - Per-attachment decoded ceiling: `min(policy.attachments.maxImageBytes ?? 5_000_000, policy.attachments.maxBytes ?? 5_000_000)`.
     - Combined frame budget across all `N` attachments in one `chat.send`: `sum(ceil(sizeBytes / 3) * 4) <= max(0, (policy.maxPayload ?? 10_485_760) - 262_144 - messageUTF8Bytes)`. If a batch still cannot fit within the frame budget after minimum quality/dimension bounds, surface an explicit validation error before sending.
5. **`chat.abort`**:
   - Parameters: `sessionKey`, optional `runId`, `userInitiated: true`.
   - Use the `chat.send` run ID or a matching chat event. When history identifies a recovered run as session-abortable, use `sessions.abort` for that session.

### 3.5 Live streaming events

- Subscribe to `event: "chat"` frames and filter strictly by `sessionKey`.
- Handle all five states:
  - `status`: update transient run phase banner (e.g., `waiting_for_model`).
  - `delta`: append `deltaText`, or replace the in-progress buffer when `replace == true`.
  - `final`: commit the completed assistant message and clear streaming state.
  - `aborted`: finalize partial output as stopped and clear streaming state.
  - `error`: surface `errorMessage` inline and clear streaming state.

---

## 4. Voice dictation (`gemini-transcribe-1`)

### 4.1 Audio capture & lifecycle (`VoiceAudioRecorder`, `VoiceDictationController`, `VoiceDictationManager`)

- **Audio format & storage:** `@MainActor` `AVAudioRecorder` writes 16 kHz mono AAC 32 kbps `.m4a` clips under `tmp/OmarchikVoice/`, setting and verifying `FileProtectionType.completeUntilFirstUserAuthentication` on both the directory and each recorder-created clip. `OmarchikApp.init()` runs `VoiceAudioRecorder.cleanupOrphanedRecordings()` once at launch before any current-process clip is created.
- **Permissions & audio session:** Uses `AVAudioApplication.shared.recordPermission` / `requestRecordPermission()` (`NSMicrophoneUsageDescription` in `Info.plist`) guarded by per-attempt `attemptID: UUID` tokens so concurrent taps or stale permission results cannot revive cancelled capture. Configures `AVAudioSession` with `.record`, `.default`, and `[.allowBluetoothHFP]`, releasing the session one-shot with `.notifyOthersOnDeactivation`.
- **Metering, duration bounds & finalization:** Polls metering at ~15 Hz (`66 ms`), normalizing `-55...-4 dBFS` into `0...1`. Freezes active duration across foreground `pause()`/`resume()` (reserved for the foreground `5 s+` Discard dialog), discards clips under `0.4 s` locally (`"Recording too short."`), and auto-stops + transcribes at `600 s`. On SwiftUI `.background`, `AVAudioSession.interruptionNotification` `.began`, `mediaServicesWereResetNotification`, `ChatView` `.onDisappear`, or failed `record()` resume on `Continue`, capture finalizes one-shot via `stop()` and validates readability via `AVAudioFile(forReading:)` before entering `.pausedCaptured(clip:)` (deleting unusable files and surfacing a capture error instead).
- **Scoping & incognito policy:** App-owned `VoiceDictationManager` keys controllers by `(connectionVersion, sessionKey)` so transient Settings/gallery sheets and accidental back-navigation retain pending clips while the app stays open, whereas `ChatStore.resetChats()` (`onConnectionScopeReset`) immediately cancels uploads and deletes clips for prior Gateway scopes. Voice dictation is disabled in incognito sessions (`ChatStore.isIncognito`, matching both non-cacheable key patterns via `OfflineChatCache.isCacheable` and Gateway `incognito: true` flags) at both the composer UI and inside `VoiceDictationController` before creating a recording file and before every upload (Done, auto-stop, Retry); late incognito discovery via `ChatStore.recordIncognitoFlags(_:)` (`onIncognitoSessionsRecorded`) immediately purges affected clips.

### 4.2 Gemini Interactions API contract (`GeminiTranscribeClient`, `VoiceURLSessionTransport`)

- **Endpoint & request payload:** Direct HTTPS `POST https://generativelanguage.googleapis.com/v1beta/interactions` with headers `Content-Type: application/json`, `Accept: application/json`, and `x-goog-api-key: <key>`, encoded off `@MainActor` with `JSONEncoder` (`.withoutEscapingSlashes`) as:
  - `model`: `"gemini-transcribe-1"`
  - `store`: `false` (strict privacy invariant — never silently dropped on server rejection)
  - `background`: `false`
  - `input`: `[{ "type": "audio", "mime_type": "audio/m4a", "data": "<base64>" }]`
  - `generation_config.transcription_config`: `{ "mode": "smart" | "verbatim", "custom_vocabulary": [...] }` (`custom_vocabulary` omitted when empty; capped at `1,000` terms and `32 KiB` UTF-8 bytes)
- **Transport & resource bounds:** Dedicated ephemeral `URLSessionDataDelegate` (`httpShouldSetCookies = false`, `urlCredentialStorage = nil`, `urlCache = nil`) that rejects all HTTP redirects (`completionHandler(nil)`), uses `60 s` request / `90 s` resource timeouts, cancels the underlying `URLSessionDataTask` on Swift task cancellation, and enforces `20 MiB` raw audio file, `32 MiB` encoded JSON request body, and `2 MiB` declared + cumulative response byte caps.
- **Strict completion predicate & error mapping:** Succeeds only on HTTP `2xx` with `status == "completed"` and non-blank ordered text joined from `steps` where `type == "model_output"` and `content` items have `type == "text"`. Retains the local `.m4a` clip on `incomplete`, `in_progress`, `requires_action`, `requires_continuation`, `failed`, `cancelled`, malformed JSON, or blank completed text (`"No speech detected."`). Maps HTTP `401`/`403` and invalid-key `400` bodies to `.unauthorized`, `408` to `.timeout`, `413` to `.tooLarge`, `429` to `.rateLimited`, other `4xx` to `.clientError`, and `5xx` to `.serverError`. Live server acceptance (`store: false` + `background: false`, inline `audio/m4a`, silence/invalid-key envelopes, real latency) remains pending verification on a physical iPhone / live API probe before shipping.

---

## 5. Built-in diagnostics & log export

Designed for fast agent-assisted debugging straight from the phone:

- **Storage & retention:**
  - Two-file size-capped ring (`diagnostics.log` + `diagnostics-previous.log`, **1 MB each = 2 MB max**) under `Application Support/Diagnostics/` (never `Caches/`, which iOS evicts under storage pressure).
  - **7-day age pruning:** On launch and rotation, drop any rotated file older than 7 days and prune entries older than 7 days so overnight or weekend bugs survive while stale history stays bounded.
  - Single actor owns file append, rotation, pruning, and snapshot reads, fed by a synchronous lock-protected mailbox so `flush()` before export acts as a strict ordering fence.
- **Strict allowlist redaction policy (safe to paste to any agent):**
  - **Allowed fields only:** App launch/foreground/background, connection state transitions, handshake phase, RPC method + duration + error domain/code, `event: "chat"` state/`seq`/byte counts, image downscale dimensions & byte budgets, paste/picker outcome codes, metadata-only voice dictation events (`voice phase=...` with `duration_ms`, `audio_bytes`, `mode`, `vocab_count`, `http_status`, `latency_ms`, and allowlisted `error` category), and short correlation tags (e.g., 8-hex-char HMAC/SHA-256 keyed with a per-install random salt stored in `Application Support`) for host and session grouping.
  - **Excluded everywhere:** Raw `sessionKey` (may contain contact IDs), session titles and message previews, attachment `fileName`, raw `NSError` descriptions or server `errorMessage` text (which can include URLs or user content), Gateway hostnames/URLs, tokens, Gemini API keys, Ed25519 keys, raw base64 image or audio data, temporary audio file paths, dictated transcript text, custom vocabulary terms, and chat message bodies.
- **Export format:**
  - Single plain-text file (`omarchik-diagnostics.txt`, overwritten on each export) starting with a metadata header (app version/build, iOS version, device model, export UTC timestamp), followed by retained generations oldest-first, handed to the iOS Share Sheet.

---

## 6. Architecture & seams

- **`App/`**: `OmarchikApp.swift` entry point, launch-time voice orphan cleanup, dependency wiring (Gateway, Store, Voice), `scenePhase` observation.
- **`Gateway/`**: Frame models, Ed25519 signer, parameterized Keychain credential store (`dev.yachmenev.omarchik.gateway` for origin-scoped Gateway credentials), `WebSocketTransport` protocol + `URLSessionWebSocketTransport`, `GatewayClient` actor.
- **`Voice/`**: `VoicePreferences` (`VoicePreferencesStore` on dedicated Keychain service `dev.yachmenev.omarchik.voice`), `GeminiTranscribeClient` + `VoiceHTTPTransport` (`VoiceURLSessionTransport`), `VoiceTextInsertion`, `VoiceAudioRecorder`, `VoiceDictationController`, and `(connectionVersion, sessionKey)`-scoped `VoiceDictationManager`.
- **`Store/`**: `@MainActor` `@Observable` `ChatStore` (`ChatStoreSync`, `ChatHistoryStore`, `ChatTranscript`, `ChatTurn`/`ChatTurnBuilder`, plus scope-reset and late-incognito callbacks) backed by `GatewayClient` and the actor-isolated read-only `OfflineChatCache`.
- **`Media/`**: `ImageIO` thumbnail downscaler, EXIF-stripping JPEG encoder, and combined multi-image frame budget calculator (pure functions for deterministic unit tests).
- **`Diagnostics/`**: `DiagnosticsSink`, actor-backed `DiagnosticsFileWriter` (2 MB ring + 7-day pruning), safe structured event formatter (including metadata-only `DiagnosticEvent.voice`), and `DiagnosticsExport` assembler.
- **`UI/`**: SwiftUI views (`RootView`, `SettingsSheet`, `VoiceSettingsSection`, `ChatView`, `ChatComposerView`, `VoiceRecordingBar`, `ChatMessageView`, `ChatImageStripView`, `ChatTurnWorkView`, `ChatMarkdownView`/`ChatMarkdownParser`/`ChatMarkdownIncremental`/`ChatMarkdownPresentation`/`StreamingMarkdownBuffer`, `StreamingReveal`, `FullScreenChatImage`, `ConnectionStatusPill`, `SessionTimestamp`), UIKit transcript collection controller & cells (`ChatTranscriptCollectionView`, `ChatTranscriptScrollView`, `ChatTranscriptHostedRows`, `ChatTranscriptCells`, `ChatTranscriptUserCell`, `UserBubbleView`, `ChatTranscriptAnchor`, `ChatTranscriptKeyboardAnchor`, `ChatTranscriptUIState`, `ChatTranscriptScrollModel`), and `PasteableTextView` (`UITextView` wrapper for clipboard image paste, caret tracking, one-shot post-dictation selection application, and accepted-send keyboard dismissal).
- **`Support/`**: `Info.plist` (including `NSMicrophoneUsageDescription`), `Assets.xcassets` for the icon and launch background, and `OSLog` categories.

---

## 7. Security & secret hygiene

- Never commit real server hostnames (personal `*.ts.net` addresses), Gateway bootstrap tokens, device tokens, Gemini API keys, or private keys.
- All persisted credentials live exclusively in iOS Keychain (`dev.yachmenev.omarchik.gateway` for Gateway identity/device tokens; `dev.yachmenev.omarchik.voice` for the Gemini API key; the initial Gateway token stays in memory only — never in `UserDefaults`, diagnostics logs, or `OSLog`).
- `.gitleaks.toml` enforces automated secret and `*.ts.net` Tailscale hostname scanning in CI.
