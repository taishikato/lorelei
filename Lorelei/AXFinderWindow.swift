//
//  AXFinderWindow.swift
//  Lorelei
//
//  Reads and changes the front Finder window through its View menu.
//

import AppKit
import ApplicationServices

/// Finder's View menu items are found by command name, which AppKit exposes
/// as the accessibility identifier, so this works in any system language.
/// The checkmarks tell the current view and sort order.
@MainActor
final class AXFinderWindow: FinderWindowControlling {
    static let commands: [String: FinderStep] = [
        "cmdViewAsIcons:": .view(.icons),
        "cmdViewAsList:": .view(.list),
        "cmdViewAsColumns:": .view(.columns),
        "cmdViewAsGallery:": .view(.gallery),
        "cmdSortByName:": .sort(.name),
        "cmdSortByKind:": .sort(.kind),
        "cmdSortBySize:": .sort(.size),
        "cmdSortByDateModified:": .sort(.dateModified),
        "cmdSortByDateCreated:": .sort(.dateCreated),
        "cmdSortByDateAdded:": .sort(.dateAdded),
        "cmdSortByDateLastOpened:": .sort(.dateLastOpened),
        "cmdSortByLabel:": .sort(.tags)
    ]

    /// Kept between reads: walking the menu bar is the slow part.
    private var items: (processID: pid_t, elements: [FinderStep: AXUIElement])?

    var isFinderInFront: Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder"
    }

    func read() -> FinderWindowState? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier == "com.apple.finder" else { return nil }
        let finder = AXUIElementCreateApplication(app.processIdentifier)
        // Finder can hang on a slow volume; never hang with it.
        AXUIElementSetMessagingTimeout(finder, 0.5)
        guard let window: AXUIElement = finder.value(kAXFocusedWindowAttribute),
              let folder: String = window.value(kAXTitleAttribute) else { return nil }
        let place = FinderWindowState.Place(
            windowID: Int(bitPattern: CFHash(window)),
            folder: window.value(kAXDocumentAttribute) ?? folder
        )
        if let state = state(of: finder, processID: app.processIdentifier, place: place) { return state }
        // Finder may have rebuilt its menus since they were last walked.
        items = nil
        return state(of: finder, processID: app.processIdentifier, place: place)
    }

    private func state(
        of finder: AXUIElement, processID: pid_t, place: FinderWindowState.Place
    ) -> FinderWindowState? {
        guard let items = menuItems(of: finder, processID: processID) else { return nil }
        var state = FinderWindowState(place: place, available: [])
        for (step, item) in items {
            if item.value(kAXEnabledAttribute) == true { state.available.insert(step) }
            guard let mark: String = item.value(kAXMenuItemMarkCharAttribute), !mark.isEmpty else { continue }
            switch step {
            case .view(let view): state.view = view
            case .sort(let sort): state.sort = sort
            }
        }
        // Without any view command enabled this is the desktop, a sheet or
        // another window that is not a folder.
        return state.available.contains(where: \.isView) ? state : nil
    }

    func press(_ step: FinderStep) -> Bool {
        guard let item = items?.elements[step] else { return false }
        return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
    }

    private func menuItems(of finder: AXUIElement, processID: pid_t) -> [FinderStep: AXUIElement]? {
        if let items, items.processID == processID { return items.elements }
        guard let menuBar: AXUIElement = finder.value(kAXMenuBarAttribute) else { return nil }
        var found: [FinderStep: AXUIElement] = [:]
        func collect(_ element: AXUIElement, depth: Int) {
            guard depth < 6 else { return }
            for child: AXUIElement in element.value(kAXChildrenAttribute) ?? [] {
                if let command: String = child.value(kAXIdentifierAttribute), let step = Self.commands[command] {
                    found[step] = child
                }
                collect(child, depth: depth + 1)
            }
        }
        for menu: AXUIElement in menuBar.value(kAXChildrenAttribute) ?? [] {
            collect(menu, depth: 0)
            // The View menu holds every command, so stop there.
            if !found.isEmpty { break }
        }
        guard !found.isEmpty else { return nil }
        items = (processID, found)
        return found
    }
}

#if DEBUG
extension AXFinderWindow {
    /// Reads the front Finder window twice, presses nothing, and logs what
    /// was found without the folder's name.
    static func probeAndLog() {
        let window = AXFinderWindow()
        guard window.isFinderInFront else {
            LoreleiDiagLog.log("finder-probe: Finder is not in front")
            return
        }
        for pass in ["first", "cached"] {
            let start = ContinuousClock.now
            let state = window.read()
            let took = start.duration(to: .now)
            let found = window.items?.elements.count ?? 0
            LoreleiDiagLog.log(
                "finder-probe: \(pass) read \(took), commands \(found)/\(commands.count), "
                    + "enabled \(state?.available.count ?? 0), view \(state?.view?.rawValue ?? "unknown"), "
                    + "sort \(state?.sort?.rawValue ?? "unknown"), window \(state?.place.windowID ?? 0), "
                    + "folder \(state?.place.folder.hashValue ?? 0)"
            )
        }
    }
}
#endif

private extension FinderStep {
    var isView: Bool {
        if case .view = self { return true }
        return false
    }
}

private extension AXUIElement {
    func value<T>(_ attribute: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, attribute as CFString, &value) == .success else { return nil }
        return value as? T
    }
}
