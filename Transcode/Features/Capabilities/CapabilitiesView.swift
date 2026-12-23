import SwiftUI
import TranscodeCore

/// Help › What can Transcode convert? — the live capability table for this Mac.
struct CapabilitiesView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    var inSheet = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
                    header
                    if let caps = model.capabilities {
                        videoEncoders(caps)
                        decoders(caps)
                        audio(caps)
                        images(caps)
                        limits
                    } else {
                        ProgressView("Checking this Mac…")
                    }
                }
                .padding(Tokens.Spacing.xl)
            }
            if inSheet {
                Divider()
                HStack {
                    Spacer()
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                }
                .padding()
            }
        }
        .frame(width: 640, height: 640)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("What can Transcode convert?").font(.system(.title, design: .monospaced).weight(.bold))
            Text("Transcode only uses the media engines built into macOS, so what it can do depends on your Mac. This is what \(model.capabilities?.chipName ?? "this Mac") supports.")
                .foregroundStyle(.secondary)
        }
    }

    private func card<C: View>(_ title: LocalizedStringKey, _ symbol: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Label { Text(title) } icon: { PixelIcon(PixelIcons.symbol(symbol)) }.font(.system(.headline, design: .monospaced))
            content()
        }
        .padding(Tokens.Spacing.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: .rect(cornerRadius: Tokens.Radius.card))
    }

    private func row(_ name: String, _ status: Status, _ note: String = "") -> some View {
        HStack {
            PixelIcon(PixelIcons.symbol(status.symbol), size: 12).foregroundStyle(status.color).frame(width: 18)
            Text(name)
            Spacer()
            Text(note.isEmpty ? status.label : note).foregroundStyle(.secondary).font(.system(.body, design: .monospaced))
        }
        .accessibilityElement(children: .combine)
    }

    private enum Status {
        case hardware, software, yes, no
        var symbol: String {
            switch self {
            case .hardware: "bolt.fill"
            case .software, .yes: "checkmark.circle.fill"
            case .no: "minus.circle"
            }
        }
        var color: Color {
            switch self {
            case .hardware: Deck.red
            case .software, .yes: Deck.good
            case .no: .secondary
            }
        }
        var label: String {
            switch self {
            case .hardware: String(localized: "Hardware")
            case .software: String(localized: "Software only")
            case .yes: String(localized: "Supported")
            case .no: String(localized: "Not on this Mac")
            }
        }
    }

    private func videoEncoders(_ caps: Capabilities) -> some View {
        card("Video encoders", "film") {
            ForEach([VideoCodec.h264, .hevc, .av1, .prores422, .prores4444, .jpeg], id: \.self) { c in
                let e = caps.encoder(c)
                var note = ""
                if c == .hevc, let e, e.hasHardware {
                    note = [e.supportsTenBit ? "10-bit" : nil, e.supports422 ? "4:2:2" : nil, "Hardware"].compactMap { $0 }.joined(separator: " · ")
                }
                if c.isProRes { note = e?.hasHardware == true ? "Proxy → 4444 XQ · Hardware" : "" }
                return row(c == .prores422 ? "ProRes 422 family" : (c == .prores4444 ? "ProRes 4444 family" : c.displayName),
                           e?.hasHardware == true ? .hardware : (e != nil ? .software : .no), note)
            }
            Text("Transcode is tuned for \(caps.mediaEngineCount) video encoder\(caps.mediaEngineCount == 1 ? "" : "s") on this Mac.")
                .font(.system(.subheadline, design: .monospaced)).foregroundStyle(.secondary)
        }
    }

    private func decoders(_ caps: Capabilities) -> some View {
        card("Hardware decoding", "cpu") {
            ForEach(["H.264", "HEVC", "AV1", "ProRes", "VP9"], id: \.self) { name in
                row(name, caps.hardwareDecode[name] == true ? .hardware : .no,
                    caps.hardwareDecode[name] == true ? "" : (name == "VP9" ? String(localized: "Not decodable by macOS") : String(localized: "Software or unsupported")))
            }
        }
    }

    private func audio(_ caps: Capabilities) -> some View {
        card("Audio", "waveform") {
            let codecs: [(AudioCodec, ContainerFormat)] = [(.aac, .m4a), (.heAAC, .m4a), (.alac, .m4a), (.pcm24, .wav), (.opus, .opus), (.flac, .flac)]
            ForEach(codecs, id: \.0) { c, container in
                row(c.displayName, caps.canWriteAudio(c, in: container) ? .yes : .no, caps.canWriteAudio(c, in: container) ? container.displayName : "")
            }
            row("MP3", .no, String(localized: "Decode only — use AAC instead"))
            row("AC-3 / E-AC-3", .yes, String(localized: "Pass-through"))
        }
    }

    private func images(_ caps: Capabilities) -> some View {
        card("Images", "photo") {
            let formats: [ContainerFormat] = [.heic, .jpeg, .png, .tiff, .gif, .webp, .avif, .jpeg2000, .bmp]
            ForEach(formats, id: \.self) { f in
                row(f.displayName, caps.canWriteImage(f) ? .yes : .no, caps.canWriteImage(f) ? "" : String(localized: "Read only on this Mac"))
            }
        }
    }

    private var limits: some View {
        card("Can't be opened", "nosign") {
            Text("WMV, RealMedia, VP8, Theora, Sorenson and VP6 (old Flash video), DTS, Dolby TrueHD, Speex, and picture subtitles (PGS, VobSub). macOS has no decoder for these, and Transcode doesn't bundle third-party codecs.")
                .font(.system(.body, design: .monospaced))
                .fixedSize(horizontal: false, vertical: true)
            Text("MKV, WebM, Ogg (Opus, Vorbis, FLAC) and FLV open directly. Transcode rewraps them for macOS without re-encoding the video (H.264, HEVC, AV1, VP9), keeping text subtitles and chapters.")
                .font(.system(.body, design: .monospaced)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("Outputs are MP4, MOV, M4V, MKV, M4A, M4B (audiobook), FLAC, Opus, CAF, WAV and AIFF for media, and ImageIO formats for pictures. WebM and MP3 can't be written: macOS has no VP8/VP9 or MP3 encoder.")
                .font(.system(.body, design: .monospaced)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct UnsupportedSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var model
    let item: JobItem

    var body: some View {
        VStack(spacing: Tokens.Spacing.l) {
            PixelIcon("images", size: 48)
                .foregroundStyle(.secondary)
                .overlay(alignment: .bottomTrailing) {
                    PixelIcon("cancel", size: 24).foregroundStyle(Deck.red).background(Deck.body).offset(x: 8, y: 6)
                }
            Text("“\(item.displayName)” can't be opened").font(.system(.title3, design: .monospaced).weight(.semibold)).multilineTextAlignment(.center)
            Text(item.info?.unsupportedReason?.message ?? String(localized: "macOS couldn't read this file."))
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Remux to MP4 with ffmpeg (keeps quality):").font(.system(.subheadline, design: .monospaced)).foregroundStyle(.secondary)
                Text("ffmpeg -i \"\(item.primaryURL.lastPathComponent)\" -c copy \"\(item.primaryURL.deletingPathExtension().lastPathComponent).mp4\"")
                    .font(.system(.subheadline, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary, in: .rect(cornerRadius: 8))
                Text("Remuxing only helps when the codecs inside are ones macOS can decode; VP8 or DTS need a full re-encode.").font(.system(.subheadline, design: .monospaced)).foregroundStyle(.tertiary)
            }
            HStack {
                Button("What can Transcode convert?") { dismiss(); model.showCapabilities = true }
                Spacer()
                Button("Remove from Queue") { model.queue.remove([item.id]); dismiss() }
                Button("OK") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(Tokens.Spacing.xl)
        .frame(width: 500)
    }
}

/// Menu-bar quick drop (optional, off by default).
struct QuickDropView: View {
    @Environment(AppModel.self) private var model
    @State private var targeted = false
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: Tokens.Spacing.m) {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                .foregroundStyle(targeted ? Deck.red : .secondary.opacity(0.5))
                .frame(height: 110)
                .overlay {
                    VStack(spacing: 6) {
                        PixelIcon("download")
                        Text("Drop to convert with \(model.queue.globalPreset?.name ?? "")").font(.system(.body, design: .monospaced))
                    }
                    .foregroundStyle(targeted ? Deck.red : .secondary)
                }
                .onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
                    loadURLs(providers) { urls in
                        model.queue.add(urls: urls)
                        Task { await model.queue.convertAll() }
                    }
                    return true
                }
            if model.queue.hasWork {
                ProgressView(value: model.queue.overallProgress) {
                    Text("Converting \(model.queue.activeItems.count)").font(.system(.subheadline, design: .monospaced))
                }
            } else if let s = model.queue.lastBatchSummary {
                Label { Text(s) } icon: { PixelIcon("check", size: 12) }.font(.system(.subheadline, design: .monospaced)).foregroundStyle(.secondary)
            }
            HStack {
                Button("Open Transcode") {
                    openWindow(id: "main")
                    NSApp.activate()
                }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
            
        }
        .padding()
        .frame(width: 280)
    }
}

/// Acknowledgements, including Sparkle's licence.
enum AcknowledgementsWindow {
    static func show() {
        let text = """
        Transcode is built entirely on Apple frameworks: AVFoundation, VideoToolbox, Core Image, Metal, ImageIO, \
        AudioToolbox and SwiftUI.

        Pixelarticons — Copyright (c) 2019 Gerrit Halfmann (https://github.com/halfmage/pixelarticons). MIT License; \
        the licence ships inside the app as Pixelarticons-LICENSE.txt.

        Handjet font — Copyright 2018 The Handjet Project Authors (https://github.com/rosettatype/Handjet/). Licensed \
        under the SIL Open Font License, Version 1.1; the licence ships inside the app as Handjet-OFL.txt.

        Sparkle — https://sparkle-project.org
        Copyright (c) 2006-2013 Andy Matuschak.
        Copyright (c) 2009-2013 Elgato Systems GmbH.
        Copyright (c) 2011-2014 Kornel Lesiński.
        Copyright (c) 2015-2017 Mayur Pawashe.
        Copyright (c) 2014 C.W. Betts.
        Copyright (c) 2014 Petroules Corporation.
        Copyright (c) 2014 Big Nerd Ranch.
        All rights reserved.

        Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated \
        documentation files (the "Software"), to deal in the Software without restriction, including without limitation \
        the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to \
        permit persons to whom the Software is furnished to do so, subject to the following conditions:

        The above copyright notice and this permission notice shall be included in all copies or substantial portions of \
        the Software.

        THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE \
        WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR \
        COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR \
        OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

        Sparkle also includes ed25519 (zlib licence, Orson Peters) and portions of bsdiff (BSD licence, Colin Percival).
        """
        DeckAuxWindow.show(id: "acknowledgements", title: "Acknowledgements", size: CGSize(width: 560, height: 520)) {
            VStack(alignment: .leading, spacing: 12) {
                Text("ACKNOWLEDGEMENTS").font(Deck.display(44))
                ScrollView {
                    Text(text)
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(12)
                .background(Deck.field, in: RoundedRectangle(cornerRadius: Deck.Size.radius, style: .continuous))
            }
        }
    }
}
