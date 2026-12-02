@testable import AppleBuildAdapters
import Foundation
import MutationModel
import SwiftPMToolchain
import Testing

@Suite("Adapter factory host support")
struct AppleAdapterFactoryHostSupportTests {
    @Test("Linux refuses every kind that needs Xcode, naming the kind and what Linux does support")
    func linuxRefusesXcodeKinds() {
        for kind in [ProjectKind.xcodeProject, .xcodeWorkspace, .swiftPackageApple] {
            #expect(throws: AppleAdapterFactory.UnsupportedHostError(kind: kind)) {
                try AppleAdapterFactory.requireHostSupport(for: kind, platform: .linux)
            }
        }
        let message = AppleAdapterFactory.UnsupportedHostError(kind: .xcodeProject).description
        #expect(message.contains("xcodeProject"))
        #expect(message.contains("only on macOS"))
        #expect(message.contains("swiftPackageMacOS"))
    }

    @Test("A host SwiftPM package is supported on Linux, and every kind is supported on macOS")
    func supportedCombinations() throws {
        try AppleAdapterFactory.requireHostSupport(for: .swiftPackageMacOS, platform: .linux)
        for kind in [ProjectKind.swiftPackageMacOS, .xcodeProject, .xcodeWorkspace, .swiftPackageApple, .auto] {
            try AppleAdapterFactory.requireHostSupport(for: kind, platform: .macOS)
        }
    }
}
