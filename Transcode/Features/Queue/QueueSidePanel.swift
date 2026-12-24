import AppKit
import SwiftUI
import TranscodeCore

/// The panel on the right of the Queue: Details (what the file is and becomes) and Edit (its own settings).
struct QueueSidePanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            CapsuleTabs(selection: $model.inspectorTab, tabs: [
                (AppModel.InspectorTab.details, "Details", "info.circle"),
                (AppModel.InspectorTab.edit, "Edit", "slider.horizontal.3"),
            ])
            .padding(10)
            Group {
                switch model.inspectorTab {
                case .details: DetailsTab()
                case .edit: InspectorView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }
}

private struct DetailsTab: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let selected = model.queue.selectedItems
        if selected.count > 1 {
            MultipleSelection(items: selected)
        } else if let item = model.focusedItem {
            FileDetails(item: item)
        } else {
            ContentUnavailableView {
                Label("No file selected", systemImage: "cursorarrow.click")
            } description: {
                Text("Click a file to see what it is now, what it becomes, and where it saves. Use ↑ and ↓ to move between files and Space to preview.")
            }
        }
    }
}

private struct MultipleSelection: View {
    @Environment(AppModel.self) private var model
    let items: [JobItem]

    var body: some View {
        let bytes = items.compactMap { $0.info?.fileSize }.reduce(0, +)
        VStack(alignment: .leading, spacing: 14) {
            Text("\(items.count) files selected").font(.title3.weight(.semibold))
            if bytes > 0 { Text("\(formatBytes(bytes)) in all").foregroundStyle(.secondary) }
            VStack(spacing: 8) {
                PanelButton(title: "Convert Selected", symbol: "arrow.trianglehead.2.clockwise") {
                    Task { await model.queue.convert(items.map(\.id)) }
                }
                .disabled(!items.contains { $0.status.canConvert && !$0.isUnsupported })
                if items.filter({ ($0.info?.kind ?? $0.kind) == .video }).count > 1 {
                    PanelButton(title: "Merge into One Video", symbol: "rectangle.stack") { model.queue.mergeSelected() }
                }
                if items.contains(where: { ($0.info?.kind ?? $0.kind) == .image }) {
                    PanelButton(title: "Stitch into a PDF", symbol: "doc.richtext") { model.queue.stitchSelectedIntoPDF() }
                }
                PanelButton(title: "Remove from Queue", symbol: "trash", role: .destructive) {
                    model.queue.remove(Set(items.map(\.id)), undoManager: NSApp.keyWindow?.undoManager)
                }
                .disabled(items.contains { $0.status.isActive })
            }
            Spacer(minLength: 0)
        }
        .padding(16)
    }
}

/// One file: preview, now and after, where it saves, and its actions.
private struct FileDetails: View {
    @Environment(AppModel.self) private var model
    let item: JobItem

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                JobThumbnail(item: item)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .overlay(alignment: .bottomTrailing) {
                        if let d = item.info?.duration, d > 0 { Badge(text: formatDuration(d)).padding(8) }
                    }
                    .modifier(KindFrame(item: item))
                Text(item.displayName)
                    .font(.headline)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)

                if item.isUnsupported {
                    Label(item.info?.unsupportedReason?.message ?? String(localized: "macOS can't open this file."), systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    PanelButton(title: "Why Can't This Be Converted?", symbol: "questionmark.circle") { model.unsupportedItem = item }
                } else {
                    if item.status.isActive {
                        // Controls first, so they're in reach without scrolling. Progress itself is on the file.
                        liveControls
                        if !liveRows.isEmpty { InfoGroup(title: "Right Now", rows: liveRows) }
                    } else {
                        InfoGroup(title: "Now", rows: inRows)
                    }
                    InfoGroup(title: item.result != nil ? "Result" : "After Converting", rows: outRows)
                    if let line = newFile {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.result != nil ? "Saved As" : "Saves As").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                            Text(line)
                                .lineLimit(3)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }
                    }
                }
                if item.status == .failed, let message = item.failure?.message {
                    Label(message, systemImage: "xmark.octagon.fill").foregroundStyle(.red)
                }

                if !item.status.isActive { actions }
            }
            .padding(16)
        }
    }

    /// Pause, compare and skip, while this file converts.
    @ViewBuilder private var liveControls: some View {
        VStack(spacing: 8) {
            if item.status == .paused {
                PanelButton(title: "Resume", symbol: "play.fill") { Task { await model.queue.resume(item.id) } }
            } else {
                PanelButton(title: "Pause This File", symbol: "pause.fill") { Task { await model.queue.pause(item.id) } }
            }
            if (item.info?.kind ?? item.kind) == .video {
                PanelButton(title: "Live Before and After", symbol: "rectangle.split.2x1") { model.showPreview = true }
            }
            PanelButton(title: "Skip This File", symbol: "forward.end") { Task { await model.queue.cancel(item.id) } }
        }
        Toggle(isOn: Binding(get: { model.settings.coolDownWhenHot }, set: { model.settings.coolDownWhenHot = $0 })) {
            Text("Keep my Mac cool").frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .help("Slows down when your Mac gets warm")
    }

    /// What the file's own row doesn't say: speed, size so far and which pass.
    private var liveRows: [(String, String)] {
        guard let p = item.progress else { return [] }
        var rows: [(String, String)] = []
        if p.framesPerSecond > 0 { rows.append((String(localized: "Speed"), "\(Int(p.framesPerSecond)) fps")) }
        if p.bytesWritten > 0 { rows.append((String(localized: "Written"), formatBytes(p.bytesWritten))) }
        if p.passCount > 1 { rows.append((String(localized: "Pass"), String(localized: "\(p.pass) of \(p.passCount)"))) }
        return rows
    }

    private var actions: some View {
        VStack(spacing: 8) {
            if let url = item.result?.outputURL {
                PanelButton(title: "Open", symbol: "arrow.up.forward.app") { NSWorkspace.shared.open(url) }
                PanelButton(title: "Show in Finder", symbol: "folder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                PanelButton(title: "Compare Before and After", symbol: "rectangle.split.2x1") { model.compareItem = item }
            } else if !item.isUnsupported {
                if item.status == .failed {
                    PanelButton(title: "Retry", symbol: "arrow.clockwise", prominent: true) {
                        Task { await model.queue.retry(item.id, software: false) }
                    }
                }
                PanelButton(title: "Change Settings for This File", symbol: "slider.horizontal.3") { model.editSelectedFile() }
                if (item.info?.kind ?? item.kind) == .video {
                    PanelButton(title: "Preview", symbol: "play.rectangle") { model.showPreview = true }
                }
            }
            PanelButton(title: "Remove from Queue", symbol: "trash", role: .destructive) {
                model.queue.remove([item.id], undoManager: NSApp.keyWindow?.undoManager)
            }
        }
    }

    /// The full place and name, so nobody has to guess where it went.
    private var newFile: String? {
        if let url = item.result?.outputURL { return (url.path as NSString).abbreviatingWithTildeInPath }
        guard let p = model.queue.outputPreview(item) else { return nil }
        let folder = (item.primaryURL.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
        switch model.settings.outputRule {
        case .sameFolder: return "\(folder)/\(p.fileName)"
        case .replaceOriginal: return String(localized: "\(folder)/\(p.fileName) (replaces the original, which goes to the Trash)")
        case .ask: return String(localized: "\(p.fileName), in a folder you choose when you convert")
        case .fixedFolder:
            let f = model.settings.fixedFolderPath.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "—"
            return "\(f)/\(p.fileName)"
        }
    }

    private var inRows: [(String, String)] {
        guard let info = item.info else { return [(String(localized: "File"), item.isAnalyzing ? String(localized: "Reading…") : "—")] }
        var rows: [(String, String)] = [(String(localized: "Type"), info.url.pathExtension.uppercased())]
        if let v = info.primaryVideo {
            rows.append((String(localized: "Video"), "\(v.codec?.shortName ?? v.codecFourCC.uppercased())\(v.bitDepth > 8 ? " \(v.bitDepth)-bit" : "")\(v.hdr.isHDR ? " HDR" : "")"))
            rows.append((String(localized: "Size"), "\(v.displayWidth)×\(v.displayHeight)"))
            if v.nominalFrameRate > 0 { rows.append((String(localized: "Frame Rate"), String(format: "%.2f fps", v.nominalFrameRate))) }
        }
        if let a = info.audio.first {
            rows.append((String(localized: "Audio"), "\(a.codecName) \(a.channels == 6 ? "5.1" : (a.channels == 1 ? String(localized: "mono") : String(localized: "stereo")))"))
        }
        if let i = info.image { rows.append((String(localized: "Image"), "\(i.width)×\(i.height)")) }
        if info.duration > 0 { rows.append((String(localized: "Length"), formatDuration(info.duration))) }
        if info.fileSize > 0 { rows.append((String(localized: "File Size"), formatBytes(info.fileSize))) }
        return rows
    }

    private var outRows: [(String, String)] {
        if let r = item.result {
            var rows: [(String, String)] = [(String(localized: "File Size"), formatBytes(r.outputBytes))]
            if let inBytes = item.info?.fileSize, inBytes > 0 {
                rows.append((String(localized: "Change"), SizeText.change(from: inBytes, to: r.outputBytes)))
            }
            for (i, part) in r.summary.components(separatedBy: " · ").prefix(4).enumerated() {
                rows.append((i == 0 ? String(localized: "Made") : "", part))
            }
            if r.averageFPS > 0 { rows.append((String(localized: "Speed"), String(format: "%.0f fps", r.averageFPS))) }
            return rows
        }
        let preset = model.queue.effectivePreset(item)
        var rows: [(String, String)] = [(String(localized: "Format"), item.customSettings != nil ? String(localized: "Your own settings") : (preset?.name ?? "—"))]
        if let plan = item.planSummary, !plan.isEmpty {
            rows.append((String(localized: "Becomes"), plan.replacingOccurrences(of: " · ", with: ", ")))
        }
        return rows
    }
}

/// A titled group of label/value rows.
struct InfoGroup: View {
    let title: LocalizedStringKey
    let rows: [(String, String)]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            VStack(spacing: 5) {
                // Indexed: several rows share an empty label.
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    HStack(alignment: .firstTextBaseline) {
                        Text(row.0).foregroundStyle(.secondary)
                        Spacer(minLength: 10)
                        Text(row.1).multilineTextAlignment(.trailing).lineLimit(4)
                    }
                }
            }
            .padding(12)
            .background(Studio.well, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .accessibilityElement(children: .combine)
    }
}

/// A full-width action in the side panel.
struct PanelButton: View {
    let title: LocalizedStringKey
    let symbol: String
    var role: ButtonRole? = nil
    var prominent = false
    let action: () -> Void

    var body: some View {
        Button(role: role, action: action) {
            Label(title, systemImage: symbol)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(SlotButtonStyle(prominent: prominent, destructive: role == .destructive))
    }
}

/// A dark slot button, blue for the main action.
struct SlotButtonStyle: ButtonStyle {
    var prominent = false
    var destructive = false
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        configuration.label
            .font(.body.weight(prominent ? .semibold : .medium))
            .lineLimit(1)
            .foregroundStyle(destructive ? Studio.redText : .white.opacity(0.92))
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(shape.fill(prominent ? Studio.blue : Studio.button))
            .overlay(shape.fill(.white.opacity(configuration.isPressed ? 0.14 : (isHovered && isEnabled ? 0.07 : 0))))
            .opacity(isEnabled ? 1 : 0.45)
            .contentShape(shape)
            .onHover { isHovered = $0 }
    }
}
