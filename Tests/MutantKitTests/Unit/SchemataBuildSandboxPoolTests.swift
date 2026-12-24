import Foundation
@testable import MutationExecution
import MutationModel
import SwiftCoreOperators
import SwiftFrontend
import Testing

/// The reusable build sandboxes of a schemata run (`SchemataBuildSandboxPool`): a chunk builds in the sandbox the
/// previous chunk built in, so SwiftPM recompiles only what changed, and every doubt about that sandbox
/// (another key, a failure, a cancel) ends in a cold one.
@Suite("SchemataBuildSandboxPool: reusable build sandboxes")
struct SchemataBuildSandboxPoolTests {
    private static let key = SchemataBuildSandboxPool.Key(
        toolchainHash: .of(Data("toolchain".utf8)), buildArgumentsHash: .of(Data("args".utf8)), inputClosureDigest: "closure"
    )

    private static func tempDir(_ prefix: String) -> URL {
        let url = TestTemp.root.appendingPathComponent("\(prefix)-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func workspaces(files: [String: String] = ["Package.swift": "// manifest", "Sources/A/A.swift": "let a = 1"]) throws -> (
        WorkspaceManager, URL
    ) {
        let project = tempDir("pool-project")
        for (relative, text) in files {
            let url = project.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        return (try WorkspaceManager(projectRoot: project, scratchRoot: tempDir("pool-scratch")), project)
    }

    private static func exists(_ sandbox: Sandbox, _ relative: String) -> Bool {
        FileManager.default.fileExists(atPath: sandbox.workspaceRoot.appendingPathComponent(relative).path)
    }

    private static func write(_ sandbox: Sandbox, _ relative: String, _ text: String = "x") throws {
        let url = sandbox.workspaceRoot.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    @Test("A released slot is leased again for the same key, and its sandbox keeps the build state")
    func sameKeyReusesTheSlotAndItsBuildState() async throws {
        let (workspaces, _) = try Self.workspaces()
        let pool = SchemataBuildSandboxPool(namePrefix: "slot")
        let first = try await pool.lease(key: Self.key, workspaces: workspaces)
        #expect(!first.isWarm)
        let sandbox = try await workspaces.createSandbox(id: first.id)
        try Self.write(sandbox, ".build/debug/product.a")
        await pool.recordBuildState(first, try await workspaces.recordBuildState(in: sandbox))
        await pool.release(first, workspaces: workspaces)

        let second = try await pool.lease(key: Self.key, workspaces: workspaces)
        #expect(second.isWarm)
        #expect(second.id == first.id)
        let again = try await workspaces.createSandbox(id: second.id)
        #expect(again.workspaceRoot == sandbox.workspaceRoot)
        #expect(Self.exists(again, ".build/debug/product.a"))
        await pool.drain(workspaces: workspaces)
    }

    @Test("A slot whose build state was never recorded is not reused: nothing says what a test may have left")
    func unrecordedSlotStartsCold() async throws {
        let (workspaces, _) = try Self.workspaces()
        let pool = SchemataBuildSandboxPool(namePrefix: "slot")
        let first = try await pool.lease(key: Self.key, workspaces: workspaces)
        let sandbox = try await workspaces.createSandbox(id: first.id)
        try Self.write(sandbox, ".build/debug/product.a")
        await pool.release(first, workspaces: workspaces)

        let second = try await pool.lease(key: Self.key, workspaces: workspaces)
        #expect(!second.isWarm)
        #expect(!FileManager.default.fileExists(atPath: sandbox.containerRoot.path))
        await pool.drain(workspaces: workspaces)
    }

    @Test("A warm lease carries the build state recorded after the previous chunk's build")
    func warmLeaseCarriesTheRecordedBuildState() async throws {
        let (workspaces, _) = try Self.workspaces()
        let pool = SchemataBuildSandboxPool(namePrefix: "slot")
        let first = try await pool.lease(key: Self.key, workspaces: workspaces)
        await pool.recordBuildState(first, [".build", ".build/a"])
        await pool.release(first, workspaces: workspaces)
        let second = try await pool.lease(key: Self.key, workspaces: workspaces)
        #expect(second.isWarm && second.recordedBuildState == [".build", ".build/a"])
        await pool.drain(workspaces: workspaces)
    }

    @Test("A slot is never leased twice at once: a lease is exclusive until released")
    func aLeaseIsExclusive() async throws {
        let (workspaces, _) = try Self.workspaces()
        let pool = SchemataBuildSandboxPool(namePrefix: "slot")
        let one = try await pool.lease(key: Self.key, workspaces: workspaces)
        let two = try await pool.lease(key: Self.key, workspaces: workspaces)
        #expect(one.id != two.id)
        #expect(!two.isWarm)
        await pool.recordBuildState(one, [])
        await pool.release(one, workspaces: workspaces)
        let three = try await pool.lease(key: Self.key, workspaces: workspaces)
        #expect(three.id == one.id && three.isWarm)
        await pool.release(two, workspaces: workspaces)
        await pool.release(three, workspaces: workspaces)
        await pool.drain(workspaces: workspaces)
    }

    @Test("Leases taken concurrently never share a slot")
    func concurrentLeasesGetDistinctSlots() async throws {
        let (workspaces, _) = try Self.workspaces()
        let pool = SchemataBuildSandboxPool(namePrefix: "slot")
        let ids = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0 ..< 8 { group.addTask { try await pool.lease(key: Self.key, workspaces: workspaces).id } }
            var all: [String] = []
            for try await id in group { all.append(id) }
            return all
        }
        #expect(Set(ids).count == 8)
        await pool.drain(workspaces: workspaces)
    }

    @Test("Another key never reuses a slot: the idle sandbox is destroyed and the lease is cold")
    func otherKeyStartsCold() async throws {
        let (workspaces, _) = try Self.workspaces()
        let pool = SchemataBuildSandboxPool(namePrefix: "slot")
        let first = try await pool.lease(key: Self.key, workspaces: workspaces)
        let sandbox = try await workspaces.createSandbox(id: first.id)
        try Self.write(sandbox, ".build/debug/product.a")
        await pool.release(first, workspaces: workspaces)

        let key = Self.key
        let otherHash = SHA256Digest.of(Data("other".utf8))
        for other in [
            SchemataBuildSandboxPool.Key(
                toolchainHash: otherHash, buildArgumentsHash: key.buildArgumentsHash, inputClosureDigest: key.inputClosureDigest
            ),
            SchemataBuildSandboxPool.Key(
                toolchainHash: key.toolchainHash, buildArgumentsHash: otherHash, inputClosureDigest: key.inputClosureDigest
            ),
            SchemataBuildSandboxPool.Key(
                toolchainHash: key.toolchainHash, buildArgumentsHash: key.buildArgumentsHash, inputClosureDigest: "changed"
            )
        ] {
            let lease = try await pool.lease(key: other, workspaces: workspaces)
            #expect(!lease.isWarm)
            #expect(lease.id != first.id)
            #expect(!FileManager.default.fileExists(atPath: sandbox.containerRoot.path))
            #expect(await pool.slotIDs() == [lease.id])
            await pool.release(lease, workspaces: workspaces)
            // The next key must not meet this one's slot either.
            await pool.drain(workspaces: workspaces)
        }
    }

    @Test("A tainted slot is destroyed on release, so the next lease starts cold")
    func taintedSlotIsDestroyed() async throws {
        let (workspaces, _) = try Self.workspaces()
        let pool = SchemataBuildSandboxPool(namePrefix: "slot")
        let first = try await pool.lease(key: Self.key, workspaces: workspaces)
        let sandbox = try await workspaces.createSandbox(id: first.id)
        try Self.write(sandbox, ".build/debug/product.a")
        await pool.taint(first)
        await pool.release(first, workspaces: workspaces)
        #expect(!FileManager.default.fileExists(atPath: sandbox.containerRoot.path))
        #expect(await pool.slotIDs().isEmpty)
        let second = try await pool.lease(key: Self.key, workspaces: workspaces)
        #expect(!second.isWarm)
        await pool.drain(workspaces: workspaces)
    }

    @Test("A cold lease empties a directory a killed run left under the slot's name")
    func coldLeaseDiscardsLeftovers() async throws {
        let (workspaces, _) = try Self.workspaces()
        let leftover = try await workspaces.createSandbox(id: "slot-build0")
        try Self.write(leftover, ".build/debug/product.a")
        let pool = SchemataBuildSandboxPool(namePrefix: "slot")
        let lease = try await pool.lease(key: Self.key, workspaces: workspaces)
        #expect(lease.id == "slot-build0" && !lease.isWarm)
        let fresh = try await workspaces.createSandbox(id: lease.id)
        #expect(!Self.exists(fresh, ".build/debug/product.a"))
        await pool.drain(workspaces: workspaces)
    }

    @Test("Draining destroys every slot")
    func drainDestroysEverySlot() async throws {
        let (workspaces, _) = try Self.workspaces()
        let pool = SchemataBuildSandboxPool(namePrefix: "slot")
        let lease = try await pool.lease(key: Self.key, workspaces: workspaces)
        let sandbox = try await workspaces.createSandbox(id: lease.id)
        await pool.release(lease, workspaces: workspaces)
        await pool.drain(workspaces: workspaces)
        #expect(!FileManager.default.fileExists(atPath: sandbox.containerRoot.path))
        #expect(await pool.slotIDs().isEmpty)
    }

    // MARK: - Stale state

    @Test("Reusing a slot removes what the previous chunk left outside the build directory and restores what it changed")
    func reuseRemovesStaleFilesAndRestoresSources() async throws {
        let (workspaces, _) = try Self.workspaces(files: [
            "Package.swift": "// manifest", "Sources/A/A.swift": "let a = 1", "Sources/A/B.swift": "let b = 2"
        ])
        let first = try await workspaces.createSandbox(id: "slot")
        try Self.write(first, ".build/debug/product.a")
        // What an earlier chunk's build and tests could leave: a renamed source, a new one, a rewritten one, a stray file.
        try FileManager.default.moveItem(
            at: first.workspaceRoot.appendingPathComponent("Sources/A/B.swift"),
            to: first.workspaceRoot.appendingPathComponent("Sources/A/Renamed.swift")
        )
        try Self.write(first, "Sources/A/Extra.swift")
        try Self.write(first, "Sources/A/A.swift", "let a = 99")
        try Self.write(first, "Tests/Fixture.txt")

        let second = try await workspaces.createSandbox(id: "slot")
        #expect(second.workspaceRoot == first.workspaceRoot)
        #expect(!Self.exists(second, "Sources/A/Renamed.swift"))
        #expect(!Self.exists(second, "Sources/A/Extra.swift"))
        #expect(!Self.exists(second, "Tests/Fixture.txt"))
        #expect(Self.exists(second, "Sources/A/B.swift"))
        #expect(try String(contentsOf: second.workspaceRoot.appendingPathComponent("Sources/A/A.swift"), encoding: .utf8) == "let a = 1")
        // The build directory is what survives.
        #expect(Self.exists(second, ".build/debug/product.a"))
    }

    /// A copy that took the time it was made could share its second with the mutated version an incremental build
    /// recorded, and the Swift driver on Linux compares whole seconds: the build would keep the mutated object.
    @Test("A source restored into a reused sandbox keeps the project's modification time, not the copy's")
    func restoredSourceKeepsTheProjectModificationTime() async throws {
        let (workspaces, project) = try Self.workspaces()
        let original = Date(timeIntervalSince1970: 1_600_000_000)
        try FileManager.default.setAttributes(
            [.modificationDate: original], ofItemAtPath: project.appendingPathComponent("Sources/A/A.swift").path
        )
        let first = try await workspaces.createSandbox(id: "slot")
        try Self.write(first, "Sources/A/A.swift", "let a = 99")
        try await workspaces.restoreFile(relativePath: "Sources/A/A.swift", in: first)
        let second = try await workspaces.createSandbox(id: "slot")
        try Self.write(second, "Sources/A/A.swift", "let a = 98")
        let reused = try await workspaces.createSandbox(id: "slot")

        for sandbox in [first, reused] {
            let attributes = try FileManager.default.attributesOfItem(
                atPath: sandbox.workspaceRoot.appendingPathComponent("Sources/A/A.swift").path
            )
            let modified = try #require(attributes[.modificationDate] as? Date)
            #expect(modified.timeIntervalSince1970.rounded(.down) == original.timeIntervalSince1970)
        }
    }

    @Test("Reuse for another build removes the test output a run left (logs, result bundles) but keeps build state")
    func reuseDiscardsTestOutputButKeepsBuildState() async throws {
        let (workspaces, _) = try Self.workspaces()
        let first = try await workspaces.createSandbox(id: "slot")
        let output = ["logs/run.log", "output.log", "Sources/A/trace.log", "Sources/A/logs/x", "Result.xcresult/info"]
        let buildState = [".build/debug/product.a", "DerivedData/Products/p", "Build/b", ".mutantkit/DerivedData/d"]
        for file in output + buildState { try Self.write(first, file) }

        let plain = try await workspaces.createSandbox(id: "slot")
        // Refreshing alone keeps excluded names (they are how a reused sandbox keeps its build state).
        #expect((output + buildState).allSatisfy { Self.exists(plain, $0) })

        let reused = try await workspaces.createSandbox(id: "slot")
        try await workspaces.discardRunResidue(in: reused)
        for file in output { #expect(!Self.exists(reused, file), "\(file) must be gone") }
        for file in buildState { #expect(Self.exists(reused, file), "\(file) must stay") }
        #expect(Self.exists(reused, "Package.swift") && Self.exists(reused, "Sources/A/A.swift"))
    }

    @Test("Reuse removes what a test wrote into the build state after the build, and keeps what the build wrote")
    func reusePrunesBuildStateWrittenAfterTheBuild() async throws {
        let (workspaces, _) = try Self.workspaces()
        let first = try await workspaces.createSandbox(id: "slot")
        let built = [".build/debug/product.a", ".build/debug/Module.build/m.o", "DerivedData/Products/p", ".mutantkit/DerivedData/d"]
        for file in built { try Self.write(first, file) }
        let recorded = try await workspaces.recordBuildState(in: first)

        // A test run inside the slot writes next to and under the build output.
        let residue = [
            ".build/debug/Bundle.resources/cache.bin", ".build/test-cache/x", "DerivedData/Products/p-cache", ".mutantkit/DerivedData/e"
        ]
        for file in residue { try Self.write(first, file) }

        let reused = try await workspaces.createSandbox(id: "slot")
        try await workspaces.pruneBuildState(in: reused, keeping: recorded)
        for file in residue { #expect(!Self.exists(reused, file), "\(file) must be gone") }
        for file in built { #expect(Self.exists(reused, file), "\(file) must stay") }
        #expect(!Self.exists(reused, ".build/test-cache"), "a directory a test created goes with its contents")
    }

    // MARK: - Input identity

    @Test("The input closure digest follows the package manifest and resolved pins")
    func inputClosureDigestFollowsTheManifest() async throws {
        let files = ["Package.swift": "// manifest", "Package.resolved": "{}", "Sources/A/A.swift": "let a = 1"]
        let (one, project) = try Self.workspaces(files: files)
        let (same, _) = try Self.workspaces(files: files)
        #expect(try await one.inputClosureDigest() == same.inputClosureDigest())
        for changed in ["Package.swift", "Package.resolved"] {
            var edited = files
            edited[changed] = "changed"
            let (other, _) = try Self.workspaces(files: edited)
            #expect(try await other.inputClosureDigest() != one.inputClosureDigest())
        }
        _ = project
    }
}
