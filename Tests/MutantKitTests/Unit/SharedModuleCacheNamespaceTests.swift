import Darwin
import Dispatch
import Foundation
@testable import MutationExecution
import Testing

/// Ownership and lifetime of the shared module cache directories
/// (`SharedModuleCacheNamespace`): every run owns a private directory, never
/// deletes a live one, rolls over instead of deleting, and sweeps only
/// directories whose owner is gone. Each `SharedModuleCacheNamespace()`
/// instance stands in for one run (process): it has its own run token, and
/// the OS lock is per open file description, so two instances in one test
/// process contend exactly as two processes would.
@Suite("SharedModuleCacheNamespace: run-private ownership, rollover, sweep")
struct SharedModuleCacheNamespaceTests {
    private static func makeScratchRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("smc-namespace-scratch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func plant(_ directory: URL, marker: String = "entry") throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(marker)
        try Data("x".utf8).write(to: file)
        return file
    }

    /// Backdates `directory` and everything below it, so it reads as idle.
    private static func age(_ directory: URL, by seconds: TimeInterval = 48 * 3600) throws {
        let old = Date().addingTimeInterval(-seconds)
        let manager = FileManager.default
        for child in (try? manager.contentsOfDirectory(atPath: directory.path)) ?? [] {
            try age(directory.appendingPathComponent(child), by: seconds)
        }
        var times = [timeval(tv_sec: Int(old.timeIntervalSince1970), tv_usec: 0),
                     timeval(tv_sec: Int(old.timeIntervalSince1970), tv_usec: 0)]
        #expect(utimes(directory.path, &times) == 0)
    }

    private static func locksDirectory(_ scratchRoot: URL) -> URL {
        scratchRoot.appendingPathComponent(".mutantkit-module-cache-locks")
    }

    private static func lockFiles(_ scratchRoot: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: locksDirectory(scratchRoot).path)) ?? []).sorted()
    }

    private nonisolated static func waitSynchronously(_ semaphore: DispatchSemaphore) -> Bool {
        semaphore.wait(timeout: .now() + 10) == .success
    }

    private static func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    @Test("Two runs of the same toolchain under one scratch root never share a cache directory")
    func twoRunsGetDistinctDirectories() async throws {
        let scratchRoot = try Self.makeScratchRoot()
        let firstRun = SharedModuleCacheNamespace()
        let secondRun = SharedModuleCacheNamespace()
        let first = try #require(await firstRun.moduleCachePath(scratchRoot: scratchRoot, workingDirectory: scratchRoot))
        let second = try #require(await secondRun.moduleCachePath(scratchRoot: scratchRoot, workingDirectory: scratchRoot))
        #expect(first.path != second.path)
        let fingerprint = await ToolchainCacheFingerprintProbe.shared.fingerprint(workingDirectory: scratchRoot)
        let family = WorkspaceManager.moduleCacheDirectoryName(forFingerprint: fingerprint.digest)
        #expect(first.deletingLastPathComponent().lastPathComponent.hasPrefix(family + "-"))
        #expect(first.lastPathComponent == "g1")
    }

    @Test("A later run's first resolution never deletes a live run's populated cache")
    func liveRunsCacheSurvivesAnotherRunsStart() async throws {
        let scratchRoot = try Self.makeScratchRoot()
        let live = SharedModuleCacheNamespace()
        let livePath = try #require(await live.moduleCachePath(scratchRoot: scratchRoot, workingDirectory: scratchRoot))
        let marker = try Self.plant(livePath, marker: "warmed-by-the-live-run")

        _ = await SharedModuleCacheNamespace().moduleCachePath(scratchRoot: scratchRoot, workingDirectory: scratchRoot)

        #expect(Self.exists(marker), "a live owner's cache must never be swept")
    }

    @Test("Two spellings of one physical scratch root (symlink) resolve to the same owner and directory")
    func symlinkedSpellingsShareOneOwner() async throws {
        let scratchRoot = try Self.makeScratchRoot()
        let alias = scratchRoot.deletingLastPathComponent().appendingPathComponent("smc-alias-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: scratchRoot)
        let namespace = SharedModuleCacheNamespace()
        let direct = try #require(await namespace.moduleCachePath(scratchRoot: scratchRoot, workingDirectory: scratchRoot))
        let viaAlias = try #require(await namespace.moduleCachePath(scratchRoot: alias, workingDirectory: scratchRoot))
        #expect(direct.path == viaAlias.path)
    }

    @Test("Later resolutions in one run return the same path and keep its warmed cache, concurrent callers included")
    func sameRunSharesOnePath() async throws {
        let scratchRoot = try Self.makeScratchRoot()
        let namespace = SharedModuleCacheNamespace()
        let paths = await withTaskGroup(of: URL?.self) { group in
            for _ in 0 ..< 6 {
                group.addTask { await namespace.moduleCachePath(scratchRoot: scratchRoot, workingDirectory: scratchRoot) }
            }
            var all: [URL?] = []
            for await path in group { all.append(path) }
            return all
        }
        #expect(Set(paths.map { $0?.path }).count == 1)
        let path = try #require(paths.first ?? nil)
        let marker = try Self.plant(path)
        _ = await namespace.moduleCachePath(scratchRoot: scratchRoot, workingDirectory: scratchRoot)
        #expect(Self.exists(marker))
    }

    @Test("A directory left by an exited run is swept, with its lock file; legacy un-owned names are swept too")
    func deadOwnersAndLegacyNamesAreSwept() async throws {
        let scratchRoot = try Self.makeScratchRoot()
        let fingerprint = await ToolchainCacheFingerprintProbe.shared.fingerprint(workingDirectory: scratchRoot)
        let family = WorkspaceManager.moduleCacheDirectoryName(forFingerprint: fingerprint.digest)
        let dead = scratchRoot.appendingPathComponent(family + "-deadbeef")
        let deadMarker = try Self.plant(dead.appendingPathComponent("g1"))
        let legacyPlain = try Self.plant(scratchRoot.appendingPathComponent(".module-cache"))
        let legacyFingerprinted = try Self.plant(scratchRoot.appendingPathComponent(".module-cache-0123456789abcdef"))
        try Self.age(scratchRoot.appendingPathComponent(".module-cache"))
        try Self.age(scratchRoot.appendingPathComponent(".module-cache-0123456789abcdef"))
        let unrelated = try Self.plant(scratchRoot.appendingPathComponent("sbx_keep"))

        let sweeper = SharedModuleCacheNamespace()
        _ = await sweeper.moduleCachePath(scratchRoot: scratchRoot, workingDirectory: scratchRoot)
        await sweeper.waitForSweeps()

        #expect(!Self.exists(deadMarker))
        #expect(!Self.exists(legacyPlain))
        #expect(!Self.exists(legacyFingerprinted))
        #expect(Self.exists(unrelated), "only module-cache directories are swept")
        let locks = scratchRoot.appendingPathComponent(".mutantkit-module-cache-locks")
        let remaining = try FileManager.default.contentsOfDirectory(atPath: locks.path)
        #expect(remaining.count == 1, "the swept owner's lock file is removed; only this run's own remains: \(remaining)")
    }

    @Test("A directory whose real owner exited (lock released) is swept by the next run")
    func exitedRunsDirectoryIsSwept() async throws {
        let scratchRoot = try Self.makeScratchRoot()
        var marker: URL?
        do {
            let exited = SharedModuleCacheNamespace()
            let path = try #require(await exited.moduleCachePath(scratchRoot: scratchRoot, workingDirectory: scratchRoot))
            marker = try Self.plant(path)
        }
        let planted = try #require(marker)
        #expect(Self.exists(planted))

        let sweeper = SharedModuleCacheNamespace()
        _ = await sweeper.moduleCachePath(scratchRoot: scratchRoot, workingDirectory: scratchRoot)
        await sweeper.waitForSweeps()

        #expect(!Self.exists(planted), "the exited run's lock was released, so its directory is dead")
    }

    @Test("Once the generations are used up the rest of the run builds without a shared cache")
    func exhaustionStopsSharedCacheUse() async throws {
        let scratchRoot = try Self.makeScratchRoot()
        let namespace = SharedModuleCacheNamespace()
        var path = try #require(await namespace.moduleCachePath(scratchRoot: scratchRoot, workingDirectory: scratchRoot))
        for _ in 1 ..< SharedModuleCacheNamespace.maximumGenerations {
            path = try #require(await namespace.rollover(past: path))
        }
        let older = scratchRoot.appendingPathComponent(path.deletingLastPathComponent().lastPathComponent + "/g3")
        _ = await namespace.rollover(past: path)
        #expect(await namespace.moduleCachePath(scratchRoot: scratchRoot, workingDirectory: scratchRoot) == nil)
        #expect(await namespace.rollover(past: older) == nil, "a build still on an older generation is not sent back to the broken one")
    }

    @Test("Constructing a WorkspaceManager never deletes any module cache directory")
    func workspaceManagerConstructionLeavesCachesAlone() async throws {
        let scratchRoot = try Self.makeScratchRoot()
        let live = SharedModuleCacheNamespace()
        let livePath = try #require(await live.moduleCachePath(scratchRoot: scratchRoot, workingDirectory: scratchRoot))
        let marker = try Self.plant(livePath)
        let legacy = try Self.plant(scratchRoot.appendingPathComponent(".module-cache"))
        let project = scratchRoot.deletingLastPathComponent().appendingPathComponent("smc-project-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)

        _ = try WorkspaceManager(projectRoot: project, scratchRoot: scratchRoot)

        #expect(Self.exists(marker))
        #expect(Self.exists(legacy), "only the cache owner deletes cache directories")
    }

    @Test("A dead owner's directory that cannot be removed does not stop this run from resolving its own cache")
    func failedSweepDoesNotBlockResolution() async throws {
        let scratchRoot = try Self.makeScratchRoot()
        let fingerprint = await ToolchainCacheFingerprintProbe.shared.fingerprint(workingDirectory: scratchRoot)
        let family = WorkspaceManager.moduleCacheDirectoryName(forFingerprint: fingerprint.digest)
        let stuck = scratchRoot.appendingPathComponent(family + "-feedface/g1")
        let stuckMarker = try Self.plant(stuck)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: stuck.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stuck.path) }

        let sweeper = SharedModuleCacheNamespace()
        let path = await sweeper.moduleCachePath(scratchRoot: scratchRoot, workingDirectory: scratchRoot)
        await sweeper.waitForSweeps()

        #expect(path != nil)
        #expect(Self.exists(stuckMarker), "an unremovable leftover stays for the next sweep")
    }

    @Test("rollover moves to the next generation without deleting the failed one, once per failed generation")
    func rolloverNeverDeletes() async throws {
        let scratchRoot = try Self.makeScratchRoot()
        let namespace = SharedModuleCacheNamespace()
        let first = try #require(await namespace.moduleCachePath(scratchRoot: scratchRoot, workingDirectory: scratchRoot))
        let marker = try Self.plant(first, marker: "still-read-by-another-build")

        let second = try #require(await namespace.rollover(past: first))
        let again = try #require(await namespace.rollover(past: first))

        #expect(second.lastPathComponent == "g2")
        #expect(second.deletingLastPathComponent().path == first.deletingLastPathComponent().path)
        #expect(again.path == second.path, "a concurrent failure on the same generation shares one new generation")
        #expect(Self.exists(marker), "the failed generation stays until its owner has exited")
        let current = await namespace.moduleCachePath(scratchRoot: scratchRoot, workingDirectory: scratchRoot)
        #expect(current?.path == second.path)
    }

    @Test("rollover is bounded and refuses paths this run does not own")
    func rolloverIsBounded() async throws {
        let scratchRoot = try Self.makeScratchRoot()
        let namespace = SharedModuleCacheNamespace()
        var path = try #require(await namespace.moduleCachePath(scratchRoot: scratchRoot, workingDirectory: scratchRoot))
        for _ in 1 ..< SharedModuleCacheNamespace.maximumGenerations {
            path = try #require(await namespace.rollover(past: path))
        }
        #expect(await namespace.rollover(past: path) == nil, "no generation left: the caller reports the original failure")
        #expect(await namespace.rollover(past: scratchRoot.appendingPathComponent("elsewhere/g1")) == nil)
    }

    @Test("An orphaned lock file (no cache directory, nobody holds it, old) is collected; a young or held one is not")
    func orphanLockFilesAreCollectedOnlyWhenProvablyUnowned() async throws {
        let scratchRoot = try Self.makeScratchRoot()
        let fingerprint = await ToolchainCacheFingerprintProbe.shared.fingerprint(workingDirectory: scratchRoot)
        let family = WorkspaceManager.moduleCacheDirectoryName(forFingerprint: fingerprint.digest)
        let lockDirectory = Self.locksDirectory(scratchRoot)

        // Orphan 1: a dead run's lock whose directory never existed. Orphan 2: same, but young.
        // Orphan 3: held by a live run that has not created its directory yet.
        func lockFile(for name: String) -> URL {
            RunIsolationLock.lockURL(
                projectRoot: scratchRoot.resolvingSymlinksInPath().standardizedFileURL,
                lockRoot: lockDirectory.resolvingSymlinksInPath().standardizedFileURL,
                destination: "shared-module-cache/" + name
            )
        }
        for name in [family + "-0ld0ld00", family + "-y0ung000"] {
            try RunIsolationLock.acquire(
                projectRoot: scratchRoot, lockRoot: lockDirectory, destination: "shared-module-cache/" + name
            ).release()
        }
        let held = try RunIsolationLock.acquire(
            projectRoot: scratchRoot, lockRoot: lockDirectory, destination: "shared-module-cache/" + family + "-he1d0000"
        )
        defer { held.release() }
        let old = lockFile(for: family + "-0ld0ld00")
        let young = lockFile(for: family + "-y0ung000")
        let heldFile = lockFile(for: family + "-he1d0000")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: old.path)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: heldFile.path)

        let sweeper = SharedModuleCacheNamespace()
        _ = await sweeper.moduleCachePath(scratchRoot: scratchRoot, workingDirectory: scratchRoot)
        await sweeper.waitForSweeps()

        #expect(!Self.exists(old), "an old lock nobody holds and no directory pairs with is collected")
        #expect(Self.exists(young), "a young lock may belong to a run between locking and creating its directory")
        #expect(Self.exists(heldFile), "a lock a live run holds is never removed")
        #expect(Self.lockFiles(scratchRoot).count == 3, "own lock + young + held remain: \(Self.lockFiles(scratchRoot))")
    }

    @Test("A lock file paired with an existing cache directory is never treated as an orphan")
    func pairedLockFilesSurvive() async throws {
        let scratchRoot = try Self.makeScratchRoot()
        let live = SharedModuleCacheNamespace()
        let livePath = try #require(await live.moduleCachePath(scratchRoot: scratchRoot, workingDirectory: scratchRoot))
            .deletingLastPathComponent()
        await live.waitForSweeps()
        let before = Self.lockFiles(scratchRoot)
        try Self.age(Self.locksDirectory(scratchRoot))
        for file in before {
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(-7200)],
                ofItemAtPath: Self.locksDirectory(scratchRoot).appendingPathComponent(file).path
            )
        }

        let other = SharedModuleCacheNamespace()
        _ = await other.moduleCachePath(scratchRoot: scratchRoot, workingDirectory: scratchRoot)
        await other.waitForSweeps()

        #expect(Self.exists(livePath))
        #expect(Set(before).isSubset(of: Set(Self.lockFiles(scratchRoot))), "the live run's lock file stays")
    }

    @Test("Resolving a cache does not wait for the sweep")
    func resolutionDoesNotWaitForTheSweep() async throws {
        let scratchRoot = try Self.makeScratchRoot()
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let namespace = SharedModuleCacheNamespace(sweep: { _, _ in
            started.signal()
            release.wait()
        })

        let path = await namespace.moduleCachePath(scratchRoot: scratchRoot, workingDirectory: scratchRoot)

        #expect(path != nil, "resolution returned while the sweep is still blocked")
        let sweepStarted = await Task.detached { Self.waitSynchronously(started) }.value
        #expect(sweepStarted, "the sweep was started")
        release.signal()
        await namespace.waitForSweeps()
    }

    @Test("Legacy un-owned cache directories are removed only when idle: recent writes, symlinks and unreadable content stay")
    func legacyDirectoriesAreRemovedOnlyWhenIdle() async throws {
        let scratchRoot = try Self.makeScratchRoot()
        let idle = scratchRoot.appendingPathComponent(".module-cache")
        _ = try Self.plant(idle.appendingPathComponent("ABC123"))
        try Self.age(idle)
        // An older binary still building: the directory itself is old, a file deep inside is fresh.
        let busy = scratchRoot.appendingPathComponent(".module-cache-0123456789abcdef")
        _ = try Self.plant(busy.appendingPathComponent("XYZ"))
        try Self.age(busy)
        try Data("fresh".utf8).write(to: busy.appendingPathComponent("XYZ/fresh.pcm"))
        // A symlink under the legacy name must not be followed or deleted through.
        let victim = try Self.plant(scratchRoot.appendingPathComponent("elsewhere"))
        let link = scratchRoot.appendingPathComponent(".module-cache-fedcba9876543210")
        try Self.age(victim.deletingLastPathComponent())
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: victim.deletingLastPathComponent())
        let longAgo = Int(Date().addingTimeInterval(-48 * 3600).timeIntervalSince1970)
        var linkTimes = [timeval(tv_sec: longAgo, tv_usec: 0), timeval(tv_sec: longAgo, tv_usec: 0)]
        #expect(lutimes(link.path, &linkTimes) == 0, "the link itself reads as idle, so only the directory guard protects it")

        let sweeper = SharedModuleCacheNamespace()
        _ = await sweeper.moduleCachePath(scratchRoot: scratchRoot, workingDirectory: scratchRoot)
        await sweeper.waitForSweeps()

        #expect(!Self.exists(idle), "an idle legacy directory is collected")
        #expect(Self.exists(busy.appendingPathComponent("XYZ/fresh.pcm")), "a recently written legacy directory may be in use")
        #expect(Self.exists(victim), "a symlink under a legacy name is never followed")
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) != nil, "and the link itself is left alone")
    }
}
