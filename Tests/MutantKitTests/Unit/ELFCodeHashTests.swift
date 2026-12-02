@testable import AppleBuildAdapters
import Foundation
import MutationModel
@testable import SwiftPMToolchain
import Testing

@Suite("ELF code hash and Linux test-product hash")
struct ELFCodeHashTests {
    private static let root = "/work/sandbox-a1b2"

    private struct Image {
        var buildID: [UInt8] = Array(0 ..< 20)
        var text: [UInt8] = [0x55, 0x48, 0x89, 0xE5, 0xC3]
        var rodata = Array("literal\0\(ELFCodeHashTests.root)/Sources/File.swift\0/etc/hosts\0".utf8)
        var data: [UInt8] = [1, 2, 3, 4]
        var dynsym: [UInt8] = [0, 0, 0, 0, 7, 0, 0, 0]
        var dynstr = Array("\0puts\0\(ELFCodeHashTests.root)/.build/lib\0".utf8)
        var relaPlt: [UInt8] = [9, 9, 9, 9]
        var debug: [UInt8] = [0xAA]
        var modhash: [UInt8] = [0xBB]
        var omitText = false

        func built() -> MinimalELF.Built {
            var sections = [MinimalELF.Section(name: ".note.gnu.build-id", type: 7, bytes: MinimalELF.buildIDNote(buildID))]
            if !omitText { sections.append(MinimalELF.Section(name: ".text", bytes: text)) }
            sections += [
                MinimalELF.Section(name: ".rodata", bytes: rodata),
                MinimalELF.Section(name: ".data", bytes: data),
                MinimalELF.Section(name: ".dynsym", bytes: dynsym),
                MinimalELF.Section(name: ".dynstr", bytes: dynstr),
                MinimalELF.Section(name: ".rela.plt", bytes: relaPlt),
                MinimalELF.Section(name: ".debug_info", bytes: debug),
                MinimalELF.Section(name: ".swift_modhash", bytes: modhash)
            ]
            return MinimalELF.build(sections)
        }

        func hash(root: String = ELFCodeHashTests.root) -> String? {
            let normalizer = WorkspacePathNormalizer(workspaceRoot: URL(fileURLWithPath: root))
            guard let normalizer, let image = try? ELFImage.read(data: built().data, expecting: .linkedImage) else { return nil }
            return try? ELFCodeHash.codeHash(of: image, normalizer: normalizer)
        }
    }

    @Test("Identity, debug and modhash sections do not move the hash; code, data, linkage and constants do")
    func sensitivity() throws {
        let base = try #require(Image().hash())
        #expect(base.hasPrefix("elf-v1:"))

        var other = Image()
        other.buildID = Array(100 ..< 120)
        other.debug = [0xCC, 0xDD]
        other.modhash = [0xEE]
        #expect(other.hash() == base)

        var changed = Image()
        changed.text[1] = 0x49
        #expect(changed.hash() != base)
        changed = Image()
        changed.data[0] = 9
        #expect(changed.hash() != base)
        changed = Image()
        changed.dynsym[4] = 8
        #expect(changed.hash() != base)
        changed = Image()
        changed.relaPlt[0] = 1
        #expect(changed.hash() != base)
        changed = Image()
        changed.rodata = Array("other\0".utf8)
        #expect(changed.hash() != base)
        changed = Image()
        changed.dynstr = Array("\0gets\0".utf8)
        #expect(changed.hash() != base)
    }

    @Test("The build workspace's own root is normalized in constants and RUNPATH, an unrelated absolute path is not")
    func workspaceRootNormalization() throws {
        let a = Image()
        var b = Image()
        b.rodata = Array("literal\0/work/sandbox-c3d4/Sources/File.swift\0/etc/hosts\0".utf8)
        b.dynstr = Array("\0puts\0/work/sandbox-c3d4/.build/lib\0".utf8)
        // Same sources built under another equal-length root hash alike (each against its own root) ...
        #expect(a.hash(root: Self.root) == b.hash(root: "/work/sandbox-c3d4"))
        // ... but the same bytes judged against a root that does not occur in them do not.
        #expect(a.hash(root: Self.root) != b.hash(root: Self.root))

        var foreign = Image()
        foreign.rodata = Array("literal\0\(Self.root)/Sources/File.swift\0/etc/passwd\0".utf8)
        #expect(foreign.hash() != a.hash())
    }

    @Test("A file it cannot fully account for has no hash: no .text, truncated, not ELF, wrong kind, unusable root")
    func refusals() throws {
        var noText = Image()
        noText.omitText = true
        #expect(noText.hash() == nil)

        let bytes = Image().built().bytes
        let directory = TestTemp.root.appendingPathComponent("elfhash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func write(_ name: String, _ content: [UInt8]) throws -> URL {
            let url = directory.appendingPathComponent(name)
            try Data(content).write(to: url)
            return url
        }
        let rootURL = URL(fileURLWithPath: Self.root)
        func refusal(_ url: URL, root: URL = rootURL) -> String? {
            do {
                _ = try ELFCodeHash.codeHash(ofBinaryAt: url, workspaceRoot: root)
                return nil
            } catch {
                return "\(error)"
            }
        }
        #expect(refusal(try write("good.so", bytes)) == nil)
        #expect(refusal(try write("cut.so", Array(bytes.dropLast(40))))?.contains("extends past the end of the file") == true)
        #expect(refusal(try write("text.so", Array("not an elf".utf8))) == "not an ELF file")
        let unreadable = refusal(directory.appendingPathComponent("missing.so"))
        #expect(unreadable?.hasPrefix("could not read the file") == true)
        // The same product must refuse with the same words in every sandbox, so no directory path.
        #expect(unreadable?.contains(directory.path) == false)
        #expect(refusal(directory.appendingPathComponent("good.so"), root: URL(fileURLWithPath: "/"))?
            .contains("is empty, / or relative") == true)
    }

    @Test("A removed optional section changes the hash; a duplicated or compressed allow-listed one gives none")
    func sectionShapeRefusals() throws {
        let normalizer = try #require(WorkspacePathNormalizer(workspaceRoot: URL(fileURLWithPath: Self.root)))
        func hash(_ sections: [MinimalELF.Section]) -> String? {
            let data = MinimalELF.build(sections).data
            guard let image = try? ELFImage.read(data: data, expecting: .linkedImage) else { return nil }
            return try? ELFCodeHash.codeHash(of: image, normalizer: normalizer)
        }
        let note = MinimalELF.Section(name: ".note.gnu.build-id", type: 7, bytes: MinimalELF.buildIDNote(Array(0 ..< 20)))
        let text = MinimalELF.Section(name: ".text", bytes: [0x90, 0xC3])
        let data = MinimalELF.Section(name: ".data", bytes: [1])

        let with = try #require(hash([note, text, data]))
        let without = try #require(hash([note, text]))
        #expect(with != without)

        #expect(hash([note, text, data, MinimalELF.Section(name: ".data", bytes: [2])]) == nil)
        #expect(hash([note, text, MinimalELF.Section(name: ".rodata", flags: 0x802, bytes: [1, 2, 3])]) == nil)
        #expect(hash([note, MinimalELF.Section(name: ".text", flags: 0x806, bytes: [0x90])]) == nil)
    }

    // MARK: Linux test products

    private func productsDirectory(_ body: (URL) throws -> Void) throws {
        let directory = TestTemp.root.appendingPathComponent("elfproducts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory)
    }

    @Test("Every .so/.xctest file in the products directory is hashed by name; directories and other files are ignored")
    func linuxProducts() throws {
        try productsDirectory { directory in
            let rootURL = URL(fileURLWithPath: Self.root)
            try Image().built().data.write(to: directory.appendingPathComponent("AppTests.so"))
            var second = Image()
            second.data = [7]
            try second.built().data.write(to: directory.appendingPathComponent("LibTests.so"))
            let both = try #require(TestProductHasher.linuxHash(productsDirectory: directory, workspaceRoot: rootURL))

            // Unrelated entries change nothing.
            let module = directory.appendingPathComponent("Pkg.swiftmodule")
            try FileManager.default.createDirectory(at: module, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: directory.appendingPathComponent("libPkg.a"))
            try Data("x".utf8).write(to: directory.appendingPathComponent("PkgTests-test-runner"))
            #expect(TestProductHasher.linuxHash(productsDirectory: directory, workspaceRoot: rootURL) == both)

            // A mutation inside any one product changes the combined hash.
            var mutated = Image()
            mutated.text[1] = 0x49
            try mutated.built().data.write(to: directory.appendingPathComponent("AppTests.so"))
            #expect(TestProductHasher.linuxHash(productsDirectory: directory, workspaceRoot: rootURL) != both)

            // And the platform switch routes to it.
            #expect(TestProductHasher.hash(productsDirectory: directory, workspaceRoot: rootURL, platform: .linux)
                == TestProductHasher.linuxHash(productsDirectory: directory, workspaceRoot: rootURL))
        }
    }

    @Test("No product, or one product that cannot be hashed, is no hash at all: never a partial one")
    func linuxProductRefusals() throws {
        try productsDirectory { directory in
            let rootURL = URL(fileURLWithPath: Self.root)
            var empty: [String] = []
            #expect(TestProductHasher.linuxHash(productsDirectory: directory, workspaceRoot: rootURL) { empty.append($0) } == nil)
            #expect(empty.count == 1)
            #expect(empty.first?.hasPrefix("no .xctest or .so build product") == true)
            try Image().built().data.write(to: directory.appendingPathComponent("Good.so"))
            #expect(TestProductHasher.linuxHash(productsDirectory: directory, workspaceRoot: rootURL) != nil)
            try Data("garbage".utf8).write(to: directory.appendingPathComponent("Bad.so"))
            var refusals: [String] = []
            #expect(TestProductHasher.linuxHash(productsDirectory: directory, workspaceRoot: rootURL) { refusals.append($0) } == nil)
            // The refusal names the file and the reason, so an all-infrastructure run says what to look at.
            #expect(refusals.count == 1)
            #expect(refusals.first?.contains("cannot hash build product Bad.so (not an ELF file)") == true)
        }
        var unlisted: [String] = []
        #expect(TestProductHasher.linuxHash(
            productsDirectory: URL(fileURLWithPath: "/nonexistent-products"), workspaceRoot: URL(fileURLWithPath: Self.root)
        ) { unlisted.append($0) } == nil)
        #expect(unlisted == ["cannot list the build products directory nonexistent-products; mutant activation is unproven"])
    }

    @Test("A refused product is reported once per name and reason, however many builds repeat it")
    func refusalLogWritesOnce() {
        final class Lines: @unchecked Sendable {
            let lock = NSLock()
            var all: [String] = []
        }
        let lines = Lines()
        let log = LinuxProductRefusalLog { line in lines.lock.withLock { lines.all.append(line) } }
        log.warnOnce("cannot hash build product A.so (x)")
        log.warnOnce("cannot hash build product A.so (x)")
        log.warnOnce("cannot hash build product B.so (x)")
        #expect(lines.all == ["cannot hash build product A.so (x)", "cannot hash build product B.so (x)"])
    }
}
