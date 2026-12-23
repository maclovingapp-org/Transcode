# Transcode architecture

Transcode is a sandboxed, arm64-only macOS 26+ SwiftUI app. It uses only Apple frameworks: AVFoundation, VideoToolbox, Core Image on Metal, ImageIO and AudioToolbox. Sparkle is the only third-party code, and it only handles updates.

```
Transcode.app (SwiftUI, MainActor by default)
 ├─ App/            scene graph, AppDelegate (Dock drop, Services, URL scheme), Sparkle
 ├─ Features/       Queue · Inspector · Presets · Preview · Onboarding · Settings · Compare · Capabilities
 ├─ DesignSystem/   tokens, cards, badges, progress ring, glass action cluster
 └─ Intents/        App Intents (Shortcuts)
        │
        ▼  (async events at ≤10 Hz)
TranscodeCore (SwiftPM, no UI imports, nonisolated by default)
 ├─ Capability/   HardwareProbe → Capabilities (VT encoders/decoders, ImageIO types, audio writer matrix, Media Engine estimate)
 ├─ Model/        EncodeSettings, Preset, MediaInfo, JobState, errors
 ├─ Analysis/     MediaAnalyzer (tracks, HDR, chapters, subtitles, PAR, interlace, unsupported detection)
 ├─ Foreign/      ForeignMedia: Matroska/WebM, Ogg and FLV demuxers → Remuxer → cached QuickTime copy AVFoundation can read
 ├─ Pipeline/     VideoTranscoder, FrameProcessor (Core Image/Metal), VideoEncoder (VTCompressionSession),
 │                AudioPipeline, SubtitleRenderer, ChapterWriter, ImageConverter, AnimationWriter, PDFStitcher
 ├─ Planning/     SettingsResolver (smart presets), SizeTargeting (bitrate solver), Validation
 ├─ Queue/        JobScheduler (actor), JobRunner, ThermalMonitor, PowerMonitor
 ├─ Output/       Naming templates, atomic temp→final rename, bookmarks, Trash
 └─ Logging/      OSLog categories + per-job text logs
```

## Threading model

- The app target uses **default MainActor isolation** with Approachable Concurrency. Views and view models are MainActor.
- `TranscodeCore` is nonisolated. Each encode runs on its own serial `DispatchQueue`s (reader/video, audio) because `AVAssetReader`, `AVAssetWriter` and `VTCompressionSession` are synchronous, non-`Sendable` APIs. Each job's pipeline objects are owned by one class instance that never leaves those queues. The async boundary is a single `withCheckedThrowingContinuation`.
- `JobScheduler` is an `actor`. It owns queue state, the concurrency limit, pause/resume/cancel and persistence. It publishes `SchedulerEvent`s through an `AsyncStream`. The MainActor `QueueModel` consumes the stream, so there are no timers and no polling.
- Progress is throttled inside the pipeline to at most 10 Hz. It's never reported per frame.

## Video pipeline

1. **Decode.** `AVAssetReaderTrackOutput` asks for `420YpCbCr8BiPlanarVideoRange` (8-bit) or `420YpCbCr10BiPlanarVideoRange` (10-bit/HDR), IOSurface-backed and Metal-compatible. VideoToolbox decodes on the Media Engine automatically. BGRA is never requested.
2. **Fast path.** When there's no crop, scale, rotate, filter or burn-in, decoded `CVPixelBuffer`s go straight to `VTCompressionSessionEncodeFrame`. Nothing is copied, and the source `preferredTransform` is written as track metadata.
3. **Processed path.** `FrameProcessor` builds one Core Image graph per frame (crop → bake transform → deinterlace → denoise → sharpen → grayscale → tone map → scale → letterbox → subtitle overlay). It renders once, through a Metal-backed `CIContext`, into a buffer from an IOSurface-backed `CVPixelBufferPool` in the encoder's pixel format. It never goes through `CGImage`.
4. **Encode.** `VTCompressionSession` is pinned to the probed hardware `EncoderID`, with `RequireHardwareAcceleratedVideoEncoder` set unless the user allows software. Rate control is Quality, AverageBitRate + DataRateLimits, or ConstantBitRate (probed). It also sets profile/level, keyframe interval, B-frames, entropy, colour tags and HDR10 metadata pass-through (`MasteringDisplayColorVolume` / `ContentLightLevelInfo`), plus `PreserveDynamicHDRMetadata`. `UsingHardwareAcceleratedVideoEncoder` is read back and logged.
5. **Mux.** Compressed `CMSampleBuffer`s go to a passthrough `AVAssetWriterInput` whose `sourceFormatHint` comes from the first encoded sample. The writer starts only after the encoder has produced that sample. Inputs are pulled with `requestMediaDataWhenReady` on separate queues, so audio and video interleave without deadlocks. MP4 uses `shouldOptimizeForNetworkUse` (moov first). Chapters are written as a timed-metadata chapter track associated with the video track. Metadata is copied and sanitised.
6. **Stream copy.** When the video mode is `copy`, reader and writer use `nil` output settings, so there's no decode or encode. Trim on stream copy snaps to the preceding sync sample via `AVSampleCursor`. The precise option re-encodes.

**Back-pressure.** The number of frames between the reader and the encoder output is bounded (default 4, 3 on ≤8 GB Macs) with an `NSCondition`. This, together with pixel-buffer pools, keeps peak memory flat.

## Target-size mode

`SizeTargeting.plan(...)` is a pure function (see §5.5 of the spec). It picks audio first, subtracts container overhead (1.5 % + 200 KB, corrected per codec by a learned factor stored in `UserDefaults`), then steps resolution and frame rate down until a bits-per-pixel floor holds (HEVC ≥ 0.045, H.264 ≥ 0.07). It then encodes ABR with `DataRateLimits` at 1.5× over a 1 s window. `JobRunner` checks the final size. If the file is over target, it runs one corrective pass at `kbps × target/actual × 0.97`. If it's more than 15 % under and "Use the whole budget" is on, it runs one upward pass, with at most 2 extra passes in total.

## MKV, WebM, Ogg and FLV

macOS has no reader for these containers, but its decoders handle what's usually inside (H.264, HEVC, AV1, VP9, AAC, AC-3, Opus, Vorbis, FLAC). `ForeignMedia` bridges the gap without third-party code:

1. **`MatroskaDemuxer`** streams EBML: SimpleBlock and BlockGroup, Xiph/EBML/fixed lacing, unknown-size Segments and Clusters (browser `MediaRecorder` files), header stripping and zlib content compression, SeekHead for late Chapters, and truncated files (it stops at the last whole block).
   **`OggDemuxer`** reassembles packets across pages, for Opus, Vorbis and FLAC (Theora and Speex are recognised and refused). Timing comes from packet durations (the Opus TOC byte, FLAC frame headers). Vorbis is continuous by construction. **`FLVDemuxer`** reads tags, including Enhanced FLV FourCC headers (HEVC, AV1, VP9, Opus, AC-3). Codec configuration comes from the sequence headers, the frame rate from `onMetaData` (AMF0), and the frame size from the parameter sets when metadata lacks it. MP3 tags are split into frames. The demuxer is chosen from the file's first bytes, not its extension.
2. **`Remuxer`** writes a QuickTime movie with AVAssetWriter:
   - **Video is copied, never re-encoded.** It gets its `avcC`/`hvcC`/`av1C` configuration, or a `vpcC` built from the first VP9 keyframe. Matroska stores only presentation times, so decode times are rebuilt from the reorder delay (`DTSRebuilder`). The whole timeline is offset by that delay so no track starts before zero, because AVAssetWriter would slide such a track and break A/V sync. Container-rounded timestamps (1 ms) are snapped back onto the exact frame grid when they're within the rounding error.
   - **Audio:** AC-3, E-AC-3 and PCM are copied. Everything else is decoded with AudioToolbox and stored as lossless ALAC. AVAssetWriter always edits 2112 samples of "priming" off an AAC track, but Matroska players start at the first sample, so copied AAC would play 44 ms early. Decoded audio follows the container's timestamps (gaps beyond 10 ms become silence, overlaps are trimmed), as players do.
   - **Text subtitles** (SRT, ASS/SSA with styling stripped, WebVTT) become tx3g tracks. **Chapters** become a chapter track. Picture subtitles (PGS, VobSub) and undecodable tracks (DTS, TrueHD, VP8, Theora) are skipped, with a note shown in the inspector. If no video track can be decoded, the file is refused with a specific reason.
3. The movie is cached in `Caches/Transcode/Prepared`, keyed by path, size and modification date, at most two at a time and shared between callers. Copies unused for 3 days, or beyond 20 GB, are pruned at launch. Analysis, thumbnails, preview, Compare and conversion all read that movie. Naming, the output folder and "replace original" always use the real file.

## Edits, AI stages and new outputs

- **Timeline edits.** `EditPlan` resolves the trim, removed sections, speed, audio offset and fades. Anything beyond a plain trim rebuilds the timeline as an `AVMutableComposition` with the source track IDs kept (`EditComposition`), and the normal encoder runs on it. Speed uses the composition's `scaleTimeRange`, and audio keeps its pitch through the spectral time-pitch algorithm. At 4× and faster the sound is dropped, and speed-ups cap the frame rate at the source's. Chapters and sidecar subtitles are re-timed through `EditPlan.map`. Fades and watermarks are part of the Core Image pass, and audio fades are applied to decoded PCM.
- **Frame stages.** `FrameProducer` runs optional `FrameStage`s between decode and Core Image: temporal denoise, then interpolation (smooth slow motion and frame-rate boost), then super-resolution. The planner scales the geometry by the upscale factor. Isolate voice is a stateful transform on the decoded audio feed.
- **Formats AVFoundation can't write.** MKV, FLAC and Opus are encoded into an intermediate MOV or CAF (`ContainerFormat.intermediate`), then rewritten by Transcode's own muxers (`ContainerRewriter`: EBML with Cues and SeekHead, native FLAC with Vorbis comments and PICTURE, Ogg Opus with correct granules). Matroska has no rotation flag, so rotated video gets the orientation baked in.
- **Split.** `MediaSplitter` cuts the intermediate at keyframes without re-encoding, by duration, size limit or chapters. Each part is rewrapped if needed and committed atomically as "Name (Part n)".

## Files and safety

- Outputs are written to `.<name>.<ext>.transcode-partial` next to the destination, then atomically renamed. If the destination exists it gets `(2)`, `(3)`, and so on. Sources are never opened for writing.
- On failure or cancel, the partial file is removed. Any stale partials left by a crash are removed when the job restarts at relaunch.
- **Sandbox and "same folder as source".** Dropping a file grants access to that file only, not its folder. When Transcode can't write next to the original, it asks once with an Open panel pre-pointed at that folder ("Allow Transcode to save here"). It then remembers the folder with a security-scoped bookmark. This is user-intent access, not a system permission.

## Liquid Glass usage

The main window is drawn directly, without a split view or system toolbar: one translucent window material (sidebar and margins) around a rounded container card that holds the top bar, the section and the inspector (`DesignSystem/WindowChrome.swift`). Glass is used for the navigation layer only: the top bar capsules, the selected sidebar row, the bottom floating action cluster (`GlassEffectContainer` + `glassEffectID` morphing between idle, running and finished states), the sidebar footer progress capsule, the update capsule, and drag-over highlighting of the drop zone. Content (job cards, inspector rows) uses flat system fills and semantic colours.

## Deviations from the spec (and why)

| Spec | Reality in the macOS 26/27 SDK | What we do |
| --- | --- | --- |
| `.rect(corner: .containerConcentric)` | not an API | `ConcentricRectangle` / `.rect(corners: .concentric(minimum: .fixed(16)))` |
| Metal compute deinterlacer | Metal CIKernels need custom `-fcikernel` build rules that SwiftPM can't express | "Blend" deinterlace (vertical 1-2-1 lowpass via `CIConvolution3X3`, GPU) plus field-aware detection. Documented in-app as blend, not yadif. |
| Only four entitlements | Sparkle in a sandboxed app must reach its installer XPC service | `com.apple.security.temporary-exception.mach-lookup.global-name` for `$(PRODUCT_BUNDLE_IDENTIFIER)-spks`/`-spki` is added **only** so Sparkle can install updates. It triggers no user prompt. Justified in the entitlements file and enforced by tests. |
| "Sleep when done" | Putting the Mac to sleep needs root or Apple Events automation, which is prohibited | Transcode holds an idle-sleep assertion while converting. "Let Mac sleep when done" releases it, so the Mac sleeps on its normal schedule. |
| DMG window layout | needs Finder Apple Events | The DMG contains the app, an `/Applications` link and a generated background image. The Finder view options aren't scripted. |
| GIF palette via `CIKMeans` | ImageIO's GIF encoder quantises and dithers on its own, and does it well | ImageIO quantisation. APNG and animated HEIC via ImageIO. |
