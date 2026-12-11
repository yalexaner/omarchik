# Omarchik

Omarchik is an independent native SwiftUI client for daily text and image chats with your self-hosted [OpenClaw](https://github.com/openclaw/openclaw) Gateway. It supports chat history, streaming replies, stopping a run, attaching photos, and pasting screenshots from the iOS clipboard.

## v1 status

v1 has passed the iOS simulator suite and an integration run against an isolated OpenClaw 2026.12.4 Gateway. The unsigned IPA has been built and checked locally. Installation and launch on a physical iPhone are pending. See [the roadmap](ROADMAP.md) and [the v1 specification](SPEC.md).

## Install and connect

1. Build the unsigned IPA with `just ipa` or download the artifact from the manual **Build IPA** GitHub workflow.
2. Re-sign the IPA and install it on your iPhone. The app supports iOS 26 and later. The release acceptance check targets iOS 27.
3. In Omarchik, enter your Gateway’s trusted `wss://` URL and Gateway token, then tap **Connect**.
4. If the app shows **Pairing Pending**, run `openclaw devices list` and `openclaw devices approve <request-id>` on the Gateway host. Return to Omarchik and tap **Retry**.
5. Open an existing chat or tap **New Chat**. Use **Add Photos** to attach images, or copy a screenshot and choose **Paste** in the message field.

Omarchik stores the paired device token in iOS Keychain. Use **Settings → Forget / Re-pair** to replace it. **Settings → Export Logs** opens the share sheet with a diagnostics report that contains only operational metadata.

## Development

Use macOS with Xcode 27+, `just`, `swiftlint`, Python 3, and an iOS 26+ simulator runtime. The device IPA build requires no simulator. The app uses Apple system frameworks.

```bash
just lint          # Run SwiftLint
just format-check  # Check Swift formatting
just build         # Build the simulator app
just test          # Run the simulator tests
just ipa           # Write build/Omarchik.ipa
```

[MIT License](LICENSE)
