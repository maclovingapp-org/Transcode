import SwiftUI
import TranscodeCore

/// Choose a format for every file: kinds on the left, formats on the right, and what to aim for below.
struct FormatSheet: View {
    @Environment(AppModel.self) private var model
    @State private var group: PresetGroup?

    var body: some View {
        let q = model.queue
        let groups = model.presets.groups
        let shown = group ?? model.presets.preset(id: q.globalPresetID)?.group ?? groups.first
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Choose a Format").font(.title).accessibilityAddTraits(.isHeader)
                Text(scope).foregroundStyle(.secondary)
            }
            .padding([.horizontal, .top], 20)
            .padding(.bottom, 14)

            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(groups, id: \.self) { g in
                        SidebarRow(title: LocalizedStringKey(g.displayName), symbol: PresetSymbols.group(g),
                                   count: model.presets.presets(in: g).count, isSelected: g == shown) { group = g }
                    }
                    Spacer(minLength: 0)
                }
                .frame(width: 200)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if let shown {
                            ForEach(model.presets.presets(in: shown)) { preset in
                                row(preset, on: preset.id == q.globalPresetID)
                            }
                        }
                    }
                    .padding(6)
                }
                .background(Studio.well, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.cardStroke))
            }
            .frame(height: 330)
            .padding(.horizontal, 20)

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Text("Aim for").font(.headline)
                    SizeModeSwitch()
                    Spacer()
                }
                if case .target = q.sizeMode { TargetSizeChooser() } else { QualityChooser() }
            }
            .padding(20)

            Divider()
            HStack {
                Button("Manage Presets…") {
                    model.showFormatSheet = false
                    model.sidebarSelection = .presets
                }
                Spacer()
                Button("Done") { model.showFormatSheet = false }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
            .padding(16)
        }
        .frame(width: 820)
        .studioSurface()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("format-sheet")
    }

    private var scope: String {
        let n = model.queue.queueItems.count
        return n > 1
            ? String(localized: "Used for all \(n) files. To change one file only, select it and choose Edit in the side panel.")
            : String(localized: "Used for every file you add. To change one file only, select it and choose Edit in the side panel.")
    }

    private func row(_ preset: Preset, on: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        return Button {
            model.queue.globalPresetID = preset.id
            model.queue.refreshAllSummaries()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: PresetSymbols.preset(preset))
                    .font(.system(size: 16))
                    .foregroundStyle(on ? Studio.accent : .secondary)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(preset.name).font(.headline).lineLimit(1)
                    if !preset.summary.isEmpty {
                        Text(preset.summary)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(FormatChip.text(preset.settings))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Studio.button))
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Studio.accent)
                    .opacity(on ? 1 : 0)
                    .frame(width: 16)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(on ? Studio.selected : .clear, in: shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(preset.name). \(preset.summary)")
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Quality | Size limit.
struct SizeModeSwitch: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let isTarget: Bool = { if case .target = model.queue.sizeMode { true } else { false } }()
        CapsuleSwitch(left: ("Best Quality", "Quality"), right: ("Size Limit", "Size limit"), isRight: isTarget,
                      onLeft: {
                          model.queue.sizeMode = .quality
                          model.queue.refreshAllSummaries()
                      },
                      onRight: {
                          model.queue.sizeMode = .target(model.queue.customTargetMB)
                          model.queue.refreshAllSummaries()
                      })
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("size-mode")
    }
}

/// Auto, then smaller-file to best-quality levels.
struct QualityChooser: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Quality", selection: Binding(get: { model.settings.qualityTier }, set: {
                model.settings.qualityTier = $0
                model.queue.refreshAllSummaries()
            })) {
                ForEach(QualityTier.allCases) { tier in
                    Text(tier == .preset ? String(localized: "Auto") : tier.displayName).tag(tier)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text(model.settings.qualityTier.detail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("quality-level")
    }
}

/// Size buttons plus a typed size.
struct TargetSizeChooser: View {
    @Environment(AppModel.self) private var model
    @State private var typed = ""

    var body: some View {
        let current: Double = { if case .target(let mb) = model.queue.sizeMode { mb } else { model.queue.customTargetMB } }()
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Picker("Size limit", selection: Binding(get: { SizeMode.chips.contains(current) ? current : -1 }, set: { if $0 > 0 { set($0) } })) {
                    ForEach(SizeMode.chips, id: \.self) { chip in
                        Text("\(Int(chip)) MB").tag(chip)
                    }
                    if !SizeMode.chips.contains(current) {
                        Text(SizeText.limit(current).replacingOccurrences(of: String(localized: "Under "), with: "")).tag(-1.0)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                TextField("Other", text: $typed)
                    .onSubmit(commit)
                    .frame(width: 70)
                    .textFieldStyle(.roundedBorder)
                Text("MB").foregroundStyle(.secondary)
                Button("Set", action: commit)
                    .disabled(Double(typed.replacingOccurrences(of: ",", with: ".")) == nil)
            }
            Text("Transcode picks the resolution, frame rate and bitrate so each file lands just under this size.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("target-size")
    }

    private func commit() {
        guard let mb = Double(typed.replacingOccurrences(of: ",", with: ".")), mb > 0 else { return }
        set(max(0.5, min(20_000, mb)))
        typed = ""
    }

    private func set(_ mb: Double) {
        model.queue.customTargetMB = mb
        model.queue.sizeMode = .target(mb)
        model.queue.refreshAllSummaries()
    }
}

/// A standard pop-up of every preset, for Settings and onboarding.
struct PresetPicker: View {
    enum Target: Hashable { case toolbar, defaultPreset }

    @Environment(AppModel.self) private var model
    let target: Target
    var title: LocalizedStringKey = "Format"
    var compact = false

    var body: some View {
        let selection = Binding<String>(
            get: { target == .toolbar ? model.queue.globalPresetID : model.settings.defaultPresetID },
            set: { id in
                if target == .defaultPreset { model.settings.defaultPresetID = id }
                model.queue.globalPresetID = id
                model.queue.refreshAllSummaries()
            }
        )
        Picker(title, selection: selection) {
            ForEach(model.presets.groups, id: \.self) { group in
                Section(group.displayName) {
                    ForEach(model.presets.presets(in: group)) { preset in
                        Text(preset.name).tag(preset.id)
                    }
                }
            }
        }
        .accessibilityIdentifier("preset-picker")
    }
}
