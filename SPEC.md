# Omarchik — v1 Specification

**Omarchik** is an independent, minimal, zero-dependency native SwiftUI iOS chat client for a self-hosted [OpenClaw](https://github.com/openclaw/openclaw) Gateway.

## 1. Product goals & scope

### Goals (v1)

- Replace the official OpenClaw iOS app for daily text + image chat with a fast, uncluttered native client.
- Zero third-party Swift dependencies — use only Apple system frameworks (`SwiftUI`, `UIKit`, `PhotosUI`, `Foundation`/`URLSession`, `CryptoKit`, `Security`, `OSLog`).
- Target modern Apple platforms: built with Xcode 27 (`iOS 27` SDK) with deployment target **iOS 26.0+** (Liquid Glass baseline; runs natively on iOS 27+ iPhones and local iOS 26.5+ simulators without legacy compatibility shims).
- Unsigned `.ipa` distribution (`CODE_SIGNING_ALLOWED=NO`) for external re-signing and sideloading.
- Keep a clean `ChatStore` boundary so a v1.1 read-only offline disk cache can be added without rewriting views or protocol code.

### Non-goals (v1)

- No Talk / voice mode, microphone capture, or speech synthesis.
- No device-node capabilities (camera capture, location, screen recording, canvas).
- No rich collapsible tool-call or thinking-block widgets in v1 (render plainly as readable text blocks).
- No offline send queue or local persistence in v1 (network-first; v1.1 adds read-only cache).
- No App Store submission or paid provisioning setup.

---

## 2. User experience (3 screens)

### 2.1 Connect / Settings sheet

- Presented automatically on first launch when no Gateway URL or saved device token exists; always reachable via the toolbar gear button in the Chats list.
- Fields & controls:
  - **Gateway URL:** `wss://...` endpoint (placeholder: `wss://example.tail0000.ts.net`), persisted in `UserDefaults`.
  - **Bootstrap Token:** Secure entry field used only during initial pairing; cleared from memory and never persisted once the Gateway issues a `deviceToken`.
  - **Connection Status:** Live indicator (`Disconnected`, `Connecting`, `Pairing Pending`, `Connected`, or explicit error message).
  - **Forget / Re-pair:** Deletes the Keychain `deviceToken` (and optionally rotates the device Ed25519 keypair) and returns to unauthenticated state.

### 2.2 Chats list

- Displays active chat sessions sorted by `lastInteractionAt` descending (title, single-line last message preview, relative timestamp).
- Filters out background noise (`excludeSubagents: true`, `excludeCron: true`, `excludeSystem: true`).
- Supports pull-to-refresh and a `+` toolbar button to start a new chat session.
- Tapping a row pushes the Chat screen for that `sessionKey`.

### 2.3 Chat screen

- Scrollable message list showing user messages (text + attached images) and assistant messages (text, thinking, and tool blocks rendered plainly).
- Live streaming assistant bubble while a run is active, with a compact one-line status indicator (e.g., `waiting_for_model`).
- Composer bar:
  - **Photo picker button** (`PhotosPicker`) for attaching one or more images from Photos.
  - **Multi-line input** built with a small `UIViewRepresentable` wrapper around `UITextView` (SwiftUI's `TextField` does not accept pasted images). Supports native iOS **Paste** for clipboard images (such as "Screenshot -> Copy & Delete -> Paste") and automatic multi-line height growth up to a capped maximum.
  - **Pending attachment strip:** Removable thumbnail preview chips above the text input before sending.
  - **Send / Stop button:** Sends the message + pending images when idle; switches to Stop (`chat.abort`) while an assistant run is active.

---

## 3. OpenClaw Gateway wire contract (`v2026.12.4`, protocol `4`)

All networking lives in a standalone Swift client layer (~300–500 lines) tested against an injected fake socket transport.

### 3.1 Transport & framing

- WebSocket over TLS (`URLSessionWebSocketTask`) speaking protocol version `4` (`minProtocol: 4`, `maxProtocol: 4`).
- Three JSON frame types:
  - Request: `{ "type": "req", "id": "<uuid>", "method": "<rpc>", "params": { ... } }`
  - Response: `{ "type": "res", "id": "<uuid>", "ok": true|false, "payload": ..., "error": ... }`
  - Event: `{ "type": "event", "event": "<name>", "payload": ..., "seq": <int?> }`

### 3.2 Handshake & Ed25519 device identity

- Generate a persistent Ed25519 signing key (`CryptoKit.Curve25519.Signing.PrivateKey`) stored in iOS Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`). Derive `deviceId` from the public key per Gateway specification.
- Client metadata uses the Gateway's closed schema enums:
  - `client.id`: `"openclaw-ios"`
  - `client.mode`: `"ui"`
  - `platform`: `"ios"`
  - `role`: `"operator"`
  - `scopes`: `["operator.read", "operator.write"]`
- Connection sequence:
  1. Open WebSocket and wait for `event: "connect.challenge"` carrying `nonce` and `ts`.
  2. Select the active auth secret: saved Keychain `deviceToken` if paired, otherwise the user-supplied bootstrap token.
  3. Sign the canonical pipe-delimited payload (`v2|deviceId|clientId|clientMode|role|scopes|signedAtMs|token|nonce`, or `v3` appending `|platform|deviceFamily`). **Invariant:** the `token` embedded in the signed payload MUST match the exact token sent in `connect.params.auth` (`auth.token` during first pairing; `auth.deviceToken` on reconnects), or the Gateway rejects with `device signature invalid`.
  4. Send `req` `connect`.
  5. On first pairing, the Gateway holds or reports pending approval until `openclaw devices approve` is executed on the server.
  6. On `hello-ok`, persist `auth.deviceToken` in Keychain and cache `policy` (`tickIntervalMs`, `maxPayload`, `policy.attachments.maxBytes`, `policy.attachments.maxImageBytes`).

### 3.3 v1 RPC surface

1. **`sessions.list`**:
   - Parameters: `excludeSubagents: true`, `excludeCron: true`, `excludeSystem: true`, `includeDerivedTitles: true`, `includeLastMessage: true`, `sortBy: "lastInteractionAt"`.
2. **`sessions.create`**:
   - Creates a new chat session (empty or seeded with an initial message + attachments).
3. **`chat.history`**:
   - Parameters: `sessionKey`, optional `limit` / `cursor`.
   - Decoder preserves cursor metadata (`delta` vs `reset`) so v1.1 offline catch-up can plug in cleanly.
4. **`chat.send`**:
   - Parameters: `sessionKey`, `message`, `idempotencyKey` (UUID per send attempt), and optional `attachments`:
     - Each image attachment: `{ "type": "image", "mimeType": "image/jpeg", "fileName": "...", "origin": "paste" | "file", "content": "<base64>", "sizeBytes": <int>, "width": <int>, "height": <int> }`.
   - On-device image pipeline downscales and JPEG-compresses images to stay under `min(policy.attachments.maxImageBytes ?? 5_000_000, floor((policy.maxPayload - 262_144) * 3 / 4))` so base64 framing never exceeds WebSocket frame limits.
5. **`chat.abort`**:
   - Parameters: `sessionKey`, optional `runId`, `userInitiated: true`.

### 3.4 Live streaming events

- Subscribe to `event: "chat"` frames and filter strictly by `sessionKey`.
- Handle all five states:
  - `status`: update transient run phase banner (e.g., `waiting_for_model`).
  - `delta`: append `deltaText`, or replace the in-progress buffer when `replace == true`.
  - `final`: commit the completed assistant message and clear streaming state.
  - `aborted`: finalize partial output as stopped and clear streaming state.
  - `error`: surface `errorMessage` inline and clear streaming state.

---

## 4. Architecture & seams

- **`Gateway/`**: Frame models, Ed25519 signer, Keychain credential store, `WebSocketTransport` protocol + `URLSessionWebSocketTransport`, `GatewayClient` actor managing handshake, heartbeat/ticks, request/response correlation, and event streams.
- **`Store/`**: `ChatStore` protocol (`sessions`, `messages(for:)`, `send(...)`, `abort(...)`, `refresh()`). v1 ships an in-memory `LiveChatStore` backed by `GatewayClient`; v1.1 can wrap it with a persistent read-only cache without touching SwiftUI views.
- **`Media/`**: Image downscaler, JPEG encoder, and size-budget calculator (pure value-type functions for deterministic unit tests).
- **`UI/`**: SwiftUI views (`RootView`, `SettingsSheet`, `SessionListView`, `ChatView`) and the minimal UIKit `PasteableTextView` wrapper for clipboard image paste.
- **`Support/`**: `Info.plist`, asset catalog, and OSLog categories.

---

## 5. Security & secret hygiene

- Never commit real server hostnames (personal `*.ts.net` addresses), Gateway bootstrap tokens, device tokens, or private keys.
- All credentials live exclusively in iOS Keychain (never in `UserDefaults` or OSLog messages).
- `.gitleaks.toml` enforces automated secret and personal Tailscale hostname scanning in CI.
