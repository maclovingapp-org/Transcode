import SwiftUI

/// The sections, on the window's left pane. Always visible.
struct SidebarView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                SidebarHeading("Convert")
                row(.queue, "Queue", "tray.full", count: model.queue.queueItems.count)
                row(.completed, "Finished", "checkmark.circle", count: model.queue.finishedItems.count)
                SidebarHeading("Library").padding(.top, 14)
                row(.presets, "Presets", "slider.horizontal.3", count: model.presets.user.count)
            }
            .padding(.horizontal, 12)
            .padding(.top, Metrics.trafficLightsInset)
            .padding(.bottom, 12)
        }
        .scrollIndicators(.never)
        .safeAreaInset(edge: .bottom, spacing: 0) { SidebarFooter() }
    }

    private func row(_ item: AppModel.SidebarItem, _ title: LocalizedStringKey, _ symbol: String, count: Int) -> some View {
        SidebarRow(title: title, symbol: symbol, count: count, isSelected: model.sidebarSelection == item) {
            model.sidebarSelection = item
        }
        .accessibilityIdentifier("sidebar-\(item.rawValue)")
    }
}

/// Pinned under the sections: Add Files, and overall progress while a screen other than the Queue is open.
struct SidebarFooter: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let q = model.queue
        VStack(alignment: .leading, spacing: 10) {
            // The Queue shows its own progress, so this only appears while another screen is open.
            if model.sidebarSelection != .queue {
                if q.hasWork {
                    Button { model.sidebarSelection = .queue } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(q.workSummary)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(2)
                            ProgressLine(value: q.overallProgress, tint: q.isPaused ? Studio.goldText : Studio.greenText)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Tokens.Spacing.m)
                        .background(Studio.lcd, in: .rect(cornerRadius: 7))
                        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Studio.hairline))
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help("Show the queue")
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isButton)
                } else if let s = q.lastBatchSummary {
                    Label(s, systemImage: "checkmark.circle.fill")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                }
            }
            Button { model.openPanel() } label: {
                Label("Add Files…", systemImage: "plus")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(MainActionStyle(fill: Studio.capsule, fills: true))
            .help("Add videos, audio or images (⌘O). You can also drop them anywhere on the window.")
            .accessibilityIdentifier("sidebar-add-files")
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 14)
        .animation(.smooth(duration: 0.25), value: q.hasWork && model.sidebarSelection != .queue)
    }
}
