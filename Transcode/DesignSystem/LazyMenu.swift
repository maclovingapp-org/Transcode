import AppKit
import SwiftUI

/// A menu built only when it's opened. Used for controls repeated on every card, so the grid doesn't
/// carry dozens of live, fully populated menus that SwiftUI keeps rebuilding.
@MainActor
enum LazyMenu {
    enum Entry {
        case item(title: String, symbol: String?, checked: Bool = false, action: () -> Void)
        case header(String)
        case separator
    }

    /// Pops the menu up under `anchor` (or at the pointer) and runs the chosen entry's action.
    static func show(_ entries: [Entry], below anchor: NSView? = nil) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let target = Target()
        for entry in entries {
            switch entry {
            case .separator:
                menu.addItem(.separator())
            case .header(let title):
                menu.addItem(.sectionHeader(title: title))
            case .item(let title, let symbol, let checked, let action):
                let item = NSMenuItem(title: title, action: #selector(Target.fire(_:)), keyEquivalent: "")
                item.target = target
                item.tag = target.actions.count
                item.state = checked ? .on : .off
                if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
                target.actions.append(action)
                menu.addItem(item)
            }
        }
        // popUp tracks modally, so `target` stays alive until a choice is made.
        if let anchor, anchor.window != nil {
            let y = anchor.isFlipped ? anchor.bounds.maxY + 4 : anchor.bounds.minY - 4
            menu.popUp(positioning: nil, at: NSPoint(x: anchor.bounds.minX, y: y), in: anchor)
        } else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
        _ = target
    }

    private final class Target: NSObject {
        var actions: [() -> Void] = []
        @objc func fire(_ sender: NSMenuItem) {
            guard actions.indices.contains(sender.tag) else { return }
            actions[sender.tag]()
        }
    }
}

/// Gives SwiftUI controls an NSView to anchor an AppKit menu to.
final class MenuAnchor {
    weak var view: NSView?
}

struct MenuAnchorView: NSViewRepresentable {
    let anchor: MenuAnchor

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        anchor.view = v
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        anchor.view = nsView
    }
}
