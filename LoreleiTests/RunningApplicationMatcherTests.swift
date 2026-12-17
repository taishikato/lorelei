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
    private let safariPreview = RunningAppCandidate(
        processIdentifier: 300,
        bundleIdentifier: "com.apple.SafariTechnologyPreview",
        localizedName: "Safari Technology Preview",
        activationPolicy: .regular
    )
    private let menuBarApp = RunningAppCandidate(
        processIdentifier: 400,
        bundleIdentifier: "pl.maketheweb.cleanshotx",
        localizedName: "CleanShot X",
        activationPolicy: .accessory
    )
    private let code = RunningAppCandidate(
        processIdentifier: 500,
        bundleIdentifier: "com.example.Code",
        localizedName: "Code",
        activationPolicy: .regular
    )
    private let visualStudioCode = RunningAppCandidate(
        processIdentifier: 501,
        bundleIdentifier: "com.microsoft.VSCode",
        localizedName: "Visual Studio Code",
        activationPolicy: .regular
    )

    @Test func appNameResolvesToTheAppNotItsHelperProcesses() {
        for order in [[savePanelService, textEdit], [textEdit, savePanelService]] {
            #expect(RunningAppCandidate.ranked(order, appName: "TextEdit", bundleIdentifier: nil) == [textEdit])
        }
    }

    @Test func bundleIdentifierMustMatchExactly() {
        let safari = RunningAppCandidate.ranked(
            [safariPreview],
            appName: "Safari",
            bundleIdentifier: "com.apple.Safari"
        )
        let chromeByBundle = RunningAppCandidate.ranked(
            [chromeHelper],
            appName: "Chrome",
            bundleIdentifier: "com.google.Chrome"
        )
        #expect(safari.isEmpty)
        #expect(chromeByBundle.isEmpty)
    }

    @Test func bundleIdentifierMatchIgnoresCase() {
        #expect(RunningAppCandidate.ranked([textEdit], appName: nil, bundleIdentifier: "com.apple.textedit") == [textEdit])
    }

    @Test func bundleIdentifierIgnoresTheName() {
        let ranked = RunningAppCandidate.ranked(
            [textEdit, chrome],
            appName: "TextEdit",
            bundleIdentifier: "com.google.Chrome"
        )
        #expect(ranked == [chrome])
    }

    @Test func nameNeverResolvesToADifferentApp() {
        #expect(RunningAppCandidate.ranked([safariPreview], appName: "Safari", bundleIdentifier: nil).isEmpty)
        #expect(RunningAppCandidate.ranked([chromeHelper], appName: "Chrome", bundleIdentifier: nil).isEmpty)
        #expect(RunningAppCandidate.ranked([safariPreview], appName: "Safari Technology", bundleIdentifier: nil).isEmpty)
    }

    @Test func nameWithoutTheVendorPrefixResolvesToTheApp() {
        for order in [[chromeHelper, chrome], [chrome, chromeHelper]] {
            #expect(RunningAppCandidate.ranked(order, appName: "Chrome", bundleIdentifier: nil) == [chrome])
        }
    }

    @Test func exactNameOutranksNameSuffix() {
        let ranked = RunningAppCandidate.ranked([visualStudioCode, code], appName: "code", bundleIdentifier: nil)
        #expect(ranked == [code, visualStudioCode])
    }

    @Test func bundleFileNameNamesTheAppWhenItsLocalizedNameDiffers() {
        let vsCode = RunningAppCandidate(
            processIdentifier: 600,
            bundleIdentifier: "com.microsoft.VSCode",
            localizedName: "Code",
            bundleName: "Visual Studio Code",
            activationPolicy: .regular
        )
        #expect(RunningAppCandidate.ranked([vsCode], appName: "Visual Studio Code", bundleIdentifier: nil) == [vsCode])
        #expect(RunningAppCandidate.ranked([vsCode], appName: "Studio Code", bundleIdentifier: nil) == [vsCode])
        #expect(RunningAppCandidate.ranked([vsCode], appName: "Visual Studio", bundleIdentifier: nil).isEmpty)
    }

    @Test func prohibitedHelperIsNeverATargetEvenByBundleIdentifier() {
        let ranked = RunningAppCandidate.ranked(
            [savePanelService],
            appName: nil,
            bundleIdentifier: "com.apple.appkit.xpc.openAndSavePanelService"
        )
        #expect(ranked.isEmpty)
    }

    @Test func menuBarAppIsATargetByExactNameOrBundleIdentifier() {
        #expect(RunningAppCandidate.ranked([chrome, menuBarApp], appName: "CleanShot X", bundleIdentifier: nil) == [menuBarApp])
        #expect(RunningAppCandidate.ranked([menuBarApp], appName: nil, bundleIdentifier: "pl.maketheweb.cleanshotx") == [menuBarApp])
        #expect(RunningAppCandidate.ranked([menuBarApp], appName: "X", bundleIdentifier: nil).isEmpty)
    }
}
