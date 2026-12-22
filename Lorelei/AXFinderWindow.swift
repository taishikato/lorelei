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
    /// What the window draws, by identifier. The menu's checkmark for the
    /// view follows up to a second later; the one for the order does not.
    private static let drawnViews: [String: FinderView] = [
        "IconView": .icons, "ListView": .list, "ColumnView": .columns, "GalleryView": .gallery
    ]
    private static let sortMenuTitle = "Sort By"
    private static let titles: [FinderStep: String] = Dictionary(
        uniqueKeysWithValues: views.map { (.view($1), $0) } + sorts.map { (.sort($1), $0) }
    )

    /// Found by the last read, for the press that follows it. Never kept
    /// longer: a change of view rebuilds Sort By, and an old item then
    /// stands for another command.
    private var items: [FinderStep: AXUIElement] = [:]

    var isFinderInFront: Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder"
    }

    private var front: (window: AXUIElement, id: Int)?

    func read() -> FinderWindowState? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier == "com.apple.finder" else { return nil }
        return try? state(of: AXUIElementCreateApplication(app.processIdentifier))
    }

    /// Asks Finder itself whether it is in front: `NSWorkspace` only learns of
    /// a switch when the main run loop turns, which is after the press.
    func placeNow() -> FinderWindowState.Place? {
        guard let processID = NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.apple.finder").first?.processIdentifier else { return nil }
        let finder = AXUIElementCreateApplication(processID)
        guard (try? finder.value(kAXFrontmostAttribute)) == true else { return nil }
        return try? place(in: finder)
    }

    func press(_ step: FinderStep) -> Bool {
        guard let item = items[step], let title: String = try? item.value(kAXTitleAttribute),
              Self.titles[step] == title else { return false }
        let result = AXUIElementPerformAction(item, kAXPressAction as CFString)
        // No reply in time does not mean it failed; the window tells.
        return result == .success || result == .cannotComplete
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
        guard let content = try content(of: window), let pathBar = try child(of: content, role: kAXListRole) else {
            return nil
        }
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

    /// Everything beside the sidebar.
    private func content(of window: AXUIElement) throws -> AXUIElement? {
        guard let sides = try child(of: window, role: kAXSplitGroupRole) else { return nil }
        return try child(of: sides, role: kAXSplitGroupRole)
    }

    private func drawnView(in element: AXUIElement, depth: Int = 0) throws -> FinderView? {
        for child: AXUIElement in try element.value(kAXChildrenAttribute) ?? [] {
            if let id: String = try child.value(kAXIdentifierAttribute), let view = Self.drawnViews[id] { return view }
            // The items are in there, and a folder can hold thousands.
            let role: String? = try child.value(kAXRoleAttribute)
            guard depth < 3, role != kAXListRole, role != kAXOutlineRole else { continue }
            if let view = try drawnView(in: child, depth: depth + 1) { return view }
        }
        return nil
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

    private func state(of finder: AXUIElement) throws -> FinderWindowState? {
        items = [:]
        guard let place = try place(in: finder) else { return nil }
        items = try findItems(of: finder)
        var state = FinderWindowState(place: place, available: [])
        for (step, item) in items {
            if try item.value(kAXEnabledAttribute) == true { state.available.insert(step) }
            guard let mark: String = try item.value(kAXMenuItemMarkCharAttribute), !mark.isEmpty else { continue }
            switch step {
            case .view(let view): state.view = view
            case .sort(let sort): state.sort = sort
            }
        }
        let window: AXUIElement? = try finder.value(kAXFocusedWindowAttribute)
        let drawn = try window.flatMap(content(of:)).flatMap { try drawnView(in: $0) }
        if let drawn {
            state.view = drawn
        } else if state.view == .icons || state.view == .list {
            // These are always recognized, so this is an old mark.
            state.view = nil
        }
        // Without any view command enabled this is the desktop, a sheet or
        // another window that is not a folder.
        return state.available.contains(where: \.isView) ? state : nil
    }

    private func findItems(of finder: AXUIElement) throws -> [FinderStep: AXUIElement] {
        var found: [FinderStep: AXUIElement] = [:]
        guard let menuBar: AXUIElement = try finder.value(kAXMenuBarAttribute) else { return found }
        for item: AXUIElement in try menuBar.value(kAXChildrenAttribute) ?? []
        where try item.value(kAXTitleAttribute) == "View" {
            for (title, item) in try entries(of: item) {
                if let view = Self.views[title] {
                    found[.view(view)] = item
                } else if title == Self.sortMenuTitle {
                    // Clean Up By holds items of the same names.
                    for (title, item) in try entries(of: item) {
                        if let sort = Self.sorts[title] { found[.sort(sort)] = item }
                    }
                }
            }
            break
        }
        return found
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
        for pass in ["first", "second"] {
            let start = ContinuousClock.now
            let state = window.read()
            let took = start.duration(to: .now)
            let found = window.items.count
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
              let content = try? content(of: front) else {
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

/// How Finder itself behaves around a command, with nothing of the runner in
/// between. Changes the view and sort order of one test folder.
extension AXFinderWindow {
    static func traceAndLog(inFolder path: String) async {
        func log(_ text: String) { LoreleiDiagLog.log("finder-trace: \(text)") }
        let window = AXFinderWindow()
        guard window.isFinderInFront, let place = window.read()?.place,
              let front = place.folder.flatMap(URL.init(string:)), front.isFileURL,
              front.resolvingSymlinksInPath().path == URL(filePath: path).resolvingSymlinksInPath().path else {
            log("ENDED, the test folder is not in front")
            return
        }
        for step: FinderStep in [.view(.icons), .sort(.dateAdded), .view(.list), .sort(.size), .sort(.name),
                                 .view(.columns), .view(.gallery)] {
            _ = window.read()
            guard window.isFinderInFront, window.placeNow() == place else {
                log("ENDED, the test window was lost")
                return
            }
            let start = ContinuousClock.now
            func time() -> String { "\(Int((start.duration(to: .now) / .milliseconds(1)).rounded())) ms" }
            log("== \(step) \(window.press(step) ? "sent" : "NOT SENT") after \(time())")
            var last: [String: String] = [:]
            func note(_ what: String, _ value: String) {
                guard last[what] != value else { return }
                last[what] = value
                log("\(time()) \(what): \(value)")
            }
            while start.duration(to: .now) < .milliseconds(1800) {
                guard window.isFinderInFront else {
                    log("ENDED, Finder is not in front")
                    return
                }
                let standing = FinderCheckPlace(window.placeNow(), comparedWith: place)
                note("place", standing.rawValue)
                guard standing != .lost else {
                    log("ENDED, the test window was lost")
                    return
                }
                note("content", (try? window.contentLabel()) ?? "unreadable")
                let state = window.read()
                note("read", "\(state?.view?.rawValue ?? "unknown") \(state?.sort?.rawValue ?? "unknown")")
                note("menu", window.menuLabel())
                try? await Task.sleep(for: .milliseconds(15))
            }
        }
        log("done")
    }

    private func menuLabel() -> String {
        func describe(_ name: String, _ step: FinderStep) -> String {
            guard let item = items[step] else { return "\(name) missing" }
            let isOn: Bool? = try? item.value(kAXEnabledAttribute)
            let mark: String? = try? item.value(kAXMenuItemMarkCharAttribute)
            return name + (isOn == true ? "" : " off") + (mark?.isEmpty == false ? " MARKED" : "")
        }
        return (FinderView.allCases.map { describe($0.rawValue, .view($0)) }
            + FinderSort.allCases.map { describe($0.rawValue, .sort($0)) }).joined(separator: ", ")
    }

    /// Which view the window really draws, and which column a list sorts by.
    private func contentLabel() throws -> String {
        guard let app = NSWorkspace.shared.frontmostApplication,
              let front: AXUIElement = try AXUIElementCreateApplication(app.processIdentifier)
                  .value(kAXFocusedWindowAttribute),
              let content = try content(of: front) else { return "none" }
        var found: [String] = [], outline: [String] = []
        // Identifiers of items are file names, so only two kinds are kept.
        func look(_ element: AXUIElement, _ depth: Int) throws {
            for child: AXUIElement in try element.value(kAXChildrenAttribute) ?? [] {
                let role: String? = try child.value(kAXRoleAttribute)
                let id: String? = try child.value(kAXIdentifierAttribute)
                if let id, id.hasSuffix("View"), role != kAXGroupRole { found.append(id) }
                let direction: String? = try child.value(kAXSortDirectionAttribute)
                if let id, role == kAXButtonRole, let direction, direction != kAXUnknownSortDirectionValue {
                    found.append("\(id) \(direction)")
                }
                if [kAXScrollAreaRole, kAXBrowserRole, kAXListRole, kAXOutlineRole, "AXCollection"].contains(role) {
                    outline.append("\(depth) \(role ?? "?") \(id ?? "-")")
                }
                if role != kAXRowRole, depth < 3 { try look(child, depth + 1) }
            }
        }
        try look(content, 0)
        return found.isEmpty ? "unknown " + outline.joined(separator: ", ") : found.joined(separator: "; ")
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
