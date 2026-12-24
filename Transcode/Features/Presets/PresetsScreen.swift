import AppKit
import SwiftUI
import TranscodeCore

/// Presets: every format Transcode can make, and the ones you saved.
struct PresetsScreen: View {
    @Environment(AppModel.self) private var model
    @State private var selectedID: String?
    @State private var search = ""
    @FocusState private var searchFocused: Bool

    var body: some View {
        let selected = selectedID.flatMap { model.presets.preset(id: $0) } ?? model.queue.globalPreset
        VStack(spacing: 0) {
            TopBar {
                BarTitle(title: "Presets",
                         subtitle: String(localized: "\(model.presets.all.count - model.presets.user.count) built in · \(model.presets.user.count) yours"))
                Spacer(minLength: 8)
                BarSearchField(text: $search, prompt: "Find a preset", focus: $searchFocused)
                    .accessibilityLabel("Search presets")
                BarGroup {
                    BarIconButton(title: "Import Presets", symbol: "square.and.arrow.down", help: "Import presets from a file") { importPresets() }
                    BarIconButton(title: "Export Your Presets", symbol: "square.and.arrow.up", help: "Save your presets to a file") { exportPresets() }
                        .disabled(model.presets.user.isEmpty)
                }
            }
            .background { FindShortcut { searchFocused = true } }

            HStack(spacing: 0) {
                List(selection: Binding(get: { selected?.id }, set: { selectedID = $0 })) {
                    ForEach(model.presets.groups, id: \.self) { group in
                        let presets = model.presets.presets(in: group).filter(matches)
                        if !presets.isEmpty {
                            Section(group.displayName) {
                                ForEach(presets) { p in
                                    PresetRow(preset: p, inUse: p.id == model.queue.globalPresetID).tag(p.id)
                                }
                            }
                        }
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .overlay {
                    if !search.isEmpty && !model.presets.all.contains(where: matches) {
                        ContentUnavailableView.search(text: search)
                    }
                }
                .frame(maxWidth: .infinity)
                if let selected {
                    SidePanel { PresetDetail(preset: selected).id(selected.id) }
                }
            }
        }
    }

    private func matches(_ p: Preset) -> Bool {
        search.isEmpty || p.name.localizedCaseInsensitiveContains(search) || p.summary.localizedCaseInsensitiveContains(search)
    }

    private func importPresets() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let added = try model.presets.importFile(url)
            if let first = added.first { selectedID = first.id }
        } catch {
            model.alert = AppAlert(title: String(localized: "Couldn't import presets"), message: error.localizedDescription)
        }
    }

    private func exportPresets() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Transcode Presets.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try model.presets.exportData(model.presets.user).write(to: url, options: .atomic)
        } catch {
            model.alert = AppAlert(title: String(localized: "Couldn't export presets"), message: error.localizedDescription)
        }
    }
}

private struct PresetRow: View {
    let preset: Preset
    let inUse: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: PresetSymbols.preset(preset))
                .foregroundStyle(.secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(preset.name).lineLimit(1)
                Text(FormatChip.text(preset.settings)).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 6)
            if inUse {
                Text("In Use")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Studio.accent)
            }
            if !preset.isBuiltIn {
                Image(systemName: "person.crop.circle").foregroundStyle(.secondary).help("Your preset")
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

private struct PresetDetail: View {
    @Environment(AppModel.self) private var model
    let preset: Preset
    @State private var name = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(preset.isBuiltIn ? "Built-in Preset" : "Your Preset")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                if preset.isBuiltIn {
                    Text(preset.name).font(.title3.weight(.semibold))
                } else {
                    TextField("Preset name", text: $name)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { model.presets.rename(preset.id, to: name) }
                }
                if !preset.summary.isEmpty {
                    Text(preset.summary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                InfoGroup(title: "What It Makes", rows: PresetDescription.rows(preset.settings).map { ($0.0, $0.1) })
                VStack(spacing: 8) {
                    PanelButton(title: preset.id == model.queue.globalPresetID ? "In Use for the Queue" : "Use for the Queue",
                                symbol: "checkmark.circle", prominent: true) {
                        model.queue.globalPresetID = preset.id
                        model.queue.refreshAllSummaries()
                        model.sidebarSelection = .queue
                    }
                    .disabled(preset.id == model.queue.globalPresetID)
                    PanelButton(title: "Duplicate", symbol: "plus.square.on.square") { model.presets.add(preset.duplicatedForEditing()) }
                    if !preset.isBuiltIn {
                        PanelButton(title: "Delete Preset", symbol: "trash", role: .destructive) {
                            model.alert = AppAlert(
                                title: String(localized: "Delete “\(preset.name)”?"),
                                message: String(localized: "It's removed from your presets. Files you already converted aren't affected."),
                                confirm: String(localized: "Delete"), cancel: String(localized: "Cancel"), destructive: true
                            ) { model.presets.remove(preset.id) }
                        }
                    }
                }
                if preset.isBuiltIn {
                    Text("Built-in presets can't be changed. Duplicate one to make your own version.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(16)
        }
        .onAppear { name = preset.name }
    }
}
