<p align="center">
  <a href="https://macloving.app/apps/transcode"><img src="Docs/icon.png" width="128" height="128" alt="Transcode app icon"></a>
</p>

<h1 align="center">Transcode for Mac</h1>

<p align="center"><strong>Convert video, audio and images fast, on Apple's own engines.</strong></p>

<p align="center">
  <img alt="macOS: 26+" src="https://img.shields.io/badge/macOS-26%2B-1f6feb">
  <img alt="Mac: Apple silicon" src="https://img.shields.io/badge/Mac-Apple%20silicon-444">
  <img alt="License: GPL-3.0" src="https://img.shields.io/badge/License-GPL--3.0-2ea043">
  <img alt="Price: Free" src="https://img.shields.io/badge/Price-Free-8957e5">
</p>

<p align="center">
  <a href="https://macloving.app/download/transcode"><strong>Download</strong></a> ·
  <a href="https://macloving.app/apps/transcode">Website</a> ·
  <a href="#features">Features</a> ·
  <a href="#questions">Questions</a> ·
  <a href="https://macloving.app/support">Support</a>
</p>

Get any clip to the size or format you need in a couple of clicks, with the option to trim and clean it up first.

<!-- screenshot: Docs/screenshot-light.png and Docs/screenshot-dark.png go here once they exist -->

## What it does

Transcode is a media converter for your Mac. Drop files or folders on its window, Dock icon, menu bar icon or a Finder Quick Action, pick a preset, and it does the rest with the hardware built into your Mac.

It's for anyone who just needs a video to fit a chat limit, and for people who care about codecs and HDR and want every setting within reach. It only offers what your Mac can actually do, and says plainly when a file can't be opened.

Use it to:

- Make a clip small enough to send
- Open files macOS won't play on its own
- Pull the audio out of a video, or put an audiobook together
- Rescue a noisy recording or soft footage

## Features

- **Target size:** Pick 8, 25, 50, 60, 100 or 500 MB, or your own, and it works out the settings to land under it.
- **Presets:** Ready-made choices for the web, social apps, Apple devices, audio, images and pro formats.
- **Formats in and out:** Reads MKV, WebM, Ogg and FLV, and writes MP4, MOV, MKV, FLAC, Opus, M4B and more.
- **Edit without an editor:** Trim, cut sections, change speed, fade, fix audio sync, watermark or split into parts.
- **Full inspector:** Codec, quality, HDR, crop, subtitles, chapters and metadata, with a before-and-after comparison.
- **On-device AI:** Upscaling, smooth slow motion, noise reduction and voice isolation, where your Mac supports them.
- **Hardware fast:** Goes straight from hardware decode to hardware encode, with no pixel copies when no filter is on.
- **Shortcuts actions:** Convert files, make a video under a size, extract audio or rewrap from the Shortcuts app.

## Install

1. [Download Transcode](https://macloving.app/download/transcode) from macloving.app.
2. Open the disk image and drag Transcode to Applications.
3. Open it. Transcode checks macloving.app for updates and installs them when you agree.

The download is signed and notarized by Apple. It's free, with no Macloving account.

## Requirements

- macOS 26 or later
- A Mac with Apple silicon

### Permissions

| Permission | Why |
| --- | --- |
| Notifications, optional | Only if you ask to be told when conversions finish. |

## Privacy

- **Network:** Only checks macloving.app for updates.
- **Your data:** Your files are converted on your Mac and never uploaded. Presets and your queue stay on your Mac.
- **AI:** AI upscaling, frame interpolation, noise reduction and voice isolation run on your Mac with processors built into macOS; nothing is sent to an AI service. macOS may download Apple's own upscaling model the first time you use full quality.

Read the full [privacy policy](https://macloving.app/privacy).

## Questions

### Can it save MP3 files?

No. macOS can read MP3 but has no encoder for it, so Transcode offers AAC instead. FLAC and Opus are there too.

### Can it make GIFs or contact sheets?

Yes. It writes GIF, animated PNG and animated HEIC, plus contact sheets: a grid of frames with timestamps.

### What if the hardware encoder can't handle a job?

The job stops with a clear message and offers a retry with the software encoder. It never switches to a slow encode without asking.

## Build from source

You need Xcode 27 or later.

```bash
git clone https://github.com/maclovingapp-org/Transcode.git
cd Transcode
open Transcode.xcodeproj
```

Pick the **Transcode** scheme, choose your own team under Signing & Capabilities, and press Run.

[Docs/DEVELOPMENT.md](Docs/DEVELOPMENT.md) explains how the code is laid out and tested.

## Help and contributing

- Found a bug or have an idea? [Open an issue](https://github.com/maclovingapp-org/Transcode/issues).
- Want to send a change? Read [CONTRIBUTING.md](CONTRIBUTING.md) first.
- Found a security problem? Please report it privately. [SECURITY.md](SECURITY.md) explains how.

## More free Mac apps from Macloving

- [Diet Image](https://github.com/maclovingapp-org/DietImage): Make images smaller without making them worse.
- [LyricVdo](https://github.com/maclovingapp-org/LyricVdo): Turn a song, its words and a few pictures into a lyric video.
- [Metadata Kit](https://github.com/maclovingapp-org/MetadataKit): Fix the dates on your photos and videos, in batches.
- [Pixelift AI](https://macloving.app/apps/pixeliftai): Makes photos and videos larger and sharper with AI models that run on your Mac's GPU.

See [all apps](https://macloving.app/apps).

## License

Transcode is released under the [GPL-3.0 license](LICENSE). Third-party parts keep their own licenses.

The Macloving and Transcode names, logos and icons are not covered by that license. Please use your own if you publish a changed version.

© 2026 Macloving, a Space Cherries LLC product.
