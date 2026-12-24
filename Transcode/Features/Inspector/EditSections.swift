import AppKit
import ImageIO
import SwiftUI
import TranscodeCore
import UniformTypeIdentifiers

// MARK: - Edit

/// Trim and cut on a timeline, speed, fades. The one place for "change what's in the file".
struct EditSection: View {
    @Environment(AppModel.self) private var model
    let item: JobItem
    let editor: SettingsEditor
    let duration: Double

    var body: some View {
        let s = editor.settings
        TimelineEditor(item: item, editor: editor, duration: duration)
        if s.video.mode == .copy, s.edit.isIdentity, item.overrides.removedRanges == nil,
           item.overrides.trimStart != nil || item.overrides.trimEnd != nil {
            Toggle("Precise cut (re-encode edges)", isOn: editor.bindOverride(\.preciseTrim))
                .help("Copying cuts on keyframes; precise re-encodes so the cut lands on the exact frame.")
        }
        Picker("Speed", selection: editor.bind(\.edit.speed)) {
            Section("Slow motion") {
                Text("0.25×").tag(0.25)
                Text("0.5×").tag(0.5)
                Text("0.75×").tag(0.75)
            }
            Text("Normal").tag(1.0)
            Section("Faster") {
                Text("1.25×").tag(1.25)
                Text("1.5×").tag(1.5)
                Text("2×").tag(2.0)
            }
            Section("Timelapse") {
                Text("4×").tag(4.0)
                Text("8×").tag(8.0)
                Text("16×").tag(16.0)
            }
        }
        if s.edit.speed != 1 {
            Text(speedNote(s))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if s.edit.speed < 1, item.kind == .video, model.capabilities?.frameInterpolation == true {
            Toggle("Smooth slow motion", isOn: editor.bind(\.edit.smoothSlowMotion))
                .help("Creates in-between frames with Apple's frame interpolation instead of repeating frames.")
        }
        fadePicker("Fade in", \.edit.fadeIn)
        fadePicker("Fade out", \.edit.fadeOut)
    }

    private func speedNote(_ s: EncodeSettings) -> String {
        let length = formatDuration(max(0, keptDuration) / s.edit.speed)
        if s.edit.dropsAudio { return String(localized: "New length \(length). Timelapses don't keep the sound.") }
        return String(localized: "New length \(length). Voices keep their natural pitch.")
    }

    private var keptDuration: Double {
        let start = item.overrides.trimStart ?? 0
        let end = item.overrides.trimEnd ?? duration
        let cut = (item.overrides.removedRanges ?? []).reduce(0) { $0 + max(0, min($1.end, end) - max($1.start, start)) }
        return end - start - cut
    }

    private func fadePicker(_ label: LocalizedStringKey, _ kp: WritableKeyPath<EncodeSettings, Double>) -> some View {
        Picker(label, selection: editor.bind(kp)) {
            Text("Off").tag(0.0)
            Text("½ second").tag(0.5)
            Text("1 second").tag(1.0)
            Text("2 seconds").tag(2.0)
            Text("3 seconds").tag(3.0)
        }
    }
}

// MARK: - Enhance

/// Picture improvements. AI options appear only when this Mac supports them.
struct EnhanceSection: View {
    @Environment(AppModel.self) private var model
    let item: JobItem
    let editor: SettingsEditor

    var body: some View {
        let caps = model.capabilities
        let v = item.info?.primaryVideo
        PreviewPanel(item: item).id(item.id)
        if let scales = caps?.superResolutionScales, !scales.isEmpty, let v {
            Picker("AI upscale", selection: editor.bind(\.enhance.upscale)) {
                Text("Off").tag(1)
                ForEach(scales, id: \.self) { f in
                    Text("\(f)× · \(v.displayWidth * f)×\(v.displayHeight * f)").tag(f)
                }
            }
            .help("Apple's super-resolution adds real detail instead of blurring when making video bigger.")
        }
        if caps?.frameInterpolation == true, let v {
            let options = [60.0, 120.0].filter { $0 > v.nominalFrameRate + 1 }
            if !options.isEmpty {
                Picker("Smoother motion", selection: editor.bind(\.enhance.frameRateBoost)) {
                    Text("Off").tag(0.0)
                    ForEach(options, id: \.self) { Text("\(Int($0)) fps").tag($0) }
                }
                .help("Apple's frame interpolation creates in-between frames for silky motion.")
            }
        }
        strength("Noise reduction", \.filters.denoise)
        strength("Sharpen", \.filters.sharpen)
        Picker("Deinterlace", selection: editor.bind(\.filters.deinterlace)) {
            Text("Off").tag(DeinterlaceMode.off)
            Text("When interlaced").tag(DeinterlaceMode.auto)
            Text("Always").tag(DeinterlaceMode.on)
        }
        Toggle("Black & white", isOn: editor.bind(\.filters.grayscale))
    }

    private func strength(_ label: LocalizedStringKey, _ kp: WritableKeyPath<EncodeSettings, FilterStrength>) -> some View {
        Picker(label, selection: editor.bind(kp)) {
            Text("Off").tag(FilterStrength.off)
            Text("Light").tag(FilterStrength.light)
            Text("Medium").tag(FilterStrength.medium)
            Text("Strong").tag(FilterStrength.strong)
        }
    }
}

// MARK: - Watermark

struct WatermarkSection: View {
    let item: JobItem
    let editor: SettingsEditor

    var body: some View {
        let w = editor.settings.watermark
        Picker("Watermark", selection: editor.bind(\.watermark.kind)) {
            Text("None").tag(WatermarkSettings.Kind.none)
            Text("Text").tag(WatermarkSettings.Kind.text)
            Text("Logo").tag(WatermarkSettings.Kind.image)
        }
        switch w.kind {
        case .none:
            EmptyView()
        case .text:
            TextField("Text", text: editor.bind(\.watermark.text), prompt: Text("© Your name"))
        case .image:
            LabeledContent("Logo") {
                HStack {
                    if let data = w.imageData, let image = NSImage(data: data) {
                        Image(nsImage: image).resizable().scaledToFit().frame(height: 28)
                    }
                    Button(w.imageData == nil ? "Choose…" : "Change…", action: chooseLogo)
                }
            }
        }
        if w.kind != .none {
            Picker("Position", selection: editor.bind(\.watermark.position)) {
                Image(systemName: "arrow.up.left").help("Top left").tag(WatermarkSettings.Position.topLeft)
                Image(systemName: "arrow.up.right").help("Top right").tag(WatermarkSettings.Position.topRight)
                Image(systemName: "circle.circle").help("Centre").tag(WatermarkSettings.Position.center)
                Image(systemName: "arrow.down.left").help("Bottom left").tag(WatermarkSettings.Position.bottomLeft)
                Image(systemName: "arrow.down.right").help("Bottom right").tag(WatermarkSettings.Position.bottomRight)
            }
            .pickerStyle(.segmented)
            LabeledContent("Size") { Slider(value: editor.bind(\.watermark.size), in: 0.06...0.5) }
            LabeledContent("Opacity") { Slider(value: editor.bind(\.watermark.opacity), in: 0.15...1) }
        }
    }

    private func chooseLogo() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.message = String(localized: "Choose a logo. PNGs with transparency look best.")
        guard panel.runModal() == .OK, let url = panel.url, let data = ImageData.downscaledPNG(url, maxPixel: 1024) else { return }
        editor.bind(\.watermark.imageData).wrappedValue = data
    }
}

// MARK: - Metadata

struct MetadataSection: View {
    let item: JobItem
    let editor: SettingsEditor

    var body: some View {
        Toggle("Keep the original's metadata", isOn: editor.bind(\.options.preserveMetadata))
        TextField("Title", text: Binding(
            get: { item.overrides.metadataTitle ?? "" },
            set: { editor.bindOverride(\.metadataTitle).wrappedValue = $0.isEmpty ? nil : $0 }),
                  prompt: Text(item.primaryURL.deletingPathExtension().lastPathComponent))
        TextField("Artist", text: field(\.artist))
        TextField("Album", text: field(\.album))
        TextField("Year", text: field(\.year))
        TextField("Comment", text: field(\.comment), axis: .vertical).lineLimit(1...3)
        LabeledContent("Cover art") {
            HStack {
                if let data = item.overrides.metadata?.artwork, let image = NSImage(data: data) {
                    Image(nsImage: image).resizable().scaledToFill().frame(width: 40, height: 40).clipShape(.rect(cornerRadius: 6))
                    Button("Remove") { setArtwork(nil) }
                }
                Button(item.overrides.metadata?.artwork == nil ? "Choose…" : "Change…", action: chooseArtwork)
            }
        }
    }

    private func field(_ kp: WritableKeyPath<MetadataEdits, String?>) -> Binding<String> {
        Binding(
            get: { item.overrides.metadata?[keyPath: kp] ?? "" },
            set: { value in
                var m = item.overrides.metadata ?? MetadataEdits()
                m[keyPath: kp] = value.isEmpty ? nil : value
                editor.bindOverride(\.metadata).wrappedValue = m.isEmpty ? nil : m
            })
    }

    private func setArtwork(_ data: Data?) {
        var m = item.overrides.metadata ?? MetadataEdits()
        m.artwork = data
        editor.bindOverride(\.metadata).wrappedValue = m.isEmpty ? nil : m
    }

    private func chooseArtwork() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url, let data = ImageData.downscaledJPEG(url, maxPixel: 1400) else { return }
        setArtwork(data)
    }
}

// MARK: - Split

struct SplitControls: View {
    let item: JobItem
    let editor: SettingsEditor

    var body: some View {
        let s = editor.settings.split
        Picker("Split into parts", selection: editor.bind(\.split.mode)) {
            Text("Don't split").tag(SplitSettings.Mode.off)
            Text("Every few minutes").tag(SplitSettings.Mode.duration)
            Text("By file size").tag(SplitSettings.Mode.size)
            if !(item.info?.chapters ?? []).isEmpty { Text("At each chapter").tag(SplitSettings.Mode.chapters) }
        }
        switch s.mode {
        case .duration:
            LabeledContent("Part length") {
                HStack(spacing: 4) {
                    TextField("", value: editor.bind(\.split.minutes), format: .number.precision(.fractionLength(0...1)))
                        .multilineTextAlignment(.trailing).frame(width: 56)
                    Text("minutes").foregroundStyle(.secondary)
                }
            }
        case .size:
            LabeledContent("Largest part") {
                HStack(spacing: 4) {
                    TextField("", value: editor.bind(\.split.megabytes), format: .number.precision(.fractionLength(0...1)))
                        .multilineTextAlignment(.trailing).frame(width: 56)
                    Text("MB").foregroundStyle(.secondary)
                }
            }
        default:
            EmptyView()
        }
    }
}

// MARK: - Image helpers

enum ImageData {
    static func downscaledPNG(_ url: URL, maxPixel: Int) -> Data? { encode(url, maxPixel: maxPixel, type: .png) }
    static func downscaledJPEG(_ url: URL, maxPixel: Int) -> Data? { encode(url, maxPixel: maxPixel, type: .jpeg) }

    private static func encode(_ url: URL, maxPixel: Int, type: UTType) -> Data? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixel,
              ] as CFDictionary) else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }
}

// MARK: - Contact sheet

struct ContactSheetSection: View {
    let editor: SettingsEditor

    private let grids: [(Int, Int)] = [(3, 3), (4, 3), (4, 4), (5, 5), (4, 6), (6, 8)]

    var body: some View {
        let s = editor.settings.contactSheet
        Picker("Grid", selection: Binding(
            get: { "\(s.columns)x\(s.rows)" },
            set: { tag in
                let parts = tag.split(separator: "x").compactMap { Int($0) }
                guard parts.count == 2 else { return }
                editor.bind(\.contactSheet.columns).wrappedValue = parts[0]
                editor.bind(\.contactSheet.rows).wrappedValue = parts[1]
            })) {
            ForEach(grids.map { "\($0.0)x\($0.1)" }, id: \.self) { tag in
                let p = tag.split(separator: "x")
                Text("\(p[0]) × \(p[1]) (\((Int(p[0]) ?? 0) * (Int(p[1]) ?? 0)) frames)").tag(tag)
            }
        }
        Picker("Width", selection: editor.bind(\.contactSheet.width)) {
            ForEach([1200, 1600, 2400, 3200], id: \.self) { Text("\($0) px").tag($0) }
        }
        Picker("Format", selection: editor.bind(\.contactSheet.format)) {
            ForEach(ContactSheet.formats, id: \.self) { Text($0.displayName).tag($0) }
        }
        Toggle("Timestamps on each frame", isOn: editor.bind(\.contactSheet.showTimestamps))
        Toggle("File details at the top", isOn: editor.bind(\.contactSheet.showHeader))
    }
}
