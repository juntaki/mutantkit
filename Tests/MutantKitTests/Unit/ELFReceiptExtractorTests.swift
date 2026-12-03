@testable import AppleBuildAdapters
import Foundation
import MutationModel
@testable import SwiftPMToolchain
import Testing

/// Vectors for `SchemataImageIdentity`: the build-id bytes a linker wrote and the image identity cut from
/// them. The in-process runtime's ELF branch must produce the same identity from the same note, so its
/// tests read these too.
enum SchemataImageIdentityVectors {
    static let sha1BuildID: [UInt8] = Array(0 ..< 20)
    static let sha1Identity = "000102030405060708090a0b0c0d0e0f"
    static let exactBuildID: [UInt8] = Array(0xA0 ..< 0xB0)
    static let exactIdentity = "a0a1a2a3a4a5a6a7a8a9aaabacadaeaf"
}

@Suite("An ELF test product is identified by the first 16 bytes of its GNU build-id")
struct ELFReceiptExtractorTests {
    private func displayName(_ image: InspectedMachOImage) -> String? {
        image.slices.first.map {
            BuiltArchitectureIdentity(cpuType: $0.architecture.cpuType, cpuSubtype: $0.architecture.cpuSubtype).displayName
        }
    }

    private func withMachine(_ machine: UInt16) -> MinimalELF.Built {
        let note = MinimalELF.buildIDNote(SchemataImageIdentityVectors.sha1BuildID)
        return MinimalELF.build(
            [MinimalELF.Section(name: ".note.gnu.build-id", type: 7, bytes: note)], options: .init(machine: machine)
        )
    }

    private func inspect(_ built: MinimalELF.Built) throws -> InspectedMachOImage {
        try ELFReceiptExtractor.inspectImage(data: Data(built.bytes))
    }

    @Test("The identity is the first 16 bytes of the build-id, for 20-byte and exactly 16-byte ids")
    func identityRule() throws {
        let sha1 = try inspect(MinimalELF.linkedImage(buildID: SchemataImageIdentityVectors.sha1BuildID))
        #expect(sha1.slices.map(\.imageUUID.rawValue) == [SchemataImageIdentityVectors.sha1Identity])
        let exact = try inspect(MinimalELF.linkedImage(buildID: SchemataImageIdentityVectors.exactBuildID))
        #expect(exact.slices.map(\.imageUUID.rawValue) == [SchemataImageIdentityVectors.exactIdentity])
    }

    @Test("A build-id shorter than 16 bytes, or none at all, is refused")
    func failsClosed() {
        #expect(throws: ELFReceiptError.buildIDTooShort(byteCount: 8)) {
            try inspect(MinimalELF.linkedImage(buildID: Array(1 ... 8)))
        }
        #expect(throws: ELFReceiptError.buildIDTooShort(byteCount: 15)) {
            try inspect(MinimalELF.linkedImage(buildID: Array(1 ... 15)))
        }
        #expect(throws: ELFInspectionError.missingBuildID) {
            try inspect(MinimalELF.build([MinimalELF.Section(name: ".text", bytes: [0xC3])]))
        }
    }

    @Test("x86_64 and aarch64 read as the architectures the macOS receipts name; anything else is refused")
    func architecture() throws {
        let x86 = try inspect(MinimalELF.linkedImage())
        #expect(displayName(x86) == "x86_64")
        let arm = withMachine(183)
        let armImage = try inspect(arm)
        #expect(displayName(armImage) == "arm64")
        let riscv = withMachine(243)
        #expect(throws: ELFReceiptError.unsupportedMachine(243)) { try inspect(riscv) }
    }

    @Test("The content hash is the whole file's, so a relink with a new build-id is a different image")
    func contentHashIsWholeFile() throws {
        let one = try inspect(MinimalELF.linkedImage(buildID: Array(0 ..< 20)))
        let two = try inspect(MinimalELF.linkedImage(buildID: Array(1 ... 20)))
        #expect(one.contentHash != two.contentHash)
        #expect(one.slices != two.slices)
    }

    private func products(_ files: [String: [UInt8]]) throws -> URL {
        let directory = TestTemp.root.appendingPathComponent("elf-products-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, bytes) in files { try Data(bytes).write(to: directory.appendingPathComponent(name)) }
        return directory
    }

    @Test("A Linux products directory is discovered: the .xctest is a file, not a bundle")
    func discoversTheTestProductFile() throws {
        let elf = MinimalELF.linkedImage(buildID: SchemataImageIdentityVectors.sha1BuildID).bytes
        let directory = try products(["PkgPackageTests.xctest": elf])
        defer { try? FileManager.default.removeItem(at: directory) }
        let images = try SchemataBuiltImageInspection.inspect(productsDirectory: directory)
        #expect(images.map(\.bundleName) == ["PkgPackageTests"])
        #expect(images.first?.slices.map(\.imageUUID.rawValue) == [SchemataImageIdentityVectors.sha1Identity])
    }

    @Test("Product images are found as <name> and lib<name>.so on Linux, lib<name>.dylib on macOS")
    func productImageNames() throws {
        let elf = MinimalELF.linkedImage(buildID: SchemataImageIdentityVectors.exactBuildID).bytes
        let directory = try products(["tool": elf, "libShared.so": elf])
        defer { try? FileManager.default.removeItem(at: directory) }
        let wanted: [(name: String, kind: SwiftPMDependencyGraph.ProductKind)] = [("tool", .executable), ("Shared", .dynamicLibrary)]
        let linux = try SchemataBuiltImageInspection.inspectProductImages(wanted, in: directory, platform: .linux)
        #expect(Set(linux.keys) == ["tool", "Shared"])
        let mac = try SchemataBuiltImageInspection.inspectProductImages(wanted, in: directory, platform: .macOS)
        #expect(Set(mac.keys) == ["tool"])
    }

    @Test("The host inspector reads an ELF as an ELF and does not hand a Mach-O to the ELF reader")
    func hostInspectorChoosesByMagic() throws {
        let directory = try products(["elf": MinimalELF.linkedImage().bytes, "junk": [0, 1, 2, 3, 4, 5, 6, 7]])
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(try HostImageInspector().inspectImage(at: directory.appendingPathComponent("elf")).slices.count == 1)
        #expect(throws: MachOInspectionError.unrecognizedMagic) {
            try HostImageInspector().inspectImage(at: directory.appendingPathComponent("junk"))
        }
    }
}

@Suite("Linux discovery only treats a bare .xctest file as an image")
struct LinuxImageDiscoveryScopeTests {
    @Test("A stray file named like another bundle kind is skipped, not inspected")
    func strayFilesAreSkipped() throws {
        let directory = TestTemp.root.appendingPathComponent("elf-stray-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data(MinimalELF.linkedImage().bytes).write(to: directory.appendingPathComponent("PkgTests.xctest"))
        try Data("not an image".utf8).write(to: directory.appendingPathComponent("notes.bundle"))
        let images = try SchemataBuiltImageInspection.inspect(productsDirectory: directory)
        #expect(images.map(\.bundleName) == ["PkgTests"])
    }
}
