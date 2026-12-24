//
//  UnitTestHost.swift
//  Lorelei
//

import Foundation

nonisolated enum UnitTestHost {
    static let isActive: Bool = {
#if DEBUG
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
#else
        false
#endif
    }()
}
