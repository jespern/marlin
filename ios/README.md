# Marlin for iOS & iPadOS

Native SwiftUI client for Marlin. Zero external dependencies — built purely on Apple's SDK (`SwiftUI`, `Network`, `Foundation`, `Security`, `AVFoundation`, `PhotosUI`).

## What it does

- **Bonjour LAN discovery (`_marlin._tcp`)**: automatically finds Macs running Marlin on your Wi-Fi with live session counts and connects over LAN first, falling back to your configured remote HTTPS host when away.
- **Native device pairing**: enter the 6-digit code from `/web pair`; Marlin stores the device Bearer token in the iOS Keychain.
- **Universal iPhone & iPad**: `NavigationSplitView` sidebar on iPad + hardware keyboard shortcuts (`Cmd+N` new session, `Cmd+K` switch host, `Cmd+.` interrupt, `Cmd+Shift+S` live shell, `Cmd+1..9` jump to session).
- **Full session UX**: live streaming markdown, coloured monospace `+/-` diffs, collapsible tool groups, inline image viewing (`/blob`), photo attachments (`PhotosPicker`), voice dictation (`AVAudioRecorder` → `/transcribe`), inline approvals and `ask_user` prompts, queued messages with cancel, slash-command autocomplete.
- **Live `!!` shell**: renders Marlin's `/shell` WebSocket SGR frame stream with a touch terminal accessory bar (`Esc`, `Tab`, `Ctrl`, arrows).

## Host setup for LAN Bonjour discovery

To connect directly over local Wi-Fi without going through a tunnel, bind Marlin's web bridge on your LAN interface in `~/.config/marlin/config.toml` and enable it:

```toml
[web]
listen = "0.0.0.0:7373"
hosts = ["victory.local", "marlin.example.com"]
```

Then run `/web enable` and `/web pair` in Marlin. The daemon advertises `web_port` and `web_host` in its `_marlin._tcp` Bonjour TXT record automatically.

## Building & running

Requires Xcode 16+ (tested with Xcode 27.2 / iOS 27.2 SDK) and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```bash
# Run from the repository root on macOS
swift test --package-path ios/MarlinCore
zig build test

# Generate Marlin.xcodeproj and open in Xcode
cd ios && xcodegen generate && open Marlin.xcodeproj
```

The suites share [daemon events](../src/testing/fixtures/ios_events.ndjson)
and [client actions](../src/testing/fixtures/ios_actions.ndjson). When
changing the protocol, generate events with Zig's `proto.encode` and actions
with Swift's `ClientMessage.encode()`. Run both suites to check what each
side sends and how its peer reads the fields.

Select your Apple Developer Team in Signing & Capabilities and run on your iPhone or iPad.
