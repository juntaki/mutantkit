@testable import AppleBuildAdapters
import Foundation
import MutationModel
import Testing

/// `TestProductHasher` decides *which files* activation evidence gets computed
/// from — a decision `MachOCodeHashTests` never touches, since it only hashes
/// bytes it's handed directly.
///
/// Found missing by running MutantKit against an actual Xcode-project iOS
/// app: Xcode's "Debug Dylib" build acceleration — on by
/// default for Debug/simulator builds on recent toolchains — moves an app or
/// framework target's own compiled code out of its host executable and into a
/// loose `<Target>.debug.dylib` sitting directly inside the `.app`, leaving a
/// near-empty stub behind that loads it at runtime. `bundleExtensions` had no
/// entry for a loose file, so every one of six mutants — across four files in
/// two different targets — hashed only the unchanging stub and reported
/// `mutationNotActivated`, and the run produced no score at all.
@Suite("Test product hasher")
struct TestProductHasherTests {
    @Test("A loose debug dylib inside a .app changes the product hash")
    func looseDylibChangesProductHash() throws {
        let stub = try fixtureBinary()
        var mutatedDylib = stub.data
        // Inside this fixture's own `__TEXT,__text` (computed from its real
        // layout, not a hardcoded magic offset), which is allow-listed — a
        // flip outside any allow-listed section would leave the code hash,
        // and this test, unchanged.
        mutatedDylib[stub.textOffset + 2] ^= 0xFF

        let baselineRoot = try makeProductsDirectory(appExecutable: stub.data, debugDylib: stub.data)
        let mutantRoot = try makeProductsDirectory(appExecutable: stub.data, debugDylib: mutatedDylib)

        let baselineHash = try #require(TestProductHasher.hash(productsDirectory: baselineRoot, workspaceRoot: machOTestWorkspace))
        let mutantHash = try #require(TestProductHasher.hash(productsDirectory: mutantRoot, workspaceRoot: machOTestWorkspace))

        #expect(baselineHash != mutantHash)
    }

    @Test("Two products with an identical debug dylib hash the same")
    func identicalLooseDylibsHashTheSame() throws {
        let stub = try fixtureBinary().data

        let first = try makeProductsDirectory(appExecutable: stub, debugDylib: stub)
        let second = try makeProductsDirectory(appExecutable: stub, debugDylib: stub)

        let firstHash = try #require(TestProductHasher.hash(productsDirectory: first, workspaceRoot: machOTestWorkspace))
        let secondHash = try #require(TestProductHasher.hash(productsDirectory: second, workspaceRoot: machOTestWorkspace))

        #expect(firstHash == secondHash)
    }

    @Test("A .app with no debug dylib still hashes its own executable")
    func appWithoutDylibStillHashes() throws {
        let stub = try fixtureBinary().data
        let root = try makeProductsDirectory(appExecutable: stub, debugDylib: nil)

        #expect(TestProductHasher.hash(productsDirectory: root, workspaceRoot: machOTestWorkspace) != nil)
    }

    @Test("No test bundle anywhere yields nil, not a crash")
    func emptyDirectoryYieldsNil() throws {
        let root = try makeTempDirectory()
        #expect(TestProductHasher.hash(productsDirectory: root, workspaceRoot: machOTestWorkspace) == nil)
    }

    // MARK: - Complete inventory or nothing

    @Test("An unhashable image beside a readable one refuses the whole hash")
    func unhashableImageRefuses() throws {
        let root = try products(["Tests.xctest/Tests": fixtureBinary().data, "Lib.framework/Lib": Data("not Mach-O".utf8)])
        #expect(hash(root) == nil)
    }

    @Test("A bundle whose declared executable is gone refuses the whole hash")
    func disappearedImageRefuses() throws {
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Lib"], format: .xml, options: 0)
        let root = try products(["Tests.xctest/Tests": fixtureBinary().data, "Lib.framework/Info.plist": plist])
        #expect(hash(root) == nil)
    }

    @Test("A framework found only nested inside an app is hashed")
    func nestedFrameworkIsHashed() throws {
        let stub = try fixtureBinary()
        var changed = stub.data
        changed[stub.textOffset + 2] ^= 0xFF
        let path = "App.app/Frameworks/Lib.framework/Lib"
        let baseline = try products(["App.app/App": stub.data, path: stub.data])
        let mutant = try products(["App.app/App": stub.data, path: changed])
        #expect(try #require(hash(baseline)) != #require(hash(mutant)))
    }

    @Test("A loose dylib in the products directory is hashed")
    func topLevelDylibIsHashed() throws {
        let stub = try fixtureBinary()
        var changed = stub.data
        changed[stub.textOffset + 2] ^= 0xFF
        let baseline = try products(["Tests.xctest/Tests": stub.data, "libLib.dylib": stub.data])
        let mutant = try products(["Tests.xctest/Tests": stub.data, "libLib.dylib": changed])
        #expect(try #require(hash(baseline)) != #require(hash(mutant)))
    }

    @Test("Images with the same file name keep their own identities")
    func duplicateBasenamesStayDistinct() throws {
        let stub = try fixtureBinary()
        var changed = stub.data
        changed[stub.textOffset + 2] ^= 0xFF
        let first = try products(["A.app/Lib.dylib": stub.data, "B.app/Lib.dylib": changed, "A.app/A": stub.data, "B.app/B": stub.data])
        let swapped = try products(["A.app/Lib.dylib": changed, "B.app/Lib.dylib": stub.data, "A.app/A": stub.data, "B.app/B": stub.data])
        #expect(try #require(hash(first)) != #require(hash(swapped)))
    }

    @Test("Resource-only bundles and static archives do not take part")
    func nonImagesDoNotTakePart() throws {
        let stub = try fixtureBinary().data
        let plain = try products(["Tests.xctest/Tests": stub])
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleName": "Res"], format: .xml, options: 0)
        // fat_header + one fat_arch_64 whose slice, at offset 40, is an archive.
        let fat64Archive = Data([0xCA, 0xFE, 0xBA, 0xBF, 0, 0, 0, 1]) + Data(count: 15) + Data([40])
            + Data(count: 16) + Data("!<arch>\n".utf8)
        let extra = try products([
            "Fat.framework/Fat": fat64Archive,
            "Tests.xctest/Tests": stub,
            "Flat.bundle/data.json": Data("{}".utf8),
            "Res.bundle/Contents/Info.plist": plist,
            "Static.framework/Static": Data("!<arch>\nmember".utf8)
        ])
        #expect(try #require(hash(plain)) == #require(hash(extra)))
    }

    @Test("A versioned framework's symlinks count its image once; a link out of the products refuses")
    func symlinks() throws {
        let stub = try fixtureBinary().data
        let manager = FileManager.default
        let plain = try products(["Lib.framework/Versions/A/Lib": stub])
        let linked = try products(["Lib.framework/Versions/A/Lib": stub])
        let framework = linked.appendingPathComponent("Lib.framework")
        try manager.createSymbolicLink(atPath: framework.appendingPathComponent("Versions/Current").path, withDestinationPath: "A")
        try manager.createSymbolicLink(
            atPath: framework.appendingPathComponent("Lib").path, withDestinationPath: "Versions/Current/Lib"
        )
        #expect(try #require(hash(plain)) == #require(hash(linked)))

        try manager.createSymbolicLink(
            at: linked.appendingPathComponent("out.dylib"),
            withDestinationURL: plain.appendingPathComponent("Lib.framework/Versions/A/Lib")
        )
        #expect(hash(linked) == nil)
    }

    // MARK: - Helpers

    private func hash(_ root: URL) -> (some Equatable)? {
        TestProductHasher.hash(productsDirectory: root, workspaceRoot: machOTestWorkspace)
    }

    private func products(_ files: [String: Data]) throws -> URL {
        let root = try makeTempDirectory()
        for (path, data) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        return root
    }

    /// A generic real Mach-O to use as a stand-in app executable/debug
    /// dylib — `MinimalMachO` (`Tests/MutantKitTests/Support/MinimalMachO.swift`)
    /// replaced a checked-in binary fixture here, the same rationale
    /// `MachOCodeHashTests` gives for its own use of it.
    private func fixtureBinary() throws -> MinimalMachO.Built {
        try MinimalMachO.build(stubBoundToSymbolIndex: 0)
    }

    private func makeTempDirectory() throws -> URL {
        let root = TestTemp.root
            .appendingPathComponent("mutantkit-test-product-hasher-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    /// A products directory with one `.app` bundle — `App.app/App` as the
    /// host executable and, when supplied, a loose `App.app/App.debug.dylib`
    /// beside it. Exactly the shape Xcode's Debug Dylib build produces.
    private func makeProductsDirectory(appExecutable: Data, debugDylib: Data?) throws -> URL {
        let root = try makeTempDirectory()
        let app = root.appendingPathComponent("App.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try appExecutable.write(to: app.appendingPathComponent("App"))
        if let debugDylib {
            try debugDylib.write(to: app.appendingPathComponent("App.debug.dylib"))
        }
        return root
    }
}
