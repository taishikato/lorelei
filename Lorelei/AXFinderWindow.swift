//
//  AXFinderWindow.swift
//  Lorelei
//
//  Reads and changes the front Finder window through its View menu.
//

import AppKit
import ApplicationServices

/// Finder gives its menu items no stable name for accessibility, only their
/// titles, so this needs Finder in English. In another language nothing is
/// found and nothing is pressed.
/// The checkmarks tell the current view and sort order.
@MainActor
final class AXFinderWindow: FinderWindowControlling {
    private static let views: [String: FinderView] = [
        "as Icons": .icons,
        "as List": .list,
        "as Columns": .columns,
        "as Gallery": .gallery
    ]
    private static let sorts: [String: FinderSort] = [
        "Name": .name,
        "Kind": .kind,
        "Size": .size,
        "Date Modified": .dateModified,
        "Date Created": .dateCreated,
        "Date Added": .dateAdded,
        "Date Last Opened": .dateLastOpened,
        "Tags": .tags
    ]
    private static let sortMenuTitle = "Sort By"

    private struct Menu {
        let processID: pid_t
        /// The submenu's own item. Clean Up By holds items of the same
        /// names, and with groups on this one may turn into another command.
        var sortMenu: AXUIElement?
        var elements: [FinderStep: AXUIElement] = [:]
    }

    /// Kept between reads: walking the menu is the slow part.
    private var menu: Menu?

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
        guard let processID = menu?.processID else { return nil }
        let finder = AXUIElementCreateApplication(processID)
        guard (try? finder.value(kAXFrontmostAttribute)) == true else { return nil }
        return try? place(in: finder)
    }

    func press(_ step: FinderStep) -> Bool {
        guard let item = menu?.elements[step] else { return false }
        let result = AXUIElementPerformAction(item, kAXPressAction as CFString)
        // No reply in time does not mean it failed; the window tells.
        return result == .success || result == .cannotComplete
    }

    private func readWindow(of finder: AXUIElement, _ processID: pid_t) throws -> FinderWindowState? {
        guard let place = try place(in: finder) else { return nil }
        if let state = try state(of: finder, processID, place: place) { return state }
        // Finder may have rebuilt its menus since they were last walked.
        menu = nil
        return try state(of: finder, processID, place: place)
    }

    private func place(in finder: AXUIElement) throws -> FinderWindowState.Place? {
        guard let window: AXUIElement = try finder.value(kAXFocusedWindowAttribute),
              let title: String = try window.value(kAXTitleAttribute) else { return nil }
        return FinderWindowState.Place(
            windowID: id(of: window),
            folder: try folderURL(in: window, title: title)
        )
    }

    /// Only the path bar tells the folder's URL.
    private func folderURL(in window: AXUIElement, title: String) throws -> String? {
        guard let sides = try child(of: window, role: kAXSplitGroupRole),
              let content = try child(of: sides, role: kAXSplitGroupRole),
              let pathBar = try child(of: content, role: kAXListRole) else { return nil }
        let steps: [AXUIElement] = try pathBar.value(kAXChildrenAttribute) ?? []
        return Self.folder(titled: title, inPath: try steps.compactMap { step in
            guard let name: String = try step.value(kAXValueAttribute),
                  let url: URL = try step.value(kAXURLAttribute) else { return nil }
            return (name, url)
        })
    }

    /// The path goes on to whatever is selected, past the folder the window
    /// is named after. With that name in it twice, it could be either.
    nonisolated static func folder(titled title: String, inPath path: [(name: String, url: URL)]) -> String? {
        let matches = path.filter { $0.name == title }
        return matches.count == 1 ? matches[0].url.absoluteString : nil
    }

    private func child(of element: AXUIElement, role: String) throws -> AXUIElement? {
        let children: [AXUIElement] = try element.value(kAXChildrenAttribute) ?? []
        return try children.first { try $0.value(kAXRoleAttribute) == role }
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
        guard let menu = try viewMenu(of: finder, processID) else { return nil }
        if let sortMenu = menu.sortMenu {
            guard try sortMenu.value(kAXTitleAttribute) == Self.sortMenuTitle else { return nil }
        }
        var state = FinderWindowState(place: place, available: [])
        for (step, item) in menu.elements {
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

    private func viewMenu(of finder: AXUIElement, _ processID: pid_t) throws -> Menu? {
        // Without Sort By, look again: turning groups off brings it back.
        if let menu, menu.processID == processID, menu.sortMenu != nil { return menu }
        guard let menuBar: AXUIElement = try finder.value(kAXMenuBarAttribute) else { return nil }
        for item: AXUIElement in try menuBar.value(kAXChildrenAttribute) ?? []
        where try item.value(kAXTitleAttribute) == "View" {
            var found = Menu(processID: processID)
            for (title, item) in try entries(of: item) {
                if let view = Self.views[title] {
                    found.elements[.view(view)] = item
                } else if title == Self.sortMenuTitle {
                    found.sortMenu = item
                    for (title, item) in try entries(of: item) {
                        if let sort = Self.sorts[title] { found.elements[.sort(sort)] = item }
                    }
                }
            }
            guard !found.elements.isEmpty else { return nil }
            menu = found
            return found
        }
        return nil
    }

    /// The items of the menu that opens from this item.
    private func entries(of item: AXUIElement) throws -> [(title: String, item: AXUIElement)] {
        let menus: [AXUIElement] = try item.value(kAXChildrenAttribute) ?? []
        return try menus.flatMap { menu -> [AXUIElement] in try menu.value(kAXChildrenAttribute) ?? [] }
            .compactMap { child in
                let title: String? = try child.value(kAXTitleAttribute)
                return title.map { ($0, child) }
            }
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
            let found = window.menu?.elements.count ?? 0
            LoreleiDiagLog.log(
                "finder-probe: \(pass) read \(took), commands \(found)/\(views.count + sorts.count), "
                    + "enabled \(state?.available.count ?? 0), view \(state?.view?.rawValue ?? "unknown"), "
                    + "sort \(state?.sort?.rawValue ?? "unknown"), window \(state?.place.windowID ?? 0), "
                    + "folder \(state?.place.folder?.hashValue ?? 0), "
                    + "folder known \(state?.place.folder != nil ? "yes" : "no")"
            )
            let checkStart = ContinuousClock.now
            let place = window.placeNow()
            let checkTook = checkStart.duration(to: .now)
            LoreleiDiagLog.log(
                "finder-probe: \(pass) check before a press \(checkTook), "
                    + "same place \(place != nil && place == state?.place ? "yes" : "no")"
            )
        }
        window.logWhetherItemsTellTheFolder()
    }

    /// The path bar is hidden by default, so it matters whether the files in
    /// the window tell their folder too. Logs roles only, never a name.
    private func logWhetherItemsTellTheFolder() {
        guard let app = NSWorkspace.shared.frontmostApplication,
              let front: AXUIElement = try? AXUIElementCreateApplication(app.processIdentifier)
                  .value(kAXFocusedWindowAttribute),
              let folder = placeNow()?.folder.flatMap(URL.init(string:)),
              let sides = try? child(of: front, role: kAXSplitGroupRole),
              let content = try? child(of: sides, role: kAXSplitGroupRole) else {
            LoreleiDiagLog.log("finder-probe: items not looked at")
            return
        }
        func search(_ element: AXUIElement, _ path: [String]) throws -> (URL, [String])? {
            guard path.count < 8 else { return nil }
            for child: AXUIElement in try element.value(kAXChildrenAttribute) ?? [] {
                let role: String = try child.value(kAXRoleAttribute) ?? "?"
                if path.isEmpty, role == kAXListRole { continue }
                if let url: URL = try child.value(kAXURLAttribute) { return (url, path + [role]) }
                if let found = try search(child, path + [role]) { return found }
            }
            return nil
        }
        let start = ContinuousClock.now
        guard let (url, path) = try? search(content, []) else {
            LoreleiDiagLog.log("finder-probe: no item tells its URL, took \(start.duration(to: .now))")
            return
        }
        let isInFolder = url.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path
        LoreleiDiagLog.log(
            "finder-probe: first item at \(path.joined(separator: ">")), in this folder \(isInFolder ? "yes" : "no"), "
                + "took \(start.duration(to: .now))"
        )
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
