import Foundation
@testable import SwiftPMToolchain
import Testing

@Suite("SwiftPM test product resolver")
struct SwiftPMTestProductResolverTests {
    private func makeTemporaryDirectory() throws -> URL {
        let url = TestTemp.root
            .appendingPathComponent("mutantkit-product-resolver-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeBundle(named name: String, in directory: URL, withBinary: Bool = true) throws {
        let bundle = directory.appendingPathComponent("\(name).xctest", isDirectory: true)
        let macOS = bundle.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        if withBinary {
            try Data("fake binary".utf8).write(to: macOS.appendingPathComponent(name))
        }
    }

    @Test("Resolves the one unambiguous .xctest bundle's binary")
    func resolvesTheOneBundle() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try makeBundle(named: "PricingPackageTests", in: directory)

        let resolved = try #require(SwiftPMTestProductResolver.resolve(productsDirectory: directory, platform: .macOS))
        // Suffix, not full-path equality: `FileManager.contentsOfDirectory`
        // returns paths with macOS's /var -> /private/var temp-dir symlink
        // already resolved, which a plain, unresolved `directory` URL is
        // not -- comparing the structurally-meaningful tail avoids a false
        // mismatch from that unrelated normalization difference.
        #expect(resolved.path.hasSuffix("PricingPackageTests.xctest/Contents/MacOS/PricingPackageTests"))
    }

    @Test("Two .xctest bundles is ambiguous, not a first-one-wins guess")
    func twoBundlesIsAmbiguous() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try makeBundle(named: "FirstPackageTests", in: directory)
        try makeBundle(named: "SecondPackageTests", in: directory)

        #expect(SwiftPMTestProductResolver.resolve(productsDirectory: directory, platform: .macOS) == nil)
    }

    @Test("No .xctest bundle at all is unsupported")
    func noBundleIsUnsupported() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        #expect(SwiftPMTestProductResolver.resolve(productsDirectory: directory, platform: .macOS) == nil)
    }

    @Test("A bundle whose own binary is missing is unsupported")
    func bundleMissingBinaryIsUnsupported() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try makeBundle(named: "PricingPackageTests", in: directory, withBinary: false)

        #expect(SwiftPMTestProductResolver.resolve(productsDirectory: directory, platform: .macOS) == nil)
    }

    @Test("A nonexistent products directory is unsupported")
    func nonexistentDirectoryIsUnsupported() {
        let directory = TestTemp.root.appendingPathComponent("mutantkit-does-not-exist-\(UUID().uuidString)")
        #expect(SwiftPMTestProductResolver.resolve(productsDirectory: directory, platform: .macOS) == nil)
    }

    @Test("Linux: the one .xctest executable file is the binary")
    func linuxResolvesTheExecutable() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let binary = directory.appendingPathComponent("PricingPackageTests.xctest")
        try Data("elf".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)

        let resolved = try #require(SwiftPMTestProductResolver.resolve(productsDirectory: directory, platform: .linux))
        #expect(resolved.path.hasSuffix("/PricingPackageTests.xctest"))
        // The same directory is not a macOS product: there is no bundle to look inside.
        #expect(SwiftPMTestProductResolver.resolve(productsDirectory: directory, platform: .macOS) == nil)
    }

    @Test("Linux: a non-executable file, a directory, or two products are refused")
    func linuxRefusals() throws {
        let plain = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: plain) }
        let plainBinary = plain.appendingPathComponent("APackageTests.xctest")
        try Data("elf".utf8).write(to: plainBinary)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: plainBinary.path)
        #expect(SwiftPMTestProductResolver.resolve(productsDirectory: plain, platform: .linux) == nil)

        let bundle = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: bundle) }
        try makeBundle(named: "APackageTests", in: bundle)
        #expect(SwiftPMTestProductResolver.resolve(productsDirectory: bundle, platform: .linux) == nil)

        let two = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: two) }
        for name in ["APackageTests", "BPackageTests"] {
            let url = two.appendingPathComponent("\(name).xctest")
            try Data("elf".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        #expect(SwiftPMTestProductResolver.resolve(productsDirectory: two, platform: .linux) == nil)
    }

    @Test("A named test target resolves to its own bundle's binary among several")
    func resolvesByTarget() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try makeBundle(named: "ATests", in: directory)
        try makeBundle(named: "BTests", in: directory)
        try makeBundle(named: "EmptyTests", in: directory, withBinary: false)

        let resolvedB = SwiftPMTestProductResolver.resolve(productsDirectory: directory, testTarget: "BTests", platform: .macOS)
        #expect(resolvedB?.lastPathComponent == "BTests")
        #expect(SwiftPMTestProductResolver.resolve(productsDirectory: directory, testTarget: "EmptyTests", platform: .macOS) == nil)
        #expect(SwiftPMTestProductResolver.resolve(productsDirectory: directory, testTarget: "NoSuchTests", platform: .macOS) == nil)
    }

    @Test("On Linux every test target resolves to the one test image, and several images stay ambiguous")
    func linuxTargetResolvesToTheImage() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = directory.appendingPathComponent("PricingPackageTests.xctest")
        try Data("elf".utf8).write(to: image)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: image.path)

        let resolved = SwiftPMTestProductResolver.resolve(productsDirectory: directory, testTarget: "AnyTests", platform: .linux)
        #expect(resolved?.lastPathComponent == "PricingPackageTests.xctest")

        let second = directory.appendingPathComponent("OtherPackageTests.xctest")
        try Data("elf".utf8).write(to: second)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: second.path)
        #expect(SwiftPMTestProductResolver.resolve(productsDirectory: directory, testTarget: "AnyTests", platform: .linux) == nil)
    }
}
