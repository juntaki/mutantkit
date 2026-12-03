import AppleBuildAdapters
@testable import CLI
import Foundation
import MutationModel
import SwiftPMToolchain
import Testing

/// The Linux slice of the schemata runtime: a SwiftPM build on a Linux host links `libMutantKitSchemataRuntime.a`
/// like the macOS host build does (flat in a developer override, a `linux` entry in a bundled manifest), and every
/// place that used to assume macOS asks for the host's platform instead.
@Suite("Schemata runtime: the Linux host platform")
struct SchemataRuntimeLinuxPlatformTests {
    private func temporaryDirectory() throws -> URL {
        let dir = TestTemp.root.appendingPathComponent("linux-runtime-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("The host platform follows the host; no Xcode destination ever resolves to linux")
    func hostMapping() {
        #expect(SchemataRuntimePlatform.hostPlatform(.macOS) == .macOS)
        #expect(SchemataRuntimePlatform.hostPlatform(.linux) == .linux)
        #expect(SchemataRuntimePlatform.linux.rawValue == "linux")
        #expect(SchemataRuntimePlatform.resolve(destination: "platform=Linux") == nil)
        #expect(SchemataRuntimePlatform.resolve(destination: "platform=macOS") == .macOS)
    }

    @Test("A developer override names the host build directory directly, for linux as for macOS; the simulator keeps its subdirectory")
    func overrideLayout() throws {
        #expect(SchemataRuntimePlatform.linux.isHostBuild)
        #expect(SchemataRuntimePlatform.macOS.isHostBuild)
        #expect(!SchemataRuntimePlatform.iOSSimulator.isHostBuild)
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("!<arch>\n".utf8).write(to: dir.appendingPathComponent(SchemataRuntimeLibraryLocator.libraryFileName))
        let located = try SchemataRuntimeLibraryLocator.locate(
            for: .linux, environment: [SchemataRuntimeLibraryLocator.overrideEnvironmentVariable: dir.path],
            sourceDirectory: nil, executableURL: nil
        )
        #expect(located.provenance == .override)
        #expect(located.libraryDirectory.path == dir.path)
        let empty = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: empty) }
        #expect(throws: SchemataRuntimeLibraryLocator.LocatorError.libraryNotFound(directory: empty.path)) {
            _ = try SchemataRuntimeLibraryLocator.locate(
                for: .linux, environment: [SchemataRuntimeLibraryLocator.overrideEnvironmentVariable: empty.path],
                sourceDirectory: nil, executableURL: nil
            )
        }
    }

    @Test("A bundled manifest's linux entry resolves; a manifest with only macOS entries does not serve linux")
    func bundledLinux() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let schemata = root.appendingPathComponent("lib/mutantkit/schemata")
        try FileManager.default.createDirectory(at: schemata.appendingPathComponent("linux"), withIntermediateDirectories: true)
        let archive = Data("fake linux archive".utf8)
        try archive.write(to: schemata.appendingPathComponent("linux/libMutantKitSchemataRuntime.a"))
        let abi = SchemataRuntimeLibraryLocator.expectedRuntimeABIVersion
        func manifest(_ archives: String) -> Data {
            Data(#"{"schemaVersion": 1, "runtimeABIVersion": \#(abi), "archives": [\#(archives)]}"#.utf8)
        }
        let linuxEntry = #"{"platform": "linux", "path": "linux/libMutantKitSchemataRuntime.a", "sha256": "\#(SHA256Digest.of(archive).rawValue)", "architectures": ["x86_64"]}"#
        try manifest(linuxEntry).write(to: schemata.appendingPathComponent("manifest.json"))
        let located = try SchemataRuntimeLibraryLocator.locate(
            for: .linux, environment: [:], sourceDirectory: nil, executableURL: root.appendingPathComponent("mutantkit")
        )
        #expect(located.provenance == .bundled)
        #expect(located.archivePath.lastPathComponent == "libMutantKitSchemataRuntime.a")

        let macOnly = #"{"platform": "macosx", "path": "linux/libMutantKitSchemataRuntime.a", "sha256": "\#(SHA256Digest.of(archive).rawValue)", "architectures": ["arm64"]}"#
        try manifest(macOnly).write(to: schemata.appendingPathComponent("manifest.json"))
        #expect(throws: (any Error).self) {
            _ = try SchemataRuntimeLibraryLocator.locate(
                for: .linux, environment: [:], sourceDirectory: nil, executableURL: root.appendingPathComponent("mutantkit")
            )
        }
    }

    @Test("Doctor on a Linux host checks the linux archive only, and an unusable one is named for linux")
    func doctorOnLinux() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let item = SchemataRuntimeDiagnosis.item(
            required: true, environment: [:], executableURL: dir.appendingPathComponent("mutantkit"), host: .linux
        )
        #expect(item.status == .failure)
        #expect(item.detail.contains("linux: not usable"))
        #expect(!item.detail.contains("iphonesimulator"))
        #expect(SchemataRuntimeDiagnosis.platforms(host: .macOS) == [.macOS, .iOSSimulator])
        #expect(SchemataRuntimeDiagnosis.platforms(host: .linux) == [.linux])

        try Data("!<arch>\n".utf8).write(to: dir.appendingPathComponent(SchemataRuntimeLibraryLocator.libraryFileName))
        let usable = SchemataRuntimeDiagnosis.item(
            required: true, environment: [SchemataRuntimeLibraryLocator.overrideEnvironmentVariable: dir.path],
            executableURL: dir.appendingPathComponent("mutantkit"), host: .linux
        )
        #expect(usable.status == .warning) // an override is never reported as a verified runtime
    }
}
