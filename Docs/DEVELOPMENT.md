# Working on Transcode

## Requirements

- macOS 26 or later on Apple silicon (arm64 only)
- Xcode 26 or later to build (this repo was built with Xcode 27 / Swift 6.4)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)

## Build and run

```bash
xcodegen generate
xcodebuild -scheme Transcode -configuration Release -destination 'platform=macOS,arch=arm64' -derivedDataPath build/DerivedData build
open build/DerivedData/Build/Products/Release/Transcode.app
```

`project.yml` is the source of truth. Don't edit `Transcode.xcodeproj` by hand.

## Test

```bash
Scripts/generate_fixtures.sh                               # synthesises test media into /tmp/TranscodeUITestFixtures
swift test --package-path TranscodeCore                    # engine: unit + real-encode integration tests
xcodebuild -scheme Transcode -destination 'platform=macOS,arch=arm64' test -only-testing:TranscodeTests   # app policy tests
xcodebuild -scheme Transcode -destination 'platform=macOS,arch=arm64' test -only-testing:TranscodeUITests # drives your screen
Scripts/check_policy.sh path/to/Transcode.app              # entitlements / usage keys / runtime audit
```

The UI tests take over the mouse and keyboard while they run, so run them when you're away from the machine.

## Benchmarks

```bash
swift run --package-path TranscodeCore -c release transcodectl bench
```

## Layout

| Path | What |
| --- | --- |
| `TranscodeCore/` | SwiftPM package: the engine (no UI), fixture generator, `transcodectl`, tests |
| `Transcode/` | SwiftUI app (MainActor by default): features, design system, App Intents |
| `TranscodeQuickAction/` | Finder Quick Action extension |
| `Scripts/` | build number, release, appcast, fixtures, policy check, string extraction |
| `Docs/` | [Architecture](ARCHITECTURE.md), [Capabilities](CAPABILITIES.md), Releasing, Environment |

## What it can and can't convert

See [Docs/CAPABILITIES.md](CAPABILITIES.md). In short: anything AVFoundation can open goes in; MP4, MOV, M4V, M4A, CAF, WAV, AIFF and ImageIO image formats come out. Transcode also writes MKV, FLAC, Opus (Ogg), M4B audiobooks and contact sheets. MKV, WebM, Ogg and FLV open too: Transcode reads them itself and rewraps them for macOS without re-encoding the video. WMV, VP8, Theora, DTS and similar formats can't be opened, because Transcode doesn't bundle third-party codecs. MP3 encoding isn't available; Transcode offers AAC instead.
