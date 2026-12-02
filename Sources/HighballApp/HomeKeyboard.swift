import AppKit
import SwiftUI

/// Arrow, Return, Space and Escape for the Home launcher. macOS only keeps custom SwiftUI views
/// keyboard-focused while keyboard navigation is enabled system-wide, so Home listens to its own
/// window's key events instead. Text fields and the sidebar keep their own keys.
struct HomeKeyboard: NSViewRepresentable {
    let isEnabled: Bool
    let move: (MoveCommandDirection) -> Void
    let activate: () -> Void
    let cancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.host = view
        context.coordinator.update(isEnabled: isEnabled, move: move, activate: activate, cancel: cancel)
        context.coordinator.install()
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.host = nsView
        context.coordinator.update(isEnabled: isEnabled, move: move, activate: activate, cancel: cancel)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stop()
    }

    final class Coordinator {
        weak var host: NSView?
        private var isEnabled = false
        private var move: (MoveCommandDirection) -> Void = { _ in }
        private var activate: () -> Void = {}
        private var cancel: () -> Void = {}
        private var monitor: Any?

        func update(isEnabled: Bool, move: @escaping (MoveCommandDirection) -> Void,
                    activate: @escaping () -> Void, cancel: @escaping () -> Void) {
            self.isEnabled = isEnabled
            self.move = move
            self.activate = activate
            self.cancel = cancel
        }

        func install() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [weak self] event in
                guard let self else { return event }
                return self.handle(event)
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            guard let host, let window = host.window, !host.isHiddenOrHasHiddenAncestor,
                  event.window == nil || event.window === window else { return event }
            // A click anywhere starts a fresh selection: a tile selects itself on mouse-up, while
            // empty space, the toolbar and the sidebar leave nothing selected.
            if event.type == .leftMouseDown {
                cancel()
                return event
            }
            guard isEnabled else { return event }
            let flags = event.modifierFlags
            guard !flags.contains(.command), !flags.contains(.option), !flags.contains(.control) else { return event }
            // The sidebar and the search field's editor keep their own arrow and Return keys.
            if let responder = window.firstResponder,
               responder is NSText || responder is NSTableView
                || responder is NSOutlineView || responder is NSCollectionView {
                return event
            }
            switch event.keyCode {
            case 123: move(.left)
            case 124: move(.right)
            case 125: move(.down)
            case 126: move(.up)
            case 36, 76, 49: activate()
            case 53: cancel()
            default: return event
            }
            return nil
        }
    }
}
