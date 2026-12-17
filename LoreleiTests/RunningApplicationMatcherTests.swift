//
//  RunningApplicationMatcherTests.swift
//  LoreleiTests
//

import Testing
import Foundation
@testable import Lorelei

struct RunningApplicationMatcherTests {
    private let textEdit = RunningAppCandidate(
        processIdentifier: 100,
        bundleIdentifier: "com.apple.TextEdit",
        localizedName: "TextEdit",
        activationPolicy: .regular
    )
    private let savePanelService = RunningAppCandidate(
        processIdentifier: 101,
        bundleIdentifier: "com.apple.appkit.xpc.openAndSavePanelService",
        localizedName: "Open and Save Panel Service (TextEdit)",
        activationPolicy: .prohibited
    )
    private let textEditHelper = RunningAppCandidate(
        processIdentifier: 102,
        bundleIdentifier: "com.example.TextEditHelper",
        localizedName: "TextEdit Helper",
        activationPolicy: .regular
    )
    private let chrome = RunningAppCandidate(
        processIdentifier: 200,
        bundleIdentifier: "com.google.Chrome",
        localizedName: "Google Chrome",
        activationPolicy: .regular
    )
    private let chromeHelper = RunningAppCandidate(
        processIdentifier: 201,
        bundleIdentifier: "com.google.Chrome.helper",
        localizedName: "Google Chrome Helper (Aperitif)",
        activationPolicy: .accessory
    )
    private let menuBarApp = RunningAppCandidate(
        processIdentifier: 300,
        bundleIdentifier: "pl.maketheweb.cleanshotx",
        localizedName: "CleanShot X",
        activationPolicy: .accessory
    )

    @Test func appNameResolvesToTheAppNotItsHelperProcesses() {
        for order in [[savePanelService, textEdit], [textEdit, savePanelService]] {
            let ranked = RunningAppCandidate.ranked(order, appName: "TextEdit", bundleIdentifier: nil)
            #expect(ranked == [textEdit])
        }
    }

    @Test func exactNameMatchOutranksPartialNameMatch() {
        let ranked = RunningAppCandidate.ranked([textEditHelper, textEdit], appName: "textedit", bundleIdentifier: nil)
        #expect(ranked.first == textEdit)
    }

    @Test func bundleIdentifierMatchOutranksNameMatch() {
        let ranked = RunningAppCandidate.ranked(
            [textEdit, textEditHelper],
            appName: "TextEdit",
            bundleIdentifier: "com.example.TextEditHelper"
        )
        #expect(ranked.first == textEditHelper)
    }

    @Test func prohibitedHelperIsNeverATargetEvenByBundleIdentifier() {
        let ranked = RunningAppCandidate.ranked(
            [savePanelService],
            appName: nil,
            bundleIdentifier: "com.apple.appkit.xpc.openAndSavePanelService"
        )
        #expect(ranked.isEmpty)
    }

    @Test func regularAppOutranksAccessoryHelperWithTheSameMatch() {
        for order in [[chromeHelper, chrome], [chrome, chromeHelper]] {
            let ranked = RunningAppCandidate.ranked(order, appName: "Chrome", bundleIdentifier: nil)
            #expect(ranked.first == chrome)
        }
    }

    @Test func longerRequestedNameNeverResolvesToADifferentApp() {
        let safari = RunningAppCandidate(
            processIdentifier: 400,
            bundleIdentifier: "com.apple.Safari",
            localizedName: "Safari",
            activationPolicy: .regular
        )
        let ranked = RunningAppCandidate.ranked(
            [safari],
            appName: "Safari Technology Preview",
            bundleIdentifier: nil
        )
        #expect(ranked.isEmpty)
    }

    @Test func menuBarAppIsATargetByName() {
        let ranked = RunningAppCandidate.ranked([chrome, menuBarApp], appName: "CleanShot", bundleIdentifier: nil)
        #expect(ranked == [menuBarApp])
    }
}
