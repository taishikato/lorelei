//
//  UnitTestHost.swift
//  Lorelei
//
//  Unit tests run inside the app, on the Mac of whoever runs them.
//

import Foundation

nonisolated enum UnitTestHost {
    /// True while the app only hosts unit tests. Nothing may then appear on
    /// the screen or be heard, whatever a test forgot to replace.
    static let isActive: Bool = {
#if DEBUG
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
#else
        false
#endif
    }()
}
