import AppKit
import SwiftUI
import TranscodeCore
import UniformTypeIdentifiers

/// The main window: the sidebar and the chosen screen as flush charcoal panes with near-black lines between them.
struct MainWindow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        // Drawn directly (no split view or system toolbar): both would pin the bar to the window's
        // edge and give the sidebar its own surface and divider.
        HStack(spacing: Metrics.paneGap) {
            SidebarView()
                .frame(width: Metrics.sidebarWidth)
                .frame(maxHeight: .infinity)
                .background(Studio.pane)
            ScreenRoot()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Studio.canvas)
                .clipped()
        }
        .ignoresSafeArea()
        .containerBackground(Studio.gap, for: .window)
        .studioSurface(Studio.gap)
        .frame(minWidth: 1040, minHeight: 600)
        .onDrop(of: [.fileURL], isTargeted: $model.isDropTargeted) { providers in
            loadURLs(providers) { model.open($0) }
            return true
        }
        .sheet(isPresented: $model.showFormatSheet) { FormatSheet() }
        .sheet(item: $model.unsupportedItem) { UnsupportedSheet(item: $0) }
        .sheet(item: $model.compareItem) { CompareView(item: $0) }
        .sheet(isPresented: $model.showPreview) {
            if let item = model.focusedItem {
                PreviewSheet(item: item)
            }
        }
        .sheet(isPresented: $model.showCapabilities) { CapabilitiesView(inSheet: true) }
        .appAlert($model.alert)
        .alert(model.queue.errorAlert ?? "", isPresented: Binding(
            get: { model.queue.errorAlert != nil && model.alert == nil },
            set: { if !$0 { model.queue.errorAlert = nil } }
        )) {
            Button("OK", role: .cancel) {}
        }
        .onAppear {
            let args = ProcessInfo.processInfo.arguments
            #if DEBUG
            if SnapshotTour.isEnabled || DesignRender.isEnabled { return }
            #endif
            if !args.contains("-skipOnboarding") { TranscodeOnboarding.showIfNeeded(model) }
        }
    }
}

/// Collects file URLs from drop providers on the main actor.
func loadURLs(_ providers: [NSItemProvider], completion: @escaping @MainActor ([URL]) -> Void) {
    Task { @MainActor in
        var urls: [URL] = []
        for p in providers where p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            if let item = try? await p.loadItem(forTypeIdentifier: UTType.fileURL.identifier),
               let url = (item as? URL) ?? (item as? Data).flatMap({ URL(dataRepresentation: $0, relativeTo: nil) }) {
                urls.append(url)
            }
        }
        if !urls.isEmpty { completion(urls) }
    }
}

/// The screen chosen in the sidebar.
struct ScreenRoot: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ZStack {
            switch model.sidebarSelection {
            case .queue: QueueScreen()
            case .completed: FinishedScreen()
            case .presets: PresetsScreen()
            }
            if model.isDropTargeted {
                DropHighlight()
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: model.isDropTargeted)
    }
}

/// Shown over the screen while files are dragged over the window.
private struct DropHighlight: View {
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        ZStack {
            shape.fill(Studio.canvas.opacity(0.86))
            shape.strokeBorder(Studio.accent, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
            VStack(spacing: 8) {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(Studio.accent)
                Text("Drop to add to the queue")
                    .font(.title3.weight(.semibold))
            }
        }
        .padding(12)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The preview of one file, as a sheet with a Done button.
private struct PreviewSheet: View {
    @Environment(AppModel.self) private var model
    let item: JobItem

    var body: some View {
        VStack(spacing: 0) {
            PreviewPanel(item: item, large: true)
                .frame(minWidth: 760, minHeight: 480)
                .padding(16)
            Divider()
            HStack {
                Text(item.displayName).font(.body).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Done") { model.showPreview = false }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .studioSurface()
    }
}
