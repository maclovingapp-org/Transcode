import SwiftUI

// MARK: - Buttons

/// Every button in the app. Set once at the root, so a plain `Button` is already a deck button.
struct DeckButtonStyle: ButtonStyle {
    enum Kind { case panel, primary, dark, ghost, link }
    var kind: Kind = .panel
    var height: CGFloat? = 34
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: kind == .link ? 0 : 8, style: .continuous)
        configuration.label
            .font(kind == .link ? .system(size: 13, design: .monospaced) : .system(size: 13, weight: .semibold, design: .monospaced))
            .lineLimit(1)
            .padding(.horizontal, kind == .link ? 0 : 14)
            .frame(minHeight: kind == .link ? nil : height)
            .foregroundStyle(foreground)
            .underline(kind == .link && isHovered)
            .background(background(pressed: configuration.isPressed), in: shape)
            .contentShape(shape)
            .opacity(isEnabled ? 1 : 0.45)
            .onHover { isHovered = $0 }
    }

    private var foreground: Color {
        switch kind {
        case .primary: Deck.onRed
        case .dark: Deck.onInverse
        case .panel, .ghost, .link: Deck.ink
        }
    }

    private func background(pressed: Bool) -> Color {
        let lift = pressed ? 0.82 : (isHovered && isEnabled ? 0.92 : 1)
        return switch kind {
        case .primary: Deck.red.opacity(lift)
        case .dark: Deck.inverse.opacity(lift)
        case .panel: pressed ? Deck.keyDown : Deck.panel
        case .ghost: pressed ? Deck.keyDown : (isHovered && isEnabled ? Deck.panel : .clear)
        case .link: .clear
        }
    }
}

extension ButtonStyle where Self == DeckButtonStyle {
    static var deck: DeckButtonStyle { DeckButtonStyle() }
    static var deckPrimary: DeckButtonStyle { DeckButtonStyle(kind: .primary) }
    static var deckDark: DeckButtonStyle { DeckButtonStyle(kind: .dark) }
    static var deckGhost: DeckButtonStyle { DeckButtonStyle(kind: .ghost) }
    static var deckLink: DeckButtonStyle { DeckButtonStyle(kind: .link) }
}

/// A key in a key row: a full-height cell that sinks when pressed or chosen.
struct DeckKeyStyle: ButtonStyle {
    var isOn = false
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        let down = configuration.isPressed || isOn
        configuration.label
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(isEnabled ? Deck.ink : Deck.inkTertiary)
            .background(down ? Deck.keyDown : (isHovered && isEnabled ? Deck.keyDown.opacity(0.45) : .clear))
            .overlay(alignment: .top) {
                if down { Rectangle().fill(Color.black.opacity(0.12)).frame(height: 3) }
            }
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
    }
}

/// A label for a key: a big pixel word or symbol over a small hint.
struct DeckKeyLabel<Symbol: View>: View {
    var hint: String
    @ViewBuilder var symbol: Symbol

    var body: some View {
        VStack(spacing: 4) {
            symbol.frame(height: 34)
            Text(hint)
                .font(.system(size: 10, design: .monospaced))
                .tracking(0.8)
                .foregroundStyle(Deck.inkSecondary)
        }
    }
}

extension DeckKeyLabel where Symbol == Text {
    init(_ word: String, hint: String, size: CGFloat = 34) {
        self.hint = hint
        symbol = Text(word).font(Deck.display(size))
    }
}

// MARK: - Toggle

/// The rocker: a slot with a block that slides to the right when on.
struct DeckToggleStyle: ToggleStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.labelsVisibility) private var labelsVisibility
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 12) {
                if labelsVisibility != .hidden {
                    configuration.label
                        .foregroundStyle(Deck.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                    Rectangle().fill(Deck.chip)
                    Rectangle()
                        .fill(configuration.isOn ? Deck.inverse : Deck.inkTertiary)
                        .frame(width: 20)
                        .padding(2)
                }
                .frame(width: 52, height: 22)
                .animation(reduceMotion ? nil : .snappy(duration: 0.15), value: configuration.isOn)
            }
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : 0.45)
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
        }
    }
}

// MARK: - Pickers

/// How a `DeckPicker` draws its choices.
enum DeckPickerStyle { case menu, segmented, inline }

extension EnvironmentValues {
    @Entry var deckPickerStyle: DeckPickerStyle = .menu
}

extension View {
    func deckPickerStyle(_ style: DeckPickerStyle) -> some View { environment(\.deckPickerStyle, style) }
}

/// A drop-in replacement for `Picker`: same content (views with `.tag`), drawn as a deck dropdown,
/// segmented switch or inline list. Reads each option's tag from its container values.
struct DeckPicker<Label: View, SelectionValue: Hashable, Content: View>: View {
    @Binding var selection: SelectionValue
    let label: Label
    let content: Content
    @Environment(\.deckPickerStyle) private var style
    @Environment(\.labelsVisibility) private var labelsVisibility
    @Environment(\.isEnabled) private var isEnabled
    @State private var open = false

    init(selection: Binding<SelectionValue>, @ViewBuilder content: () -> Content, @ViewBuilder label: () -> Label) {
        _selection = selection
        self.content = content()
        self.label = label()
    }

    var body: some View {
        HStack(spacing: 12) {
            if labelsVisibility != .hidden {
                label.foregroundStyle(Deck.ink).frame(maxWidth: .infinity, alignment: .leading)
            }
            switch style {
            case .menu: menuControl
            case .segmented: segmented
            case .inline: inline
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var menuControl: some View {
        Button { open.toggle() } label: {
            HStack(spacing: 10) {
                Group(subviews: content) { subviews in
                    if let current = subviews.first(where: { $0.containerValues.tag(for: SelectionValue.self) == selection }) {
                        current
                    } else {
                        Text("—")
                    }
                }
                .lineLimit(1)
                Text("▾").font(.system(size: 10, design: .monospaced)).foregroundStyle(Deck.inkSecondary)
            }
            .font(.system(size: 13, weight: .medium, design: .monospaced))
            .padding(.horizontal, 10)
            .frame(minHeight: 28)
            .background(Deck.field, in: RoundedRectangle(cornerRadius: Deck.Size.smallRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Deck.Size.smallRadius, style: .continuous).strokeBorder(Deck.line))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Deck.ink)
        .fixedSize()
        .opacity(isEnabled ? 1 : 0.45)
        .deckPopover(isPresented: $open) {
            DeckChoiceList(selection: $selection, content: content)
        }
    }

    private var segmented: some View {
        HStack(spacing: 0) {
            ForEach(subviews: content) { subview in
                let tag = subview.containerValues.tag(for: SelectionValue.self)
                let on = tag == selection
                Button { if let tag { selection = tag } } label: {
                    subview
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .lineLimit(1)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 28)
                        .foregroundStyle(on ? Deck.onInverse : Deck.ink)
                        .background(on ? Deck.inverse : Deck.chip)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .fixedSize()
        .opacity(isEnabled ? 1 : 0.45)
    }

    private var inline: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(subviews: content) { subview in
                let tag = subview.containerValues.tag(for: SelectionValue.self)
                Button { if let tag { selection = tag } } label: {
                    HStack(spacing: 8) {
                        Rectangle()
                            .fill(tag == selection ? Deck.inverse : .clear)
                            .frame(width: 8, height: 8)
                            .padding(3)
                            .overlay(Rectangle().strokeBorder(Deck.inkSecondary, lineWidth: 1.2))
                        subview
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(tag == selection ? .isSelected : [])
            }
        }
    }
}

extension DeckPicker where Label == Text {
    init(_ titleKey: LocalizedStringKey, selection: Binding<SelectionValue>, @ViewBuilder content: () -> Content) {
        self.init(selection: selection, content: content) { Text(titleKey) }
    }

    @_disfavoredOverload
    init<S: StringProtocol>(_ title: S, selection: Binding<SelectionValue>, @ViewBuilder content: () -> Content) {
        self.init(selection: selection, content: content) { Text(title) }
    }
}

/// The dropdown list a `DeckPicker` opens: sections, a check on the chosen row.
private struct DeckChoiceList<SelectionValue: Hashable, Content: View>: View {
    @Binding var selection: SelectionValue
    let content: Content
    @Environment(\.dismissDeckPanel) private var dismiss

    var body: some View {
        DeckFloatChrome(width: nil) {
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(sections: content) { section in
                        if !section.header.isEmpty {
                            section.header
                                .deckCaption()
                                .padding(.horizontal, 10)
                                .padding(.top, 8)
                                .padding(.bottom, 2)
                        }
                        ForEach(section.content) { subview in
                            let tag = subview.containerValues.tag(for: SelectionValue.self)
                            Button {
                                if let tag { selection = tag }
                                dismiss()
                            } label: {
                                HStack(spacing: 8) {
                                    Text(tag == selection ? "✓" : "").frame(width: 12)
                                    subview
                                    Spacer(minLength: 16)
                                }
                            }
                            .buttonStyle(DeckRowStyle(isOn: tag == selection))
                            .disabled(tag == nil)
                        }
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(minWidth: 200, maxHeight: 420)
        }
    }
}

/// A row in a deck menu or list: inverts on hover.
struct DeckRowStyle: ButtonStyle {
    var isOn = false
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        let hot = isHovered || configuration.isPressed
        configuration.label
            .font(.system(size: 13, design: .monospaced))
            .padding(.horizontal, 10)
            .frame(minHeight: 28)
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(hot ? Deck.onInverse : Deck.ink)
            .background(hot ? Deck.inverse : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
    }
}

// MARK: - Menu

/// A deck dropdown menu (replaces `Menu`). Its content is ordinary Buttons, Dividers and Sections.
struct DeckMenu<Label: View, Content: View>: View {
    let content: Content
    let label: Label
    @State private var open = false

    init(@ViewBuilder content: () -> Content, @ViewBuilder label: () -> Label) {
        self.content = content()
        self.label = label()
    }

    var body: some View {
        Button { open.toggle() } label: { label }
            .deckPopover(isPresented: $open) {
                DeckFloatChrome(width: nil) {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(sections: content) { section in
                            if !section.header.isEmpty {
                                section.header.deckCaption().padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 2)
                            }
                            ForEach(section.content) { item in item }
                        }
                    }
                    .buttonStyle(DeckMenuItemStyle())
                    .frame(minWidth: 200)
                    .fixedSize()
                }
            }
    }
}

extension DeckMenu where Label == Text {
    init(_ titleKey: LocalizedStringKey, @ViewBuilder content: () -> Content) {
        self.init(content: content) { Text(titleKey) }
    }
}

/// Runs the item's action, then closes the menu.
private struct DeckMenuItemStyle: PrimitiveButtonStyle {
    @Environment(\.dismissDeckPanel) private var dismiss

    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.trigger()
            dismiss()
        } label: {
            configuration.label.labelStyle(.titleOnly)
        }
        .buttonStyle(DeckRowStyle())
    }
}

// MARK: - Fader

/// The slider: a tick track with a sliding cap. Arrow keys step it; VoiceOver adjusts it.
struct DeckFader<V: BinaryFloatingPoint>: View where V.Stride: BinaryFloatingPoint {
    @Binding var value: V
    let range: ClosedRange<V>
    var step: V.Stride?
    var onEditingChanged: (Bool) -> Void = { _ in }
    @State private var dragging = false
    @FocusState private var focused: Bool

    init(value: Binding<V>, in range: ClosedRange<V>, step: V.Stride? = nil, onEditingChanged: @escaping (Bool) -> Void = { _ in }) {
        _value = value
        self.range = range
        self.step = step
        self.onEditingChanged = onEditingChanged
    }

    private var fraction: Double {
        let span = Double(range.upperBound - range.lowerBound)
        return span > 0 ? (Double(value - range.lowerBound) / span) : 0
    }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .leading) {
                ticks(color: Deck.inkTertiary)
                ticks(color: Deck.ink).frame(width: w * fraction).clipped()
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(Deck.float)
                    .overlay(RoundedRectangle(cornerRadius: 3, style: .continuous).strokeBorder(focused ? Deck.red : Deck.inkTertiary))
                    .frame(width: 12, height: 30)
                    .offset(x: max(0, min(w - 12, w * fraction - 6)))
            }
            .frame(height: 30)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                if !dragging { dragging = true; onEditingChanged(true) }
                set(fraction: Double(g.location.x / max(1, w)))
            }.onEnded { _ in
                dragging = false
                onEditingChanged(false)
            })
        }
        .frame(height: 30)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) { nudge(-1); return .handled }
        .onKeyPress(.rightArrow) { nudge(1); return .handled }
        .accessibilityElement()
        .accessibilityValue(Text(Double(value), format: .number.precision(.fractionLength(0...2))))
        .accessibilityAdjustableAction { dir in nudge(dir == .increment ? 1 : -1) }
    }

    private func ticks(color: Color) -> some View {
        Canvas { ctx, size in
            var x: CGFloat = 0
            while x < size.width {
                ctx.fill(Path(CGRect(x: x, y: 6, width: 2, height: size.height - 12)), with: .color(color))
                x += 8
            }
        }
    }

    private func set(fraction f: Double) {
        let clamped = max(0, min(1, f))
        var v = range.lowerBound + V(clamped) * (range.upperBound - range.lowerBound)
        if let step, step > 0 {
            let steps = ((v - range.lowerBound) / V(step)).rounded()
            v = range.lowerBound + steps * V(step)
        }
        value = min(range.upperBound, max(range.lowerBound, v))
    }

    private func nudge(_ dir: Double) {
        let s = Double(step ?? V.Stride(Double(range.upperBound - range.lowerBound) / 20))
        let v = Double(value) + dir * s
        value = min(range.upperBound, max(range.lowerBound, V(v)))
        onEditingChanged(false)
    }
}

// MARK: - Fields, steppers, progress

/// Text fields: an inset readout well.
struct DeckFieldStyle: TextFieldStyle {
    // swiftlint:disable:next identifier_name
    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration
            .textFieldStyle(.plain)
            .font(.system(size: 13, design: .monospaced))
            .foregroundStyle(Deck.ink)
            .padding(.horizontal, 8)
            .frame(minHeight: 28)
            .background(Deck.field, in: RoundedRectangle(cornerRadius: Deck.Size.smallRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Deck.Size.smallRadius, style: .continuous).strokeBorder(Deck.line))
    }
}

/// − and + keys around a value (replaces `Stepper`).
struct DeckStepper<V: Strideable & Comparable>: View {
    @Binding var value: V
    let range: ClosedRange<V>
    let step: V.Stride
    var label: String = ""

    var body: some View {
        HStack(spacing: 4) {
            key("−", enabled: value > range.lowerBound) { value = max(range.lowerBound, value.advanced(by: -step)) }
            key("+", enabled: value < range.upperBound) { value = min(range.upperBound, value.advanced(by: step)) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityAdjustableAction { dir in
            value = dir == .increment ? min(range.upperBound, value.advanced(by: step)) : max(range.lowerBound, value.advanced(by: -step))
        }
    }

    private func key(_ symbol: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(symbol).font(.system(size: 15, weight: .medium, design: .monospaced)).frame(width: 28, height: 28)
        }
        .buttonStyle(DeckButtonStyle(kind: .panel, height: 28))
        .disabled(!enabled)
    }
}

/// `ProgressView` everywhere: the dotted meter (or a blinking cursor while indeterminate).
struct DeckProgressStyle: ProgressViewStyle {
    func makeBody(configuration: Configuration) -> some View {
        if let f = configuration.fractionCompleted {
            DeckMeter(value: f)
        } else {
            DeckBusy()
        }
    }
}

/// The indeterminate state: three pixel blocks lighting in turn.
struct DeckBusy: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { context in
            let phase = Int(context.date.timeIntervalSinceReferenceDate * 4) % 3
            HStack(spacing: 3) {
                ForEach(0..<3, id: \.self) { i in
                    Rectangle()
                        .fill(i == phase || reduceMotion ? Deck.ink : Deck.inkTertiary.opacity(0.5))
                        .frame(width: 5, height: 5)
                }
            }
        }
        .accessibilityLabel("Working")
    }
}

// MARK: - Root styling

extension View {
    /// Applies the deck look to every control below: buttons, toggles, fields and progress.
    func deckControls() -> some View {
        buttonStyle(DeckButtonStyle())
            .toggleStyle(DeckToggleStyle())
            .textFieldStyle(DeckFieldStyle())
            .progressViewStyle(DeckProgressStyle())
            .formStyle(DeckFormStyle())
            .labeledContentStyle(DeckLabeledContentStyle())
            .disclosureGroupStyle(DeckDisclosureStyle())
            .tint(Deck.red)
            .foregroundStyle(Deck.ink)
            // Text without its own font is SF Mono. (Not `.fontDesign`: it would also replace Handjet.)
            .font(.system(size: 13, design: .monospaced))
    }
}

// MARK: - Forms

/// Forms become a scrolling column of deck panels, one per section.
struct DeckFormStyle: FormStyle {
    func makeBody(configuration: Configuration) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(sections: configuration.content) { section in
                    VStack(alignment: .leading, spacing: 10) {
                        if !section.header.isEmpty {
                            section.header.deckCaption()
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            section.content
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .deckPanel()
                        if !section.footer.isEmpty {
                            section.footer
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Deck.inkSecondary)
                        }
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .scrollBounceBehavior(.basedOnSize)
        .font(.system(size: 13, design: .monospaced))
    }
}

/// Label on the left, value on the right.
struct DeckLabeledContentStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            configuration.label
                .foregroundStyle(Deck.ink)
                .frame(minWidth: 110, alignment: .leading)
            Spacer(minLength: 0)
            configuration.content
                .foregroundStyle(Deck.ink)
        }
    }
}

/// A section that folds: a caps header with a ▸/▾ key.
struct DeckDisclosureStyle: DisclosureGroupStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { configuration.isExpanded.toggle() }
            } label: {
                HStack {
                    configuration.label
                    Spacer()
                    Text(configuration.isExpanded ? "▾" : "▸").font(.system(size: 11, design: .monospaced)).foregroundStyle(Deck.inkSecondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(configuration.isExpanded ? "Expanded" : "Collapsed")
            if configuration.isExpanded {
                configuration.content
            }
        }
    }
}

/// A grid of colour swatches (replaces `ColorPicker`).
struct DeckSwatches: View {
    @Binding var selection: Color
    var colors: [Color] = [.white, .black, Color(white: 0.6), .yellow, Deck.amber, Deck.red, .green, .cyan]
    var label: String = ""

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Array(colors.enumerated()), id: \.offset) { _, color in
                let on = NSColor(color).usingColorSpace(.sRGB) == NSColor(selection).usingColorSpace(.sRGB)
                Button { selection = color } label: {
                    Rectangle()
                        .fill(color)
                        .frame(width: 20, height: 20)
                        .overlay(Rectangle().strokeBorder(on ? Deck.ink : Deck.line, lineWidth: on ? 2 : 1))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(color.description)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}
