import SwiftUI
import TranscodeCore

/// Every advanced option, in disclosure groups. Only shows what this Mac can do.
struct InspectorView: View {
    @Environment(AppModel.self) private var model
    /// Follows the selection one run-loop turn later, so a click (and the card highlight) lands immediately
    /// and the inspector's heavier form layout happens right after rather than blocking the click.
    @State private var shownID: JobID?

    private var shownItem: JobItem? {
        guard let id = shownID else { return nil }
        return model.queue.items.first { $0.id == id }
    }

    var body: some View {
        Group {
            if let item = shownItem, model.focusedItem != nil {
                if item.isUnsupported {
                    UnsupportedInline(item: item)
                } else {
                    // No .id(item.id): SwiftUI diffs the form when the selection changes instead of rebuilding it.
                    InspectorForm(item: item)
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("NOTHING SELECTED").font(Deck.display(26))
                    Text("Select a file to fine-tune it. PRE applies to everything else.")
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(Deck.inkSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inspector")
        .onAppear { shownID = model.focusedItem?.id }
        .onChange(of: model.focusedItem?.id) { _, id in
            Task { @MainActor in shownID = id }
        }
    }
}

/// Binding helpers that copy the effective preset into per-job custom settings on first edit.
@MainActor
struct SettingsEditor {
    let item: JobItem
    let queue: QueueModel

    /// What will actually be used: the preset (or custom settings) plus toolbar choices such as the quality level.
    var settings: EncodeSettings {
        let base = queue.effectiveSettings(item) ?? EncodeSettings()
        return base.applying(queue.toolbarOverrides(item, kind: base.kind))
    }

    func bind<T>(_ kp: WritableKeyPath<EncodeSettings, T>) -> Binding<T> {
        Binding(
            get: { settings[keyPath: kp] },
            set: { value in
                var s = item.customSettings ?? settings
                s[keyPath: kp] = value
                item.customSettings = s
                queue.refreshPlanSummary(item)
                queue.persist()
            })
    }

    func bindOverride<T>(_ kp: WritableKeyPath<JobOverrides, T>) -> Binding<T> {
        Binding(
            get: { item.overrides[keyPath: kp] },
            set: { value in
                item.overrides[keyPath: kp] = value
                queue.refreshPlanSummary(item)
                queue.persist()
            })
    }
}

struct InspectorForm: View {
    @Environment(AppModel.self) private var model
    let item: JobItem
    @State private var expanded: Set<String> = ["summary", "edit", "video", "image", "animation", "contactSheet"]

    var body: some View {
        let editor = SettingsEditor(item: item, queue: model.queue)
        let s = editor.settings
        let kind = item.info?.kind ?? item.kind
        Form {
            group("summary", "Summary", "info.circle") { SummarySection(item: item, editor: editor) }
            switch s.kind {
            case .video, .audio:
                if let duration = item.info?.duration, duration > 0 {
                    group("edit", "Edit", "scissors") { EditSection(item: item, editor: editor, duration: duration) }
                }
                if kind == .video && s.kind == .video {
                    group("video", "Video", "film") { VideoSection(item: item, editor: editor) }
                }
                group("audio", "Audio", "waveform") { AudioSection(item: item, editor: editor) }
                if kind == .video && s.kind == .video {
                    group("enhance", "Enhance", "wand.and.stars") { EnhanceSection(item: item, editor: editor) }
                    group("picture", "Crop & Rotate", "crop.rotate") { PictureSection(item: item, editor: editor) }
                    group("watermark", "Watermark", "signature") { WatermarkSection(item: item, editor: editor) }
                    group("subtitles", "Subtitles", "captions.bubble") { SubtitleSection(item: item, editor: editor) }
                    group("chapters", "Chapters", "list.number") { ChapterSection(item: item, editor: editor) }
                }
                group("metadata", "Metadata", "tag") { MetadataSection(item: item, editor: editor) }
                group("container", "Format", "shippingbox") { ContainerSection(item: item, editor: editor) }
            case .image, .pdf:
                group("image", "Image", "photo") { ImageSection(item: item, editor: editor) }
                group("picture", "Picture", "crop.rotate") { ImagePictureSection(editor: editor) }
            case .animation:
                group("animation", "Animation", "sparkles.rectangle.stack") { AnimationSection(editor: editor) }
            case .contactSheet:
                group("contactSheet", "Contact Sheet", "square.grid.4x3.fill") { ContactSheetSection(editor: editor) }
            case .imageSequence, .frame:
                group("image", "Frames", "photo.stack") { ImageSection(item: item, editor: editor) }
            }
            group("output", "Output", "square.and.arrow.down") { OutputSection(item: item, editor: editor) }
        }
        .formStyle(DeckFormStyle())
        .scrollContentBackground(.hidden)
        .disabled(item.status.isActive)
    }

    private func group<C: View>(_ id: String, _ title: LocalizedStringKey, _ symbol: String, @ViewBuilder content: () -> C) -> some View {
        let body = content()
        return Section {
            DisclosureGroup(isExpanded: Binding(get: { expanded.contains(id) }, set: { if $0 { expanded.insert(id) } else { expanded.remove(id) } })) {
                body
            } label: {
                SectionLabel(title: title, symbol: symbol).font(.system(.headline, design: .monospaced))
            }
        }
    }
}

// MARK: - Summary

struct SummarySection: View {
    @Environment(AppModel.self) private var model
    let item: JobItem
    let editor: SettingsEditor

    var body: some View {
        if let info = item.info {
            if let plan = item.planSummary {
                Text(plan)
                    .font(.system(.body, design: .monospaced).weight(.medium))
                    .foregroundStyle(Deck.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            DetailRow(label: "File", value: item.primaryURL.lastPathComponent)
            DetailRow(label: "Size", value: formatBytes(info.fileSize))
            if let format = info.sourceFormat { DetailRow(label: "Container", value: format) }
            if info.duration > 0 { DetailRow(label: "Duration", value: formatDuration(info.duration)) }
            if let v = info.primaryVideo {
                DetailRow(label: "Video", value: "\(v.codec?.displayName ?? v.codecFourCC) · \(v.displayWidth)×\(v.displayHeight) · \(String(format: "%.3g", v.nominalFrameRate)) fps\(v.isVariableFrameRate ? " VFR" : "")")
                DetailRow(label: "Color", value: "\(v.bitDepth)-bit · \(v.hdr.displayName)\(v.isInterlaced ? " · interlaced" : "")\(v.rotation != 0 ? " · rotated \(v.rotation)°" : "")")
                if v.estimatedBitrate > 0 { DetailRow(label: "Bitrate", value: String(format: "%.1f Mb/s", v.estimatedBitrate / 1_000_000)) }
            }
            ForEach(Array(info.audio.enumerated()), id: \.offset) { i, a in
                DetailRow(label: i == 0 ? "Audio" : "", value: "\(a.codecName) · \(a.channels) ch · \(Int(a.sampleRate / 1000)) kHz\(a.languageCode.map { " · \($0)" } ?? "")")
            }
            if let img = info.image {
                DetailRow(label: "Image", value: "\(img.width)×\(img.height)\(img.frameCount > 1 ? " · \(img.frameCount) frames" : "")\(img.hasAlpha ? " · alpha" : "")\(img.hasDepth ? " · depth" : "")")
            }
            ForEach(info.notes ?? [], id: \.self) { note in
                Label { Text(note) } icon: { PixelIcon("circle-info", size: 12) }
                    .font(.system(.subheadline, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            ProgressView()
        }
    }
}

struct TimeField: View {
    @Binding var seconds: Double

    var body: some View {
        TextField("0:00.0", value: $seconds, format: .number.precision(.fractionLength(1)))
            .multilineTextAlignment(.trailing)
            .monospacedDigit()
            .frame(width: 80)
            .overlay(alignment: .leading) {
                Text(formatDuration(seconds)).font(.system(.subheadline, design: .monospaced)).foregroundStyle(.tertiary).offset(x: -52)
            }
    }
}

// MARK: - Video

struct VideoSection: View {
    @Environment(AppModel.self) private var model
    let item: JobItem
    let editor: SettingsEditor

    var body: some View {
        let s = editor.settings
        let caps = model.capabilities
        let allowSW = model.settings.allowSoftwareEncoding
        DeckPicker("Video", selection: editor.bind(\.video.mode)) {
            Text("Re-encode").tag(StreamMode.encode)
            Text("Copy (no re-encode)").tag(StreamMode.copy)
            Text("Remove").tag(StreamMode.remove)
        }
        if s.video.mode == .encode {
            DeckPicker("Codec", selection: editor.bind(\.video.codec)) {
                ForEach(VideoCodec.allCases.filter { caps?.canEncode($0, allowSoftware: allowSW) ?? true }, id: \.self) { c in
                    HStack {
                        Text(c.displayName)
                        if caps?.encoder(c)?.hasHardware == false { Text("software").foregroundStyle(.secondary) }
                    }
                    .tag(c)
                }
            }
            if s.video.codec.supportsBitrateControl {
                DeckPicker("Rate control", selection: editor.bind(\.video.rate.mode)) {
                    Text("Constant quality").tag(RateControl.Mode.quality)
                    Text("Average bitrate").tag(RateControl.Mode.averageBitrate)
                    if caps?.encoder(s.video.codec)?.supportsConstantBitRate == true {
                        Text("Constant bitrate").tag(RateControl.Mode.constantBitrate)
                    }
                }
                if s.video.rate.mode == .quality {
                    LabeledContent("Quality") {
                        HStack {
                            DeckFader(value: editor.bind(\.video.rate.quality), in: 0.3...1)
                            Text("\(Int(s.video.rate.quality * 100))").technical().frame(width: 28, alignment: .trailing)
                        }
                    }
                } else {
                    LabeledContent("Bitrate") {
                        HStack(spacing: 4) {
                            TextField("kb/s", value: editor.bind(\.video.rate.bitrateKbps), format: .number)
                                .multilineTextAlignment(.trailing).frame(width: 80)
                            Text("kb/s").foregroundStyle(.secondary)
                        }
                    }
                    if s.video.rate.mode == .averageBitrate {
                        DeckPicker("Peak cap", selection: editor.bind(\.video.rate.peakMultiplier)) {
                            Text("None").tag(0.0)
                            Text("1.5× average").tag(1.5)
                            Text("2× average").tag(2.0)
                            Text("3× average").tag(3.0)
                        }
                    }
                }
            }
            ResolutionPicker(rule: editor.bind(\.video.resolution))
            FrameRatePicker(rule: editor.bind(\.video.frameRate))
            profileControls(s, caps: caps)
            if item.info?.primaryVideo?.hdr.isHDR == true {
                DeckPicker("HDR", selection: editor.bind(\.video.hdr)) {
                    Text("Keep HDR").tag(HDRHandling.preserve)
                    Text("Tone-map to SDR").tag(HDRHandling.toneMapSDR)
                }
            }
            DeckPicker("Color space", selection: editor.bind(\.video.colorSpace)) {
                Text("Same as source").tag(OutputColorSpace.source)
                Text("BT.709 (HD)").tag(OutputColorSpace.bt709)
                Text("BT.2020").tag(OutputColorSpace.bt2020)
                Text("Display P3").tag(OutputColorSpace.displayP3)
            }
            if s.video.codec.supportsBitrateControl {
                LabeledContent("Keyframe every") {
                    DeckPicker("", selection: editor.bind(\.video.keyframeInterval)) {
                        Text("Automatic").tag(0.0)
                        Text("1 s").tag(1.0)
                        Text("2 s").tag(2.0)
                        Text("5 s").tag(5.0)
                        Text("10 s").tag(10.0)
                    }
                    .labelsHidden()
                }
                Toggle("B-frames", isOn: editor.bind(\.video.allowFrameReordering))
                Toggle("All-intra (every frame a keyframe)", isOn: editor.bind(\.video.allIntra))
                Toggle("Keyframes at chapter starts", isOn: editor.bind(\.video.keyframesAtChapters))
                Toggle("Prioritize speed over quality", isOn: editor.bind(\.video.prioritizeSpeed))
            }
        }
    }

    @ViewBuilder private func profileControls(_ s: EncodeSettings, caps: Capabilities?) -> some View {
        switch s.video.codec {
        case .h264:
            DeckPicker("Profile", selection: editor.bind(\.video.profile)) {
                Text("Automatic (High)").tag(VideoProfile.auto)
                Text("Baseline").tag(VideoProfile.h264Baseline)
                Text("Main").tag(VideoProfile.h264Main)
                Text("High").tag(VideoProfile.h264High)
            }
            DeckPicker("Entropy", selection: editor.bind(\.video.entropy)) {
                Text("Automatic").tag(EntropyMode.auto)
                Text("CABAC").tag(EntropyMode.cabac)
                Text("CAVLC").tag(EntropyMode.cavlc)
            }
        case .hevc:
            DeckPicker("Bit depth", selection: editor.bind(\.video.bitDepth)) {
                Text("Match source").tag(BitDepth.auto)
                Text("8-bit").tag(BitDepth.eight)
                if caps?.encoder(.hevc)?.supportsTenBit != false { Text("10-bit").tag(BitDepth.ten) }
            }
            if caps?.encoder(.hevc)?.supports422 == true {
                DeckPicker("Chroma", selection: editor.bind(\.video.chroma)) {
                    Text("4:2:0").tag(ChromaSubsampling.yuv420)
                    Text("4:2:2").tag(ChromaSubsampling.yuv422)
                }
            }
        default:
            EmptyView()
        }
    }
}

struct ResolutionPicker: View {
    @Binding var rule: ResolutionRule
    private let presets: [(String, Int, Int)] = [("2160p (4K)", 3840, 2160), ("1440p", 2560, 1440), ("1080p", 1920, 1080),
                                                 ("720p", 1280, 720), ("540p", 960, 540), ("480p", 854, 480), ("360p", 640, 360)]

    var body: some View {
        DeckPicker("Resolution", selection: Binding(get: { tag }, set: apply)) {
            Text("Same as source").tag("source")
            ForEach(presets, id: \.0) { p in Text("Fit \(p.0)").tag("fit-\(p.2)") }
            Text("Custom size").tag("custom")
        }
        if rule.mode == .exact {
            LabeledContent("Size") {
                HStack(spacing: 4) {
                    TextField("W", value: $rule.width, format: .number).frame(width: 60)
                    Text("×")
                    TextField("H", value: $rule.height, format: .number).frame(width: 60)
                }
                .multilineTextAlignment(.trailing)
            }
            DeckPicker("Fill", selection: $rule.fill) {
                Text("Letterbox / pillarbox").tag(ResolutionRule.Fill.letterbox)
                Text("Crop to fill").tag(ResolutionRule.Fill.crop)
                Text("Stretch").tag(ResolutionRule.Fill.stretch)
            }
        }
    }

    private var tag: String {
        switch rule.mode {
        case .source: "source"
        case .fit: "fit-\(min(rule.width, rule.height))"
        default: "custom"
        }
    }

    private func apply(_ t: String) {
        if t == "source" { rule = .source }
        else if t == "custom" { rule = .exact(rule.width, rule.height, fill: .letterbox) }
        else if let p = presets.first(where: { "fit-\($0.2)" == t }) { rule = .fit(p.1, p.2) }
    }
}

struct FrameRatePicker: View {
    @Binding var rule: FrameRateRule

    var body: some View {
        DeckPicker("Frame rate", selection: Binding(get: { tag }, set: apply)) {
            Text("Same as source").tag("source")
            Section("Peak (keeps variable timing)") {
                ForEach([24.0, 25, 30, 48, 50, 60, 120], id: \.self) { f in Text("Up to \(Int(f)) fps").tag("peak-\(Int(f))") }
            }
            Section("Constant") {
                ForEach([23.976, 24, 25, 29.97, 30, 50, 60], id: \.self) { f in Text("\(f.formatted()) fps CFR").tag("cfr-\(f)") }
            }
        }
    }

    private var tag: String {
        switch rule.mode {
        case .source: "source"
        case .peak: "peak-\(Int(rule.fps))"
        case .constant: "cfr-\(rule.fps)"
        }
    }

    private func apply(_ t: String) {
        if t == "source" { rule = .source }
        else if t.hasPrefix("peak-"), let f = Double(t.dropFirst(5)) { rule = .peak(f) }
        else if t.hasPrefix("cfr-"), let f = Double(t.dropFirst(4)) { rule = .constant(f) }
    }
}

// MARK: - Audio

struct AudioSection: View {
    @Environment(AppModel.self) private var model
    let item: JobItem
    let editor: SettingsEditor

    var body: some View {
        let s = editor.settings
        let caps = model.capabilities
        DeckPicker("Audio", selection: editor.bind(\.audio.mode)) {
            Text("Re-encode").tag(StreamMode.encode)
            Text("Copy (no re-encode)").tag(StreamMode.copy)
            Text("Remove").tag(StreamMode.remove)
        }
        if s.audio.mode == .encode {
            DeckPicker("Codec", selection: editor.bind(\.audio.codec)) {
                ForEach(AudioCodec.allCases.filter { caps?.canWriteAudio($0, in: s.container) ?? true }, id: \.self) {
                    Text($0.displayName).tag($0)
                }
            }
            if s.audio.codec.usesBitrate {
                DeckPicker("Bitrate", selection: editor.bind(\.audio.bitrateKbps)) {
                    ForEach([48, 64, 96, 128, 160, 192, 256, 320, 384, 512], id: \.self) { Text("\($0) kb/s").tag($0) }
                }
            }
            DeckPicker("Channels", selection: editor.bind(\.audio.mixdown)) {
                ForEach(Mixdown.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            DeckPicker("Sample rate", selection: editor.bind(\.audio.sampleRate)) {
                Text("Same as source").tag(Int?.none)
                ForEach([44_100, 48_000, 96_000], id: \.self) { Text("\(Double($0) / 1000, format: .number) kHz").tag(Int?.some($0)) }
            }
            LabeledContent("Gain") {
                HStack {
                    DeckFader(value: editor.bind(\.audio.gainDB), in: -12...12, step: 0.5)
                    Text(String(format: "%+.1f dB", s.audio.gainDB)).technical().frame(width: 58, alignment: .trailing)
                }
            }
            DeckPicker("Normalize", selection: editor.bind(\.audio.normalization)) {
                Text("Off").tag(Normalization.none)
                Text("Peak (−1 dBFS)").tag(Normalization.peak)
                Text("Loudness (≈ −16 LUFS)").tag(Normalization.loudness)
            }
            Toggle("Copy tracks that are already compatible", isOn: editor.bind(\.audio.passthroughWhenCompatible))
            if model.capabilities?.voiceIsolation == true {
                Toggle("Isolate voice", isOn: editor.bind(\.audio.isolateVoice))
                    .deckHelp("Apple's Sound Isolation keeps speech and removes background noise, music and hum.")
            }
        }
        if s.audio.mode != .remove, item.kind == .video, !(item.info?.audio ?? []).isEmpty {
            AudioSyncControl(editor: editor)
        }
        if let tracks = item.info?.audio, tracks.count > 1, s.audio.mode != .remove {
            DeckPicker("Tracks", selection: editor.bind(\.audio.tracks)) {
                Text("All tracks").tag(AudioTrackSelection.all)
                Text("First track only").tag(AudioTrackSelection.first)
                Text("Choose…").tag(AudioTrackSelection.selected)
            }
            if s.audio.tracks == .selected {
                ForEach(Array(tracks.enumerated()), id: \.offset) { i, t in
                    Toggle("\(i + 1). \(t.codecName) \(t.channels) ch \(t.languageCode ?? "")", isOn: Binding(
                        get: { editor.settings.audio.selectedTracks.contains(i) },
                        set: { on in
                            var sel = editor.settings.audio.selectedTracks
                            if on { sel.append(i) } else { sel.removeAll { $0 == i } }
                            editor.bind(\.audio.selectedTracks).wrappedValue = sel.sorted()
                        }))
                }
            }
        }
    }
}

// MARK: - Subtitles

struct SubtitleSection: View {
    let item: JobItem
    let editor: SettingsEditor

    var body: some View {
        let subs = item.info?.subtitles ?? []
        if subs.isEmpty {
            Text("No subtitles found. To add an .srt or .vtt file, drop it together with the video (macOS only lets Transcode open files you hand it).")
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            FlowChips(items: subs.map { ($0.sidecarURL == nil ? "captions.bubble" : "doc.text", $0.displayName) })
            DeckPicker("Subtitles", selection: editor.bind(\.subtitles.mode)) {
                Text("Don't include").tag(SubtitleSettings.Mode.none)
                Text("Soft (selectable)").tag(SubtitleSettings.Mode.soft)
                Text("Burn into picture").tag(SubtitleSettings.Mode.burnIn)
            }
            if editor.settings.subtitles.mode == .burnIn {
                DeckPicker("Track", selection: editor.bind(\.subtitles.burnInTrack)) {
                    ForEach(Array(subs.enumerated()), id: \.offset) { i, s in Text(s.displayName).tag(i) }
                }
                LabeledContent("Size") {
                    DeckFader(value: editor.bind(\.subtitles.style.relativeSize), in: 0.03...0.09)
                }
                LabeledContent("Color") {
                    DeckSwatches(selection: Binding(
                        get: { Color(hex: editor.settings.subtitles.style.textColorHex) ?? .white },
                        set: { editor.bind(\.subtitles.style.textColorHex).wrappedValue = $0.hexString }), label: "Subtitle colour")
                }
                Toggle("Background box", isOn: editor.bind(\.subtitles.style.backgroundBox))
                DeckPicker("Position", selection: editor.bind(\.subtitles.style.position)) {
                    Text("Bottom").tag(SubtitleStyle.Position.bottom)
                    Text("Top").tag(SubtitleStyle.Position.top)
                }
            }
        }
    }
}

struct FlowChips: View {
    let items: [(String, String)]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, i in
                Label { Text(i.1) } icon: { PixelIcon(PixelIcons.symbol(i.0), size: 12) }
                    .font(.system(.subheadline, design: .monospaced))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.quaternary, in: Capsule())
            }
        }
    }
}

// MARK: - Picture & filters

struct PictureSection: View {
    let item: JobItem
    let editor: SettingsEditor

    var body: some View {
        PreviewPanel(item: item).id(item.id)
        DeckPicker("Rotate", selection: editor.bind(\.picture.rotation)) {
            Text("0°").tag(0)
            Text("90°").tag(90)
            Text("180°").tag(180)
            Text("270°").tag(270)
        }
        .deckPickerStyle(.segmented)
        Toggle("Flip horizontally", isOn: editor.bind(\.picture.flipHorizontal))
        Toggle("Flip vertically", isOn: editor.bind(\.picture.flipVertical))
        DeckPicker("Crop", selection: editor.bind(\.picture.crop.mode)) {
            Text("None").tag(CropSettings.Mode.none)
            Text("Remove black bars").tag(CropSettings.Mode.auto)
            Text("Manual").tag(CropSettings.Mode.manual)
        }
        if editor.settings.picture.crop.mode == .auto {
            Button("Detect black bars now") { detect() }
        }
        if editor.settings.picture.crop.mode == .manual {
            Grid(alignment: .trailing, horizontalSpacing: 8, verticalSpacing: 6) {
                GridRow {
                    cropField("Top", \.picture.crop.top)
                    cropField("Bottom", \.picture.crop.bottom)
                }
                GridRow {
                    cropField("Left", \.picture.crop.left)
                    cropField("Right", \.picture.crop.right)
                }
            }
        }
        DeckPicker("Scaling", selection: editor.bind(\.picture.scaler)) {
            Text("Lanczos (sharpest)").tag(Scaler.lanczos)
            Text("Bicubic (softer)").tag(Scaler.bicubic)
        }
    }

    private func cropField(_ label: LocalizedStringKey, _ kp: WritableKeyPath<EncodeSettings, Int>) -> some View {
        HStack(spacing: 4) {
            Text(label).foregroundStyle(.secondary)
            TextField("", value: editor.bind(kp), format: .number).frame(width: 52).multilineTextAlignment(.trailing)
        }
    }

    private func detect() {
        guard let info = item.info else { return }
        Task {
            if let crop = await CropDetector.detect(url: item.primaryURL, info: info) {
                var c = crop
                c.mode = .manual
                editor.bind(\.picture.crop).wrappedValue = c
            }
        }
    }
}

// MARK: - Chapters / metadata / container / output

struct ChapterSection: View {
    let item: JobItem
    let editor: SettingsEditor

    var body: some View {
        let chapters = item.info?.chapters ?? []
        Toggle("Keep chapters", isOn: editor.bind(\.options.preserveChapters))
        if chapters.isEmpty {
            Text("This file has no chapters.").foregroundStyle(.secondary).font(.system(.body, design: .monospaced))
        } else {
            ForEach(Array(chapters.enumerated()), id: \.offset) { i, c in
                HStack {
                    Text(formatDuration(c.start)).technical().foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
                    TextField("Chapter \(i + 1)", text: Binding(
                        get: { item.overrides.chapterTitles?[safe: i] ?? c.title },
                        set: { newValue in
                            var titles = item.overrides.chapterTitles ?? chapters.map(\.title)
                            titles[i] = newValue
                            editor.bindOverride(\.chapterTitles).wrappedValue = titles
                        }))
                    DeckMenu {
                        Button("Convert this chapter only") {
                            editor.bindOverride(\.trimStart).wrappedValue = c.start
                            editor.bindOverride(\.trimEnd).wrappedValue = c.start + c.duration
                        }
                        Button("Start here") { editor.bindOverride(\.trimStart).wrappedValue = c.start }
                        Button("End here") { editor.bindOverride(\.trimEnd).wrappedValue = c.start + c.duration }
                    } label: { PixelIcon("scissors", size: 12) }
                    
                    .buttonStyle(.deckGhost)
                    .fixedSize()
                    .deckHelp("Trim by chapter")
                }
            }
        }
    }
}

struct ContainerSection: View {
    @Environment(AppModel.self) private var model
    let item: JobItem
    let editor: SettingsEditor

    var body: some View {
        let s = editor.settings
        let caps = model.capabilities
        let options: [ContainerFormat] = s.kind == .audio
            ? [.m4a, .m4b, .flac, .opus, .caf, .wav, .aiff].filter { f in
                switch f {
                case .flac: caps?.canWriteAudio(.flac, in: .flac) ?? true
                case .opus: caps?.canWriteAudio(.opus, in: .opus) ?? true
                default: true
                }
            }
            : [.mp4, .mov, .m4v, .mkv]
        DeckPicker("Format", selection: Binding(get: { s.container }, set: { setContainer($0) })) {
            ForEach(options, id: \.self) { Text($0.displayName).tag($0) }
        }
        if s.container == .m4b {
            Text("Audiobooks keep chapters. Merge several files to get one chapter per file.").font(.system(.subheadline, design: .monospaced)).foregroundStyle(.secondary)
        }
        if s.container.isMPEG4Family {
            Toggle("Fast start (optimize for web)", isOn: editor.bind(\.options.fastStart))
        }
    }
}

extension ContainerSection {
    /// FLAC and Opus files only hold their own codec; pick it along with the format.
    func setContainer(_ f: ContainerFormat) {
        editor.bind(\.container).wrappedValue = f
        switch f {
        case .flac: editor.bind(\.audio.codec).wrappedValue = .flac
        case .opus:
            editor.bind(\.audio.codec).wrappedValue = .opus
            if editor.settings.audio.bitrateKbps > 256 { editor.bind(\.audio.bitrateKbps).wrappedValue = 128 }
        default:
            if [.flac, .opus].contains(editor.settings.audio.codec), model.capabilities?.canWriteAudio(editor.settings.audio.codec, in: f) != true {
                editor.bind(\.audio.codec).wrappedValue = .aac
            }
        }
    }
}

/// "Audio 120 ms later" — fixes recordings where the sound is out of step with the picture.
struct AudioSyncControl: View {
    let editor: SettingsEditor

    var body: some View {
        let offset = editor.bindOverride(\.audioOffset)
        let value = offset.wrappedValue ?? 0
        LabeledContent("Audio sync") {
            HStack {
                DeckFader(value: Binding(get: { value }, set: { offset.wrappedValue = abs($0) < 0.005 ? nil : ($0 * 100).rounded() / 100 }),
                       in: -1...1)
                Text(label(value)).technical().frame(width: 92, alignment: .trailing)
            }
        }
        .deckHelp("Move the sound earlier or later if it's out of step with the picture.")
    }

    private func label(_ v: Double) -> String {
        if abs(v) < 0.005 { return String(localized: "In sync") }
        let ms = Int((abs(v) * 1000).rounded())
        return v > 0 ? String(localized: "\(ms) ms later") : String(localized: "\(ms) ms earlier")
    }
}

struct OutputSection: View {
    @Environment(AppModel.self) private var model
    let item: JobItem
    let editor: SettingsEditor

    var body: some View {
        if [.video, .audio].contains(editor.settings.kind) {
            SplitControls(item: item, editor: editor)
        }
        let rule = model.settings.outputRule
        DetailRow(label: "Saves to", value: {
            switch rule {
            case .sameFolder: String(localized: "Next to the original")
            case .fixedFolder: model.settings.fixedFolderPath ?? String(localized: "A folder you choose")
            case .ask: String(localized: "Asks each time")
            case .replaceOriginal: String(localized: "Replaces the original")
            }
        }())
        DetailRow(label: "Name", value: NamingTemplate.render(model.settings.namingTemplate, .init(
            name: item.primaryURL.deletingPathExtension().lastPathComponent, preset: model.queue.effectivePreset(item)?.name ?? "")))
        if item.customSettings != nil {
            HStack {
                Button("Reset to Preset") {
                    item.customSettings = nil
                    model.queue.refreshPlanSummary(item)
                }
                Button("Apply to All") {
                    for other in model.queue.items where other.status == .ready && other.id != item.id {
                        other.customSettings = item.customSettings
                        model.queue.refreshPlanSummary(other)
                    }
                }
            }
        }
        Button("Save as Preset…") {
            guard let base = model.queue.effectivePreset(item) else { return }
            var p = base.duplicatedForEditing(named: "\(base.name) (mine)")
            p.settings = editor.settings
            model.presets.add(p)
        }
    }
}

// MARK: - Images

struct ImageSection: View {
    @Environment(AppModel.self) private var model
    let item: JobItem
    let editor: SettingsEditor

    var body: some View {
        let caps = model.capabilities
        let formats: [ContainerFormat] = [.heic, .jpeg, .png, .tiff, .gif, .bmp, .webp, .avif, .jpeg2000]
        if editor.settings.kind != .pdf {
            DeckPicker("Format", selection: editor.bind(\.image.format)) {
                ForEach(formats.filter { caps?.canWriteImage($0) ?? true }, id: \.self) { Text($0.displayName).tag($0) }
            }
            if [.heic, .jpeg, .avif, .jpeg2000, .webp].contains(editor.settings.image.format) {
                LabeledContent("Quality") {
                    HStack {
                        DeckFader(value: editor.bind(\.image.quality), in: 0.1...1)
                        Text("\(Int(editor.settings.image.quality * 100))").technical().frame(width: 28)
                    }
                }
            }
        }
        DeckPicker("Resize", selection: editor.bind(\.image.maxPixelSize)) {
            Text("Original size").tag(Int?.none)
            ForEach([4096, 3000, 2048, 1600, 1280, 1024, 640], id: \.self) { Text("Longest side \($0) px").tag(Int?.some($0)) }
        }
        Toggle("Remove metadata (location, camera)", isOn: editor.bind(\.image.stripMetadata))
        if editor.settings.kind == .frame {
            LabeledContent("Frame at") {
                TimeField(seconds: editor.bind(\.image.frameTime))
            }
        }
    }
}

struct ImagePictureSection: View {
    let editor: SettingsEditor

    var body: some View {
        DeckPicker("Rotate", selection: editor.bind(\.picture.rotation)) {
            Text("0°").tag(0)
            Text("90°").tag(90)
            Text("180°").tag(180)
            Text("270°").tag(270)
        }
        .deckPickerStyle(.segmented)
        Toggle("Flip horizontally", isOn: editor.bind(\.picture.flipHorizontal))
        Toggle("Flip vertically", isOn: editor.bind(\.picture.flipVertical))
        Toggle("Black & white", isOn: editor.bind(\.filters.grayscale))
    }
}

struct AnimationSection: View {
    let editor: SettingsEditor

    var body: some View {
        DeckPicker("Format", selection: editor.bind(\.animation.format)) {
            Text("GIF").tag(ContainerFormat.gif)
            Text("Animated PNG").tag(ContainerFormat.png)
            Text("Animated HEIC").tag(ContainerFormat.heics)
        }
        DeckPicker("Frame rate", selection: editor.bind(\.animation.fps)) {
            ForEach([8.0, 10, 12, 15, 20, 24, 30], id: \.self) { Text("\(Int($0)) fps").tag($0) }
        }
        DeckPicker("Width", selection: editor.bind(\.animation.maxWidth)) {
            ForEach([320, 480, 640, 800, 1080, 1280], id: \.self) { Text("\($0) px").tag($0) }
        }
        Toggle("Loop forever", isOn: editor.bind(\.animation.loopForever))
    }
}

struct UnsupportedInline: View {
    @Environment(AppModel.self) private var model
    let item: JobItem

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("CAN'T OPEN").font(Deck.display(40)).foregroundStyle(Deck.red)
            Text(item.info?.unsupportedReason?.message ?? String(localized: "macOS can't read this file."))
                .font(.system(size: 14, design: .monospaced))
                .fixedSize(horizontal: false, vertical: true)
            Button("Learn more") { model.unsupportedItem = item }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

extension Color {
    init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        self.init(.sRGB, red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }

    var hexString: String {
        let c = NSColor(self).usingColorSpace(.sRGB) ?? .white
        return String(format: "#%02X%02X%02X", Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
    }
}
