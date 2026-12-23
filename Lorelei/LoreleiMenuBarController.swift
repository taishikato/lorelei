//
//  LoreleiMenuBarController.swift
//  Lorelei
//
//  All that is left on the screen while nobody talks to Lorelei: its symbol
//  in the menu bar, with a menu for everything that is not about talking.
//

import AppKit

@MainActor
final class LoreleiMenuBarController: NSObject, NSMenuDelegate {
    struct Actions {
        let openAgent: @MainActor () -> Void
        let openHistory: @MainActor () -> Void
        let openSettings: @MainActor () -> Void
    }

    private let companionManager: CompanionManager
    private let actions: Actions
    private var item: NSStatusItem?

    init(companionManager: CompanionManager, actions: Actions) {
        self.companionManager = companionManager
        self.actions = actions
    }

    func show() {
        guard item == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = Self.symbol
        item.button?.toolTip = "Lorelei"
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        self.item = item
    }

    /// The menu says what is true at the moment it opens.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        for item in makeItems() { menu.addItem(item) }
    }

    func makeItems() -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        let keys = BuddyPushToTalkShortcut.currentShortcutOption.keySymbols
        if let session = companionManager.voiceSession {
            let talk = ActionMenuItem(session.isActive ? "Stop Listening" : "Start Listening") {
                if session.isActive { session.end() } else { session.start() }
            }
            talk.badge = NSMenuItemBadge(string: keys)
            let type = ActionMenuItem("Type a Request…") { session.beginTyping() }
            // Dictation pastes into the field that has the keyboard, so
            // nothing may open one of its own meanwhile.
            for item in [talk, type] { item.isEnabled = session.isActive || session.canListen() }
            items += [talk, type]
        } else {
            let hint = NSMenuItem(title: "Hold to Talk", action: nil, keyEquivalent: "")
            hint.badge = NSMenuItemBadge(string: keys)
            hint.isEnabled = false
            items.append(hint)
        }
        let agent = NSMenuItem(title: "Agent", action: nil, keyEquivalent: "")
        agent.submenu = makeAgentMenu()
        items += [
            .separator(), agent, ActionMenuItem("Settings…", key: ",") { [actions] in actions.openSettings() },
            .separator(), ActionMenuItem("Quit Lorelei", key: "q") { NSApp.terminate(nil) }
        ]
        return items
    }

    private func makeAgentMenu() -> NSMenu {
        let store = companionManager.agentProjectStore
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(ActionMenuItem("Open Agent Window…") { [actions] in actions.openAgent() })

        let selected = store.activeProjects.first { $0.id == store.selectedProjectID }
        let project = NSMenuItem(
            title: "Project: \(AgentProjectPresentation.projectMenuTitle(selectedProject: selected))", action: nil, keyEquivalent: ""
        )
        let projects = NSMenu()
        projects.autoenablesItems = false
        let choices = [(UUID?.none, AgentProjectPresentation.generalProjectName)]
            + store.activeProjects.map { ($0.id, AgentProjectPresentation.projectMenuTitle(selectedProject: $0)) }
        for (id, name) in choices {
            let choice = ActionMenuItem(name) { [companionManager] in
                guard id != store.selectedProjectID else { return }
                companionManager.selectSession(agentID: store.selectedAgentID, projectID: id)
            }
            choice.state = id == store.selectedProjectID ? .on : .off
            projects.addItem(choice)
        }
        project.submenu = projects
        menu.addItem(project)
        menu.addItem(ActionMenuItem("History…") { [actions] in actions.openHistory() })
        return menu
    }

    /// The ribbon of the app icon, folded over itself. Where the front part
    /// passes over the back one a gap is cut, as in the symbols of macOS.
    static let symbol: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let back = CGMutablePath()
            back.move(to: CGPoint(x: 2.3, y: 8.6))
            back.addCurve(to: CGPoint(x: 7.4, y: 3.7), control1: CGPoint(x: 3.3, y: 5), control2: CGPoint(x: 5.2, y: 3.7))
            back.addCurve(to: CGPoint(x: 13.6, y: 12.2), control1: CGPoint(x: 10.1, y: 3.7), control2: CGPoint(x: 11.4, y: 12.2))
            back.addCurve(to: CGPoint(x: 15.8, y: 10.2), control1: CGPoint(x: 14.6, y: 12.2), control2: CGPoint(x: 15.3, y: 11.4))
            let front = CGMutablePath()
            front.move(to: CGPoint(x: 2.2, y: 13.2))
            front.addCurve(to: CGPoint(x: 6.4, y: 6.8), control1: CGPoint(x: 3.5, y: 9.2), control2: CGPoint(x: 4.8, y: 6.8))
            front.addCurve(to: CGPoint(x: 11.7, y: 13.8), control1: CGPoint(x: 8.4, y: 6.8), control2: CGPoint(x: 9.8, y: 13.8))
            front.addCurve(to: CGPoint(x: 15.8, y: 6), control1: CGPoint(x: 13.6, y: 13.8), control2: CGPoint(x: 14.8, y: 9.8))

            func stroke(_ path: CGPath, width: CGFloat, mode: CGBlendMode = .normal) {
                context.setBlendMode(mode)
                context.setLineWidth(width)
                context.addPath(path)
                context.strokePath()
            }
            context.setStrokeColor(.black)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            stroke(back, width: 2.15)
            stroke(front, width: 4.9, mode: .destinationOut)
            stroke(front, width: 2.65)
            context.endTransparencyLayer()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Lorelei"
        return image
    }()
}

/// A menu item that carries its own action.
final class ActionMenuItem: NSMenuItem {
    private let run: @MainActor @Sendable () -> Void

    init(_ title: String, key: String = "", run: @escaping @MainActor @Sendable () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(carryOut), keyEquivalent: key)
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func carryOut() {
        let run = run
        deferredAction { run() }
    }
}
