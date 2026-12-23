# What can Transcode convert?

Transcode uses only the media engines built into macOS. What it can do depends on your Mac and your macOS version. It checks at launch and only shows options that will work. The in-app sheet (**Help → What can Transcode convert?**) shows the live results for your Mac.

## Inputs

Transcode opens anything AVFoundation can open:

- **Containers:** MP4, M4V, MOV, 3GP, M4A, CAF, WAV, AIFF, MP3, AAC, **MKV, MKA, WebM, Ogg (.ogg/.oga/.opus), FLV and F4V** (read by Transcode itself; see below). Partial: MXF, MTS/M2TS, AVI (limited codecs).
- **Video codecs:** H.264, HEVC (8/10-bit, HDR10, HLG, Dolby Vision 8.4), ProRes (all flavours), ProRes RAW (decode), AV1 (decode on M3 and later), VP9, MPEG-4 Part 2, MJPEG, DV, and assorted legacy codecs.
- **Audio codecs:** AAC (all profiles), ALAC, MP3, LPCM, AC-3/E-AC-3 (pass-through), Opus, Vorbis, FLAC.
- **Images:** anything ImageIO reads, including HEIC, JPEG, PNG, TIFF, GIF, WebP, AVIF, RAW, PSD and more.

**MKV, WebM, Ogg and FLV.** macOS has no reader for these containers, so Transcode reads them itself and rewraps them, once, into a QuickTime copy in its cache. The video isn't re-encoded, so this runs at disk speed: about a second for a 50 MB recording. Text subtitles, chapters and the title carry over. Tracks macOS can't decode (DTS or TrueHD audio, picture subtitles) are skipped, and the inspector says which. A file is refused only when its video can't be decoded (VP8, Theora, old Flash codecs). Ogg carries audio here (Opus, Vorbis, FLAC); FLV covers H.264/AAC/MP3 and Enhanced FLV (HEVC, AV1, VP9, Opus, AC-3).

**Not supported:** WMV/WMA, RealMedia, VP8, Theora, Sorenson Spark and VP6 (old Flash video), Speex, Nellymoser, DTS, Dolby TrueHD, and picture subtitles (PGS, VobSub). macOS has no decoders or demuxers for these. Transcode tells you so and suggests remuxing with a tool like ffmpeg first.

## Outputs

| Kind | Formats |
| --- | --- |
| Video containers | MP4 (fast-start), MOV, M4V, MKV (written by Transcode from an intermediate MOV) |
| Video codecs | H.264 (Baseline/Main/High), HEVC (Main, Main10, 4:2:2 10-bit where the hardware allows), ProRes 422 Proxy → 4444 XQ, AV1 **only if this Mac has an AV1 encoder**. JPEG (Motion JPEG in MOV) |
| Audio | AAC-LC, HE-AAC, HE-AACv2 (M4A/MP4/MOV), M4B audiobooks with chapters, ALAC, WAV/AIFF/CAF LPCM 16/24/32f, FLAC (.flac with tags and cover art), Opus (.opus, Ogg), AC-3/E-AC-3 pass-through |
| Images | HEIC, JPEG, PNG, TIFF, GIF, BMP, AVIF, JPEG-2000. WebP and JPEG-XL only if ImageIO lists them as writable. |
| Animation | GIF, animated PNG (APNG), animated HEIC (HEICS) |
| Documents | PDF stitched from images |
| Contact sheets | A grid of frames (3×3 to 6×8) with timestamps and file details, as JPEG, PNG or HEIC |

**Apple's machine-learning processing** (shown only where supported; no downloads, network or permissions):

| Feature | Engine | Notes |
| --- | --- | --- |
| AI upscale 2×/4× | `VTLowLatencySuperResolutionScaler` | Built into macOS. Large frames are tiled (1080p→4K ≈ 100 fps on M5 Pro). Works in 8-bit, so HDR may band slightly. |
| Smooth slow motion, 60/120 fps | `VTFrameRateConversion` | Optical-flow interpolation at any phase. The first session start takes a few seconds. |
| Noise reduction | `VTTemporalNoiseFilter` | Used instead of the Core Image denoise when available. |
| Isolate voice | Sound Isolation audio unit | Runs in-process on decoded audio. Latency is compensated, so the timing is exact. |

**MP3 encoding is not available.** AudioToolbox can decode MP3 but can't encode it, so Transcode offers AAC instead. **DNxHR is not available.**

## Things we don't fake

- If a hardware encoder refuses a configuration, the job fails with a clear message and offers **Retry with software encoder**. Transcode never quietly falls back to a 40-minute software encode.
- "Deinterlace" is a GPU blend deinterlacer, not yadif.
- Soft subtitles are passed through from the source (tx3g), or embedded from `.srt`/`.vtt` files you drop alongside the video. Because of the sandbox, sidecar files must be dropped together with the video.
