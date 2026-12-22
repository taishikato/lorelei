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

    private var front: (window: AXUIElement, id: Int)?

    func read() -> FinderWindowState? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier == "com.apple.finder" else { return nil }
        return try? readWindow(of: AXUIElementCreateApplication(app.processIdentifier), app.processIdentifier)
    }

    /// Asks Finder itself whether it is in front: `NSWorkspace` only learns of
    /// a switch when the main run loop turns, which is after the press.
    func placeNow() -> FinderWindowState.Place? {
        guard let processID = items?.processID else { return nil }
        let finder = AXUIElementCreateApplication(processID)
        guard (try? finder.value(kAXFrontmostAttribute)) == true else { return nil }
        return try? place(in: finder)
    }

    func press(_ step: FinderStep) -> Bool {
        guard let item = items?.elements[step] else { return false }
        let result = AXUIElementPerformAction(item, kAXPressAction as CFString)
        // No reply in time does not mean it failed; the window tells.
        return result == .success || result == .cannotComplete
    }

    private func readWindow(of finder: AXUIElement, _ processID: pid_t) throws -> FinderWindowState? {
        guard let place = try place(in: finder) else { return nil }
        if let state = try state(of: finder, processID, place: place) { return state }
        // Finder may have rebuilt its menus since they were last walked.
        items = nil
        return try state(of: finder, processID, place: place)
    }

    private func place(in finder: AXUIElement) throws -> FinderWindowState.Place? {
        guard let window: AXUIElement = try finder.value(kAXFocusedWindowAttribute),
              let title: String = try window.value(kAXTitleAttribute) else { return nil }
        return FinderWindowState.Place(
            windowID: id(of: window),
            folder: try window.value(kAXDocumentAttribute) ?? title
        )
    }

    private func id(of window: AXUIElement) -> Int {
        if let front, CFEqual(front.window, window) { return front.id }
        let id = (front?.id ?? 0) + 1
        front = (window, id)
        return id
    }

    private func state(
        of finder: AXUIElement, _ processID: pid_t, place: FinderWindowState.Place
    ) throws -> FinderWindowState? {
        guard let items = try menuItems(of: finder, processID) else { return nil }
        var state = FinderWindowState(place: place, available: [])
        for (step, item) in items {
            if try item.value(kAXEnabledAttribute) == true { state.available.insert(step) }
            guard let mark: String = try item.value(kAXMenuItemMarkCharAttribute), !mark.isEmpty else { continue }
            switch step {
            case .view(let view): state.view = view
            case .sort(let sort): state.sort = sort
            }
        }
        // Without any view command enabled this is the desktop, a sheet or
        // another window that is not a folder.
        return state.available.contains(where: \.isView) ? state : nil
    }

    private func menuItems(of finder: AXUIElement, _ processID: pid_t) throws -> [FinderStep: AXUIElement]? {
        if let items, items.processID == processID { return items.elements }
        guard let menuBar: AXUIElement = try finder.value(kAXMenuBarAttribute) else { return nil }
        var found: [FinderStep: AXUIElement] = [:]
        func collect(_ element: AXUIElement, depth: Int) throws {
            guard depth < 6 else { return }
            for child: AXUIElement in try element.value(kAXChildrenAttribute) ?? [] {
                if let command: String = try child.value(kAXIdentifierAttribute), let step = Self.commands[command] {
                    found[step] = child
                }
                try collect(child, depth: depth + 1)
            }
        }
        for menu: AXUIElement in try menuBar.value(kAXChildrenAttribute) ?? [] {
            try collect(menu, depth: 0)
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
                    + "folder \(state?.place.folder.hashValue ?? 0), "
                    // finder-check only works in a window that tells its URL.
                    + "folder URL \(state?.place.folder.hasPrefix("file://") == true ? "yes" : "no")"
            )
            let checkStart = ContinuousClock.now
            let place = window.placeNow()
            let checkTook = checkStart.duration(to: .now)
            LoreleiDiagLog.log(
                "finder-probe: \(pass) check before a press \(checkTook), "
                    + "same place \(place != nil && place == state?.place ? "yes" : "no")"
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

private struct FinderNotResponding: Error {}

private extension AXUIElement {
    /// Finder can hang on a slow volume. The timeout holds for one element
    /// only, and the first one missed ends the whole read.
    func value<T>(_ attribute: String) throws -> T? {
        AXUIElementSetMessagingTimeout(self, 0.5)
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(self, attribute as CFString, &value)
        if result == .cannotComplete { throw FinderNotResponding() }
        return result == .success ? value as? T : nil
    }
}
