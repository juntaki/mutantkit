#if os(Linux)
    @testable import AppleBuildAdapters
    import Foundation
    import Glibc
    @testable import MutationExecution
    import Testing

    /// Linux entry lanes: the whole-workspace reflink clone behind `cloneSandbox`, the POSIX-ACL check of the
    /// read-only workspace lock, and the per-attempt cgroup that keeps a kill inside its own lane.
    ///
    /// The clone tests need a reflink volume (XFS, btrfs): `MUTANTKIT_TEST_REFLINK_ROOT` names a writable directory on
    /// one. Without it they are skipped, and the no-reflink test covers the volume the tests do run on.
    @Suite("Linux entry lanes", .serialized, .subprocessExclusive)
    struct LinuxEntryLanesTests {
        private static let reflinkRoot: URL? = ProcessInfo.processInfo.environment["MUTANTKIT_TEST_REFLINK_ROOT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        private static let hasReflinkRoot = reflinkRoot != nil

        private static func makeDir(under base: URL, _ prefix: String) throws -> URL {
            let url = base.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }

        private static func write(_ path: URL, _ text: String, mode: mode_t = 0o644) throws {
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: path)
            chmod(path.path, mode)
        }

        private static func info(_ path: String) -> stat {
            var info = stat()
            #expect(lstat(path, &info) == 0, "\(path) exists")
            return info
        }

        /// A built-looking workspace: sources, build state with a big-ish file, an executable, an empty file, a link.
        private static func populate(_ root: URL) throws {
            try write(root.appendingPathComponent("Package.swift"), "// package")
            try write(root.appendingPathComponent("Sources/App/main.swift"), "print(1)\n")
            try write(root.appendingPathComponent(".build/debug/App.xctest"), String(repeating: "x", count: 300_000), mode: 0o755)
            try write(root.appendingPathComponent(".build/empty"), "")
            try write(root.appendingPathComponent(".build/ro/file"), "locked", mode: 0o444)
            chmod(root.appendingPathComponent(".build/ro").path, 0o555)
            try FileManager.default.createSymbolicLink(
                atPath: root.appendingPathComponent(".build/debug/current").path, withDestinationPath: "App.xctest"
            )
            // Stable, old timestamps: a clone must keep them (llbuild compares them).
            var times = [timespec(tv_sec: 1_600_000_000, tv_nsec: 123_000_000), timespec(tv_sec: 1_600_000_100, tv_nsec: 456_000_000)]
            _ = utimensat(AT_FDCWD, root.appendingPathComponent("Sources/App/main.swift").path, &times, 0)
        }

        // MARK: - Clone

        @Test(
            "a reflink clone reproduces the tree (content, modes, links, timestamps) and shares nothing afterwards",
            .enabled(if: Self.hasReflinkRoot)
        )
        func cloneReproducesTreeAndIsIndependent() throws {
            let base = try Self.makeDir(under: #require(Self.reflinkRoot), "clone")
            defer { _ = Self.chmodTree(base); try? FileManager.default.removeItem(at: base) }
            let source = base.appendingPathComponent("src")
            try Self.populate(source)
            let copy = base.appendingPathComponent("copy")

            #expect(WorkspaceTreeClone.clone(source, to: copy))

            let relatives = [
                "Package.swift", "Sources/App/main.swift", ".build/debug/App.xctest", ".build/empty", ".build/ro/file",
                ".build/ro", ".build", ""
            ]
            for relative in relatives {
                let a = Self.info(source.appendingPathComponent(relative).path)
                let b = Self.info(copy.appendingPathComponent(relative).path)
                #expect(a.st_mode == b.st_mode, "mode of \(relative)")
                if a.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) { #expect(a.st_size == b.st_size) }
                #expect(a.st_mtim.tv_sec == b.st_mtim.tv_sec && a.st_mtim.tv_nsec == b.st_mtim.tv_nsec, "mtime of \(relative)")
            }
            let link = copy.appendingPathComponent(".build/debug/current").path
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link) == "App.xctest")
            let product = ".build/debug/App.xctest"
            #expect(
                try Data(contentsOf: copy.appendingPathComponent(product)) == Data(contentsOf: source.appendingPathComponent(product))
            )

            // Writing the clone never reaches the original, and the other way round.
            try Self.write(copy.appendingPathComponent("Sources/App/main.swift"), "print(2)\n")
            #expect(try String(contentsOf: source.appendingPathComponent("Sources/App/main.swift"), encoding: .utf8) == "print(1)\n")
            try Self.write(source.appendingPathComponent("Package.swift"), "// changed")
            #expect(try String(contentsOf: copy.appendingPathComponent("Package.swift"), encoding: .utf8) == "// package")
        }

        @Test(
            "cloneSandbox clones a built sandbox's container under its own id, and replaces an existing one",
            .enabled(if: Self.hasReflinkRoot)
        )
        func cloneSandboxOnReflinkVolume() async throws {
            let base = try Self.makeDir(under: #require(Self.reflinkRoot), "sandbox")
            defer { _ = Self.chmodTree(base); try? FileManager.default.removeItem(at: base) }
            let project = try Self.makeDir(under: base, "project")
            try Self.write(project.appendingPathComponent("Package.swift"), "// package")
            let scratch = try Self.makeDir(under: base, "scratch")
            let workspaces = try WorkspaceManager(projectRoot: project, scratchRoot: scratch)
            #expect(await workspaces.supportsTreeClone())

            let built = try await workspaces.createSandbox(id: "chunk")
            try Self.write(built.containerRoot.appendingPathComponent(".build/state"), "built")

            let lane = try await workspaces.cloneSandbox(built, id: "chunk#lane0")
            #expect(lane.containerRoot != built.containerRoot)
            #expect(try String(contentsOf: lane.containerRoot.appendingPathComponent(".build/state"), encoding: .utf8) == "built")

            try Self.write(lane.containerRoot.appendingPathComponent(".build/state"), "dirty")
            #expect(try String(contentsOf: built.containerRoot.appendingPathComponent(".build/state"), encoding: .utf8) == "built")

            let again = try await workspaces.cloneSandbox(built, id: "chunk#lane0")
            #expect(again.containerRoot == lane.containerRoot)
            #expect(try String(contentsOf: again.containerRoot.appendingPathComponent(".build/state"), encoding: .utf8) == "built")
        }

        @Test(
            "a clone that fails part way leaves no container behind, even with a read-only directory already cloned",
            .enabled(if: Self.hasReflinkRoot)
        )
        func failedCloneIsRemoved() async throws {
            let base = try Self.makeDir(under: #require(Self.reflinkRoot), "failed")
            defer { _ = Self.chmodTree(base); try? FileManager.default.removeItem(at: base) }
            let project = try Self.makeDir(under: base, "project")
            try Self.write(project.appendingPathComponent("Package.swift"), "// package")
            let scratch = try Self.makeDir(under: base, "scratch")
            let workspaces = try WorkspaceManager(projectRoot: project, scratchRoot: scratch)
            #expect(await workspaces.supportsTreeClone(), "the probe passes, so the failure below is the clone's own")
            let built = try await workspaces.createSandbox(id: "chunk")
            // Walked in name order: the read-only directory is finished before the FIFO, which cannot be cloned.
            try Self.write(built.containerRoot.appendingPathComponent("a-readonly/file"), "x", mode: 0o444)
            chmod(built.containerRoot.appendingPathComponent("a-readonly").path, 0o555)
            #expect(mkfifo(built.containerRoot.appendingPathComponent("z-fifo").path, 0o600) == 0)
            let containersBefore = Self.containers(in: scratch)

            do {
                _ = try await workspaces.cloneSandbox(built, id: "chunk#lane0")
                Issue.record("a tree holding a FIFO cannot be cloned")
            } catch let WorkspaceError.unwritable(path, _) {
                #expect(path.contains("sbx_"))
            }

            #expect(Self.containers(in: scratch) == containersBefore, "the half-built clone was removed")
            Self.chmodTree(built.containerRoot)
        }

        /// /dev/shm is tmpfs, which has no reflink; a host without a writable one has nothing to prove here.
        private static let shmWritable = FileManager.default.isWritableFile(atPath: "/dev/shm")

        @Test(
            "a volume that cannot reflink reports no tree clone and cloneSandbox substitutes no copy",
            .enabled(if: Self.shmWritable)
        )
        func noReflinkMeansNoClone() async throws {
            let shm = URL(fileURLWithPath: "/dev/shm", isDirectory: true)
            let base = try Self.makeDir(under: shm, "noreflink")
            defer { try? FileManager.default.removeItem(at: base) }
            let project = try Self.makeDir(under: base, "project")
            try Self.write(project.appendingPathComponent("Package.swift"), "// package")
            let scratch = try Self.makeDir(under: base, "scratch")
            let workspaces = try WorkspaceManager(projectRoot: project, scratchRoot: scratch)
            #expect(await workspaces.supportsTreeClone() == false)

            let built = try await workspaces.createSandbox(id: "chunk")
            let containersBefore = Self.containers(in: scratch)
            await #expect(throws: WorkspaceError.self) { _ = try await workspaces.cloneSandbox(built, id: "chunk#lane0") }
            let containersAfter = Self.containers(in: scratch)
            #expect(containersAfter.sorted() == containersBefore.sorted(), "no container, and so no copy, appeared")
        }

        // MARK: - POSIX ACL check of the lock

        /// Stores a POSIX ACL with a named-user entry (`nobody`) straight into its xattr, so no `setfacl` is needed.
        /// `xattr` is `system.posix_acl_access` or `system.posix_acl_default`.
        private static func setACL(_ xattr: String, permissions: Int, on path: URL) throws -> Bool {
            let script = """
            import os, struct, sys
            perm = int(sys.argv[3])
            def entry(tag, p, ident=0xFFFFFFFF): return struct.pack('<HHI', tag, p, ident)
            blob = struct.pack('<I', 2) + entry(1, perm) + entry(2, perm, 65534) + entry(4, 4) + entry(0x10, perm) + entry(0x20, 4)
            os.setxattr(sys.argv[1], sys.argv[2], blob)
            """
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-I", "-c", script, path.path, xattr, String(permissions)]
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return false }
            process.waitUntilExit()
            return process.terminationStatus == 0
        }

        @Test(
            "the coverage slot clone reproduces the build directory on a reflink volume",
            .enabled(if: Self.hasReflinkRoot)
        )
        func coverageSlotCloneOnReflinkVolume() throws {
            let base = try Self.makeDir(under: #require(Self.reflinkRoot), "slot")
            defer { _ = Self.chmodTree(base); try? FileManager.default.removeItem(at: base) }
            let source = base.appendingPathComponent(".build")
            try Self.write(source.appendingPathComponent("debug/App.xctest"), String(repeating: "x", count: 100_000), mode: 0o755)
            let slot = base.appendingPathComponent(".build-coverage-slot-1")

            #expect(SwiftPackageMacOSAdapter.cloneDirectory(source, to: slot))

            #expect(
                try Data(contentsOf: slot.appendingPathComponent("debug/App.xctest"))
                    == Data(contentsOf: source.appendingPathComponent("debug/App.xctest"))
            )
            try Self.write(slot.appendingPathComponent("debug/App.xctest"), "changed")
            #expect(try Data(contentsOf: source.appendingPathComponent("debug/App.xctest")).count == 100_000)
        }

        @Test(
            "the coverage slot clone on a volume that cannot reflink declines and leaves nothing",
            .enabled(if: Self.shmWritable)
        )
        func coverageSlotCloneDeclinesWithoutReflink() throws {
            let base = try Self.makeDir(under: URL(fileURLWithPath: "/dev/shm", isDirectory: true), "slot-noreflink")
            defer { try? FileManager.default.removeItem(at: base) }
            let source = base.appendingPathComponent(".build")
            try Self.write(source.appendingPathComponent("debug/App.xctest"), "built")
            let slot = base.appendingPathComponent(".build-coverage-slot-1")

            #expect(!SwiftPackageMacOSAdapter.cloneDirectory(source, to: slot))
            #expect(!FileManager.default.fileExists(atPath: slot.path))
            let names = (try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? []
            let leftovers = names.filter { $0.hasPrefix(".mutantkit-reflink-probe") }
            #expect(leftovers.isEmpty, "the probe cleans up after itself")
        }

        @Test(
            "a coverage slot clone that fails part way leaves no slot behind, even with a read-only directory already cloned",
            .enabled(if: Self.hasReflinkRoot)
        )
        func coverageSlotCloneFailureLeavesNothing() throws {
            let base = try Self.makeDir(under: #require(Self.reflinkRoot), "slot-failed")
            defer { _ = Self.chmodTree(base); try? FileManager.default.removeItem(at: base) }
            let source = base.appendingPathComponent(".build")
            // Walked in name order: the read-only directory is finished before the FIFO, which cannot be cloned.
            try Self.write(source.appendingPathComponent("a-readonly/file"), "x", mode: 0o444)
            chmod(source.appendingPathComponent("a-readonly").path, 0o555)
            #expect(mkfifo(source.appendingPathComponent("z-fifo").path, 0o600) == 0)
            let slot = base.appendingPathComponent(".build-coverage-slot-1")

            #expect(!SwiftPackageMacOSAdapter.cloneDirectory(source, to: slot))

            #expect(!FileManager.default.fileExists(atPath: slot.path))
        }

        @Test("the read-only lock refuses a tree holding a POSIX ACL, and restores what it had changed", .enabled(if: geteuid() != 0))
        func lockFailsClosedOnPosixACL() throws {
            let base = try Self.makeDir(under: TestTemp.root, "acl")
            defer { _ = Self.chmodTree(base); try? FileManager.default.removeItem(at: base) }
            let root = base.appendingPathComponent("ws")
            try Self.write(root.appendingPathComponent("a.txt"), "a")
            try Self.write(root.appendingPathComponent("deep/b.txt"), "b")

            // Without an ACL the lock holds, and unlock puts the modes back.
            let restore = try SchemataWorkspaceLock.lock(root)
            #expect(access(root.appendingPathComponent("a.txt").path, W_OK) != 0)
            SchemataWorkspaceLock.unlock(root, restoring: restore)
            #expect(access(root.appendingPathComponent("a.txt").path, W_OK) == 0)

            // A named-user ACL on a file (so it grants write whatever the mode bits say) makes the lock refuse.
            guard try Self.setACL("system.posix_acl_access", permissions: 6, on: root.appendingPathComponent("deep/b.txt")) else {
                Issue.record("the volume has no ACL support: cannot exercise the ACL check")
                return
            }
            #expect(throws: SchemataWorkspaceLock.Failure.self) { _ = try SchemataWorkspaceLock.lock(root) }
            #expect(access(root.appendingPathComponent("a.txt").path, W_OK) == 0, "a refused lock leaves the tree writable")
            #expect(access(root.path, W_OK) == 0)
        }

        @Test("a default ACL on a directory also makes the lock refuse", .enabled(if: geteuid() != 0))
        func lockFailsClosedOnDefaultACL() throws {
            let base = try Self.makeDir(under: TestTemp.root, "dacl")
            defer { _ = Self.chmodTree(base); try? FileManager.default.removeItem(at: base) }
            let root = base.appendingPathComponent("ws")
            try Self.write(root.appendingPathComponent("deep/b.txt"), "b")
            guard try Self.setACL("system.posix_acl_default", permissions: 7, on: root.appendingPathComponent("deep")) else {
                Issue.record("the volume has no ACL support: cannot exercise the ACL check")
                return
            }
            #expect(throws: SchemataWorkspaceLock.Failure.self) { _ = try SchemataWorkspaceLock.lock(root) }
        }

        // MARK: - Kill isolation between lanes

        @Test("a timeout kill in one attempt leaves a concurrent sibling attempt and its escaped descendant untouched")
        func killInOneLaneLeavesSiblingsUntouched() async throws {
            let siblingMarker = "mk-lane-sibling-\(UUID().uuidString)"
            let victimMarker = "mk-lane-victim-\(UUID().uuidString)"
            let readyFile = TestTemp.root.appendingPathComponent("\(siblingMarker).ready").path
            let releaseFile = TestTemp.root.appendingPathComponent("\(siblingMarker).release").path
            defer {
                try? FileManager.default.removeItem(atPath: readyFile)
                try? FileManager.default.removeItem(atPath: releaseFile)
            }
            func escapee(_ marker: String) -> String {
                "subprocess.Popen(['/usr/bin/python3', '-c', 'import time; time.sleep(600)', '\(marker)'], start_new_session=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)"
            }
            // The sibling: an escaped descendant, signals it is up, then waits to be released and exits 0.
            let sibling = """
            import os, subprocess, time
            \(escapee(siblingMarker))
            open('\(readyFile)', 'w').close()
            while not os.path.exists('\(releaseFile)'): time.sleep(0.02)
            """
            // The victim: an escaped descendant and a hang, so only the supervisor's timeout ends it.
            let victim = """
            import subprocess, time
            \(escapee(victimMarker))
            time.sleep(600)
            """
            let siblingRun = Task {
                try await ProcessSupervisor.run(
                    executable: "/usr/bin/python3", arguments: ["-c", sibling], workingDirectory: TestTemp.root, timeoutSeconds: 120
                )
            }
            let deadline = Date().addingTimeInterval(30)
            while !FileManager.default.fileExists(atPath: readyFile), Date() < deadline { usleep(10000) }
            #expect(!Self.survivors(siblingMarker).isEmpty, "the sibling's descendant is running before the kill")

            let killed = try await ProcessSupervisor.run(
                executable: "/usr/bin/python3", arguments: ["-c", victim], workingDirectory: TestTemp.root, timeoutSeconds: 1.5
            )
            #expect(killed.timedOut)
            #expect(killed.cleanupVerified)
            #expect(Self.survivors(victimMarker).isEmpty, "the killed attempt's descendant is gone")
            #expect(!Self.survivors(siblingMarker).isEmpty, "the sibling's descendant survived the other attempt's kill")

            FileManager.default.createFile(atPath: releaseFile, contents: Data())
            let finished = try await siblingRun.value
            #expect(finished.exitCode == 0 && !finished.timedOut, "the sibling ran to completion")
            #expect(finished.cleanupVerified)
            #expect(Self.survivors(siblingMarker).isEmpty, "the sibling's own descendant is reaped when it ends")
        }

        // MARK: - Helpers

        private static func containers(in scratch: URL) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: scratch.path)) ?? []).filter { $0.hasPrefix("sbx_") }
        }

        /// Pids of live processes whose command line mentions `marker`.
        private static func survivors(_ marker: String) -> [pid_t] {
            guard let entries = try? FileManager.default.contentsOfDirectory(atPath: "/proc") else { return [] }
            return entries.compactMap { entry -> pid_t? in
                guard let pid = pid_t(entry) else { return nil }
                let fd = open("/proc/\(pid)/cmdline", O_RDONLY | O_CLOEXEC)
                guard fd >= 0 else { return nil }
                defer { close(fd) }
                var bytes: [UInt8] = []
                var chunk = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = read(fd, &chunk, chunk.count)
                    if count <= 0 { break }
                    bytes.append(contentsOf: chunk[..<count])
                }
                return String(decoding: bytes, as: UTF8.self).contains(marker) ? pid : nil
            }
        }

        /// Gives the owner write access everywhere under `url`, so a read-only fixture tree can be deleted.
        @discardableResult
        private static func chmodTree(_ url: URL) -> Bool {
            SchemataWorkspaceLock.unlockWithoutRecord(url)
            return true
        }
    }
#endif
