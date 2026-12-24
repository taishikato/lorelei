//
//  LoreleiApp.swift
//  Lorelei
//
//  Accessory companion app. It waits in the menu bar, whose menu opens the
//  agent panel and a standard macOS settings window.
//

import AppKit
import SwiftUI

struct AXProbeRequest: Equatable {
    let wake: Bool
}

struct FinderCheckRequest {
    /// The full path. A name could also be some other folder.
    let folder: String
    let prompt: String
    /// How the window should end up. What it leaves out should not change.
    let expected: FinderGoal
    let interruption: (delay: Duration, prompt: String?)?
}

enum LoreleiDebugURLHandler {
    static func debugPrompt(fromURL url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "lorelei",
              components.host == "run",
              let prompt = components.queryItems?.first(where: { $0.name == "prompt" })?.value
        else {
            return nil
        }

        return prompt
    }

    static func axProbeRequest(url: URL) -> AXProbeRequest? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "lorelei",
              components.host == "ax-probe" else {
            return nil
        }
        let wake = components.queryItems?.first(where: { $0.name == "wake" })?.value == "1"
        return AXProbeRequest(wake: wake)
    }

    /// Parses `lorelei://finder-check?folder=PATH&prompt=...&expect=list,name`,
    /// optionally with `after=MS` and `then=...` for a correction, or
    /// `after=MS` alone for Stop. `expect=none` is for requests to refuse.
    static func finderCheckRequest(url: URL) -> FinderCheckRequest? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "lorelei", components.host == "finder-check" else { return nil }
        func value(_ name: String) -> String? {
            components.queryItems?.first { $0.name == name }?.value
        }
        guard let folder = value("folder"), !folder.isEmpty, let prompt = value("prompt"),
              let expect = value("expect") else { return nil }
        var expected = FinderGoal()
        for name in expect.split(separator: ",").map(String.init) where name != "none" {
            if let view = FinderView(rawValue: name) {
                expected.view = view
            } else if let sort = FinderSort(rawValue: name) {
                expected.sort = sort
            } else {
                return nil
            }
        }
        let delay = value("after").flatMap(Int.init)
        return FinderCheckRequest(
            folder: folder,
            prompt: prompt,
            expected: expected,
            interruption: delay.map { (.milliseconds($0), value("then")) }
        )
    }

#if DEBUG
    /// Parses `lorelei://finder-voice?folder=PATH`, with one `say=...` for
    /// each sentence the user is going to say.
    static func finderVoiceTrialRequest(url: URL) -> FinderVoiceTrialRequest? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "lorelei", components.host == "finder-voice",
              let folder = components.queryItems?.first(where: { $0.name == "folder" })?.value, !folder.isEmpty
        else { return nil }
        let sentences = components.queryItems?.filter { $0.name == "say" }.compactMap(\.value) ?? []
        return FinderVoiceTrialRequest(folder: folder, sentences: sentences, wordsFile: trialWordsFile())
    }

    /// `open Lorelei.app --args -LoreleiFinderTrialWords FILE`, for one trial
    /// the user agreed to. Any app can open a link and settings outlive the
    /// trial, so neither can ask for words to be kept.
    static func trialWordsFile(
        launchedWith arguments: [String: Any] = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
    ) -> String? {
        arguments["LoreleiFinderTrialWords"] as? String
    }
#endif

    /// Parses `lorelei://finder-trace?folder=PATH`.
    static func finderTraceFolder(url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "lorelei", components.host == "finder-trace" else { return nil }
        return components.queryItems?.first { $0.name == "folder" }?.value
    }

    static func isFinderProbe(url: URL) -> Bool {
        url.scheme == "lorelei" && url.host() == "finder-probe"
    }

    /// Parses `lorelei://wake-probe?on=1|0`. Returns nil when the host is not
    /// wake-probe; otherwise the desired on/off state (default on).
    static func wakeProbeRequest(url: URL) -> Bool? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "lorelei",
              components.host == "wake-probe" else {
            return nil
        }
        guard let onValue = components.queryItems?.first(where: { $0.name == "on" })?.value else {
            return true
        }
        return onValue != "0"
    }
}

@main
struct LoreleiApp: App {
    @NSApplicationDelegateAdaptor(CompanionAppDelegate.self) var appDelegate

    var body: some Scene {
        // The app is driven by AppKit windows managed by the AppDelegate.
        // This empty Settings scene satisfies SwiftUI's requirement for at least
        // one scene while LSUIElement=true keeps the Dock icon hidden by default.
        Settings {
            EmptyView()
        }
        .commands {
            // The real settings live in an AppKit window opened from the
            // menu bar. Remove the default "Settings…"
            // menu item (and its Cmd-, shortcut) so the placeholder SwiftUI
            // Settings scene is never surfaced when the app is .regular.
            CommandGroup(replacing: .appSettings) { }
        }
    }
}

/// Manages the companion lifecycle: creates the menu bar item, settings
/// window controller, and companion voice pipeline on launch.
@MainActor
final class CompanionAppDelegate: NSObject, NSApplicationDelegate {
    private var settingsWindowController: SettingsWindowController?
    private var onboardingWindowController: OnboardingWindowController?
    private var toolbarController: LoreleiToolbarController?
    private var voiceSessionPanelController: VoiceSessionPanelController?
    private var menuBarController: LoreleiMenuBarController?
    private let companionManager = makeCompanionManager()
#if DEBUG
    private let wakeWordProbe = WakeWordProbe()
#endif

    private static func makeCompanionManager() -> CompanionManager {
        guard let runner = FinderCommandRunner.prototypeIfEnabled() else { return CompanionManager() }
        guard !UserDefaults.standard.bool(forKey: "LoreleiFinderHoldToTalk") else {
            return CompanionManager(finderRunner: runner)
        }
        let devices = AudioInputDeviceStore()
        return CompanionManager(
            buddyDictationManager: BuddyDictationManager(audioInputDeviceStore: devices),
            finderRunner: runner,
            voiceSession: VoiceSession(
                runner: runner,
                listener: AppleSpeechListener(capture: BuddyLiveMicrophoneCapture(audioInputDeviceStore: devices)),
                requestAccess: BuddyLiveMicrophoneCapture.requestAccess
            )
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Unit tests bring their own objects.
        guard !UnitTestHost.isActive else { return }
        print("🎯 Lorelei: Starting...")
        print("🎯 Lorelei: Version \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown")")

        UserDefaults.standard.register(defaults: ["NSInitialToolTipDelay": 0])

        LoreleiAnalytics.capture(.appLaunched)
        Task { await AudioPlugIns.list() }

        settingsWindowController = SettingsWindowController(companionManager: companionManager)
        onboardingWindowController = OnboardingWindowController(companionManager: companionManager)
        toolbarController = LoreleiToolbarController(companionManager: companionManager)
        toolbarController?.onOpenSettings = { [weak self] in self?.openSettings() }
        voiceSessionPanelController = companionManager.voiceSession.map {
            VoiceSessionPanelController(session: $0) {
                guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
                else { return }
                NSWorkspace.shared.open(url)
            }
        }
        menuBarController = LoreleiMenuBarController(companionManager: companionManager, actions: .init(
            openAgent: { [weak self] in self?.toolbarController?.setExpanded(true) },
            openHistory: { HistoryWindowController.shared.show() },
            openSettings: { [weak self] in self?.openSettings() }
        ))
#if DEBUG
        // `open Lorelei.app --args -LoreleiFinderTrialOnly YES`. The shortcut
        // does nothing until a trial is ready.
        if UserDefaults.standard.bool(forKey: "LoreleiFinderTrialOnly") { companionManager.keepSpeechForFinderTrial() }
#endif
        companionManager.start()
#if DEBUG
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleGetURLEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
#endif
        toolbarController?.show()
        menuBarController?.show()
        // Guide fresh installs through a first-run flow before falling back
        // to auto-opening settings when permissions are missing or revoked.
        if LoreleiOnboarding.shouldShow() {
            onboardingWindowController?.show()
        } else if !companionManager.allPermissionsGranted {
            settingsWindowController?.show()
        }
    }

    /// The menu bar has no room for every icon, and macOS lets users hide them.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        toolbarController?.setExpanded(true)
        return false
    }

    private func openSettings() {
        // Collapse the floating panel so it doesn't sit over the window.
        toolbarController?.setExpanded(false)
        settingsWindowController?.show()
    }

    func applicationWillTerminate(_ notification: Notification) {
        companionManager.stop()
    }

#if DEBUG
    /// Modern AppKit delivers scheme opens here; the kAEGetURL handler below
    /// stays as a fallback for Apple-Event senders.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { handleDebugURL(url) }
    }
#endif

#if DEBUG
    @objc private func handleGetURLEvent(
        _ event: NSAppleEventDescriptor,
        withReplyEvent replyEvent: NSAppleEventDescriptor
    ) {
        guard let urlString = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URL(string: urlString)
        else {
            return
        }

        handleDebugURL(url)
    }

    private func handleDebugURL(_ url: URL) {
        if let request = LoreleiDebugURLHandler.axProbeRequest(url: url) {
            AXFocusProbe.runAndLog(wake: request.wake)
        } else if LoreleiDebugURLHandler.isFinderProbe(url: url) {
            AXFinderWindow.probeAndLog()
        } else if let folder = LoreleiDebugURLHandler.finderTraceFolder(url: url) {
            Task { await AXFinderWindow.traceAndLog(inFolder: folder) }
        } else if let check = LoreleiDebugURLHandler.finderCheckRequest(url: url) {
            companionManager.runFinderCheck(check)
        } else if let trial = LoreleiDebugURLHandler.finderVoiceTrialRequest(url: url) {
            companionManager.startFinderVoiceTrial(trial)
        } else if let enabled = LoreleiDebugURLHandler.wakeProbeRequest(url: url) {
            if enabled {
                wakeWordProbe.start()
            } else {
                wakeWordProbe.stop()
            }
        } else if let prompt = LoreleiDebugURLHandler.debugPrompt(fromURL: url) {
            companionManager.handleDebugPrompt(prompt)
        }
    }
#endif

}
