#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif
import Dispatch
import Foundation
import MutationModel

/// The toolchain identity the shared module cache directory family is
/// namespaced under -- see `SharedModuleCacheNamespace` for who owns the
/// directory and when it is created, rolled over and swept.
///
/// A different toolchain always resolves to a different directory family:
/// there is no shared name left for a stale entry to survive under.
///
/// Every field is read from the toolchain itself, never assumed or
/// hardcoded. This type cannot reuse `ToolchainProbe` directly -- that probe
/// lives in the `CLI` target, which depends on `MutationExecution` -- so it
/// re-probes the same kind of real values independently, scoped to exactly
/// what a cache identity needs. It does reuse `ToolchainProbe`'s distinction
/// for what an absent-or-failed probe may fold into (see
/// `ToolchainCacheFingerprintProbe.ProbeOutcome`/`resolvedValue(for:)`): a
/// reproducible absence is the fixed string `"unknown"`, but a probe that ran
/// and could not be trusted is never folded into it, because two different
/// toolchains that each hit an untrustworthy probe would otherwise share a
/// fingerprint and therefore a cache family.
public struct SharedModuleCacheFingerprint: Sendable, Hashable {
    public let swiftVersion: String
    public let xcodeVersion: String
    public let sdkVersion: String
    public let targetTriple: String

    public init(swiftVersion: String, xcodeVersion: String, sdkVersion: String, targetTriple: String) {
        self.swiftVersion = swiftVersion
        self.xcodeVersion = xcodeVersion
        self.sdkVersion = sdkVersion
        self.targetTriple = targetTriple
    }

    /// The literal string every field folds into before hashing -- kept
    /// separate from `digest` and exposed so a human-facing report
    /// (`mutantkit doctor`'s module-cache diagnostic) can show exactly what
    /// was hashed, not just the opaque digest.
    public var canonicalDescription: String {
        "swift=\(swiftVersion); xcode=\(xcodeVersion); sdk=\(sdkVersion); triple=\(targetTriple)"
    }

    /// The short digest `WorkspaceManager.moduleCacheDirectoryName(
    /// forFingerprint:)` namespaces the shared module cache directory name
    /// with. Same digest shape (`ContentHash.shortDigest`) `WorkspaceManager
    /// .directoryName(for:)` already uses for sandbox names, for the same
    /// reason: deterministic, filesystem-safe, and short enough to read on
    /// disk while debugging.
    public var digest: String {
        ContentHash.shortDigest(of: canonicalDescription, length: 16)
    }
}

/// Probes the four real values `SharedModuleCacheFingerprint` is built from
/// -- `swift --version`, `xcodebuild -version`, the resolved SDK version,
/// and the target triple -- and memoizes the result for this process's
/// lifetime.
///
/// A process-wide singleton (`shared`), deliberately memoized rather than
/// re-probed per build: every field here is a property of the toolchain
/// currently installed on this machine, not of any one mutant's build, and
/// nothing this tool does can change what `xcode-select`/Xcode itself points
/// at mid-process. Spawning four subprocesses before every single mutant's
/// build for an answer that cannot change within one process would be pure,
/// unnecessary overhead -- exactly the kind of per-mutant cost
/// `Configuration.execution.sharedModuleCache` exists to avoid in the first
/// place.
///
/// An actor, not a plain class with a lock: `fingerprint(workingDirectory:)`
/// is the only mutating operation (the memoization write), and it is always
/// reached through one `await` call, so actor isolation is the simplest
/// correct way to serialize it. Two concurrent first callers can still both
/// observe `cached == nil` and both issue a redundant probe (actor
/// reentrancy across the inner `await Self.probe(...)`) -- accepted rather
/// than guarded with a single-flight continuation: it can happen at most
/// once per process, resolves itself as soon as either probe returns, and
/// both probes read the identical, unchanging toolchain, so the redundant
/// work costs a few extra subprocesses once, never a wrong or inconsistent
/// answer.
public actor ToolchainCacheFingerprintProbe {
    public static let shared = ToolchainCacheFingerprintProbe()

    private var cached: SharedModuleCacheFingerprint?
    /// The probe a concurrent caller is already waiting on. An actor is re-entrant across `await`, so
    /// without this two callers that arrive together each run the probe, and when the probe is
    /// untrustworthy each gets its own random value: the first caller keeps a value the cache no
    /// longer holds, and the cache directory it resolves differs from the one the next caller gets.
    private var inFlight: Task<SharedModuleCacheFingerprint, Never>?
    private let probeOverride: (@Sendable (URL) async -> SharedModuleCacheFingerprint)?

    public init() {
        probeOverride = nil
    }

    init(probe: @escaping @Sendable (URL) async -> SharedModuleCacheFingerprint) {
        probeOverride = probe
    }

    public func fingerprint(workingDirectory: URL) async -> SharedModuleCacheFingerprint {
        if let cached { return cached }
        let task = inFlight ?? Task { [probeOverride] in
            if let probeOverride { return await probeOverride(workingDirectory) }
            return await Self.probe(workingDirectory: workingDirectory)
        }
        inFlight = task
        let value = await task.value
        if cached == nil { cached = value }
        inFlight = nil
        return cached ?? value
    }

    /// `internal`, not `private`: exercised directly by
    /// `SharedModuleCacheFingerprintProbeTests` so the real-subprocess path
    /// can be pinned without going through the memoizing actor wrapper.
    static func probe(workingDirectory: URL) async -> SharedModuleCacheFingerprint {
        #if canImport(Darwin)
            return await probeApple(workingDirectory: workingDirectory)
        #else
            return await probeLinux(workingDirectory: workingDirectory)
        #endif
    }

    #if !canImport(Darwin)
        /// Linux: the `swift` found on `PATH` is the toolchain that builds, so its version
        /// and `-print-target-info` triple (which names the OS and architecture) identify the
        /// cache. There is no Xcode or SDK version here; those two fields carry a fixed marker
        /// instead of a probe, so a Linux fingerprint can never equal a macOS one.
        private static func probeLinux(workingDirectory: URL) async -> SharedModuleCacheFingerprint {
            guard let swift = executableOnPath("swift") else {
                return SharedModuleCacheFingerprint(
                    swiftVersion: resolvedValue(for: .notPresent), xcodeVersion: "not-applicable-linux",
                    sdkVersion: "not-applicable-linux", targetTriple: resolvedValue(for: .notPresent)
                )
            }
            async let swiftOutcome = firstLine(of: swift, arguments: ["--version"], workingDirectory: workingDirectory)
            async let tripleOutcome = targetTriple(executable: swift, arguments: ["-print-target-info"], workingDirectory: workingDirectory)
            return SharedModuleCacheFingerprint(
                swiftVersion: resolvedValue(for: await swiftOutcome),
                xcodeVersion: "not-applicable-linux",
                sdkVersion: "not-applicable-linux",
                targetTriple: resolvedValue(for: await tripleOutcome)
            )
        }

        private static func executableOnPath(_ name: String) -> String? {
            let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
            for directory in path.split(separator: ":") where directory.hasPrefix("/") {
                let candidate = "\(directory)/\(name)"
                if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
            }
            return nil
        }
    #endif

    #if canImport(Darwin)
        private static func probeApple(workingDirectory: URL) async -> SharedModuleCacheFingerprint {
            async let swiftOutcome = firstLine(
                of: "/usr/bin/xcrun", arguments: ["swift", "--version"], workingDirectory: workingDirectory
            )
            async let xcodeOutcome = firstLine(
                of: "/usr/bin/xcodebuild", arguments: ["-version"], workingDirectory: workingDirectory
            )
            // `SwiftPackageMacOSAdapter` -- the only adapter this flag applies to
            // (see `ExecutionSettings.sharedModuleCache`'s own doc comment) --
            // only ever builds for the host, `macosx`, so that is the one SDK
            // this probe resolves; matches `ToolchainProbe.buildSDKIdentity`'s
            // own `xcrun --sdk <name> --show-sdk-version` shape for the
            // equivalent platform.
            async let sdkOutcome = firstLine(
                of: "/usr/bin/xcrun", arguments: ["--sdk", "macosx", "--show-sdk-version"], workingDirectory: workingDirectory
            )
            // Named distinctly from the static `targetTriple(workingDirectory:)`
            // function called on the right — deliberately, not merely by
            // convention: an `async let name = name(...)` self-shadow is a real
            // ambiguity risk worth avoiding outright rather than relying on
            // Swift resolving it the intended way.
            async let tripleOutcome = targetTriple(
                executable: "/usr/bin/xcrun", arguments: ["swift", "-print-target-info"], workingDirectory: workingDirectory
            )

            return SharedModuleCacheFingerprint(
                swiftVersion: resolvedValue(for: await swiftOutcome),
                xcodeVersion: resolvedValue(for: await xcodeOutcome),
                sdkVersion: resolvedValue(for: await sdkOutcome),
                targetTriple: resolvedValue(for: await tripleOutcome)
            )
        }
    #endif

    /// What a single probe subprocess (`swift --version`, `xcodebuild
    /// -version`, `xcrun --show-sdk-version`, `swift -print-target-info`)
    /// actually found -- the same three-way split `ToolchainProbe
    /// .VersionProbeOutcome` (`Sources/CLI/ToolchainProbe.swift`) already
    /// makes and this codebase already tests
    /// (`ToolchainCacheIdentityCompletenessTests`), re-expressed here rather
    /// than imported because this type cannot depend on the `CLI` target
    /// (see this file's own top-level doc comment).
    enum ProbeOutcome: Equatable {
        /// The subprocess ran, exited successfully, and printed something parseable.
        case value(String)
        /// The executable simply is not on this machine (`FileManager
        /// .isExecutableFile` found nothing at the fixed path) -- a clean,
        /// reproducible absence. Re-running the identical probe on the
        /// identical, unchanged machine reports the identical outcome,
        /// because nothing was ever launched that could time out, be
        /// signalled, or answer differently on a retry.
        case notPresent
        /// The subprocess was launched but its outcome proves nothing
        /// reproducible about this machine: it could not be spawned, it
        /// timed out, it was signalled, it exited non-zero, its output could
        /// not be proven fully captured (`ProcessResult.outputComplete ==
        /// false`), or it exited `0` with nothing parseable. Every one of
        /// these is a fact about *this run of the probe*, not a stable fact
        /// about the machine -- the identical probe against the identical,
        /// unchanged machine could easily answer differently next time.
        case untrustworthy
    }

    /// Folds one `ProbeOutcome` into the string
    /// `SharedModuleCacheFingerprint` hashes -- `internal`, not `private`,
    /// so the collision-safety invariant below is pinned directly
    /// (`ToolchainCacheFingerprintProbeTests
    /// .untrustworthyProbeNeverCollapsesToTheSameUnknown`) without needing
    /// to fake an actual subprocess failure.
    ///
    /// `.notPresent` resolves to the fixed string `"unknown"`: a genuine,
    /// reproducible absence is safe for two machines that both genuinely
    /// lack the same tool to share. `.untrustworthy` deliberately does
    /// NOT: folding it into that same fixed string would let two
    /// *different* toolchains -- or the same toolchain on two separate,
    /// unrelated invocations -- that each merely happen to hit an
    /// untrustworthy probe collapse onto the identical fingerprint digest,
    /// and therefore the identical shared cache directory, which is exactly
    /// the false-collision shape `SharedModuleCacheFingerprint` exists to
    /// rule out (see this file's own top-level doc comment). Each
    /// untrustworthy outcome instead resolves to its own fresh, per-call
    /// unique value: within this one process the memoizing `fingerprint(
    /// workingDirectory:)` wrapper still computes it only once, so every
    /// sandbox in *this run* still shares one consistent (if degraded)
    /// cache directory; a *different* process hitting the identical
    /// untrustworthy condition gets its own, different directory rather
    /// than silently reusing this one's.
    static func resolvedValue(for outcome: ProbeOutcome) -> String {
        switch outcome {
        case let .value(value): value
        case .notPresent: "unknown"
        case .untrustworthy: "unknown-untrustworthy-\(UUID().uuidString)"
        }
    }

    private static func firstLine(of executable: String, arguments: [String], workingDirectory: URL) async -> ProbeOutcome {
        guard FileManager.default.isExecutableFile(atPath: executable) else { return .notPresent }
        guard let result = try? await ProcessSupervisor.run(
            executable: executable, arguments: arguments, workingDirectory: workingDirectory, timeoutSeconds: ToolBudgets.quickProbeSeconds
        ), result.succeeded, result.outputComplete else { return .untrustworthy }
        guard let line = String(decoding: result.standardOutput, as: UTF8.self)
            .split(separator: "\n")
            .first
            .map({ $0.trimmingCharacters(in: .whitespaces) }), !line.isEmpty
        else { return .untrustworthy }
        return .value(line)
    }

    /// `swift -print-target-info`'s own JSON `target.triple` field -- real,
    /// direct evidence of the exact code-generation target this toolchain
    /// resolves to (e.g. `"arm64-apple-macosx26.0"`), not inferred from the
    /// version strings above. The version strings tie the cache to the
    /// *compiler build*; the triple additionally ties it to the
    /// *architecture* that compiler actually targets -- an axis a universal
    /// (arm64/x86_64) toolchain running under Rosetta, or a future
    /// destination-target variant of this same build shape, could otherwise
    /// leave unguarded even though `swift --version`/`xcodebuild -version`
    /// read identically either way.
    ///
    /// Confirmed live against this machine's real toolchain (not assumed):
    /// `xcrun swift -print-target-info` prints a JSON object with a top-level
    /// `"target"` object whose `"triple"` field is exactly this string.
    private static func targetTriple(executable: String, arguments: [String], workingDirectory: URL) async -> ProbeOutcome {
        guard FileManager.default.isExecutableFile(atPath: executable) else { return .notPresent }
        guard let result = try? await ProcessSupervisor.run(
            executable: executable, arguments: arguments,
            workingDirectory: workingDirectory, timeoutSeconds: ToolBudgets.quickProbeSeconds
        ), result.succeeded, result.outputComplete else { return .untrustworthy }

        guard let triple = Self.parseTargetTriple(fromTargetInfoJSON: result.standardOutput) else { return .untrustworthy }
        return .value(triple)
    }

    /// Split out of `targetTriple(workingDirectory:)` purely so the parsing
    /// half — the part with no subprocess involved — can be pinned directly
    /// against a captured real `swift -print-target-info` payload
    /// (`SharedModuleCacheFingerprintProbeTests`) without spawning a
    /// toolchain.
    static func parseTargetTriple(fromTargetInfoJSON data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let target = json["target"] as? [String: Any],
              let triple = target["triple"] as? String
        else { return nil }
        return triple
    }
}

/// Owner of the shared module cache directories (`Configuration.execution
/// .sharedModuleCache`). One process-wide owner, one rule for every caller.
///
/// **Ownership.** A cache directory belongs to exactly one run (process):
/// `<scratchRoot>/.module-cache-<fingerprint>-<runToken>/g<generation>`.
/// The fingerprint digest is the toolchain identity (a different toolchain
/// never resolves to the same family), and the run token is private to this
/// process, so no other run ever points a build at, or deletes, a directory
/// this run uses. Two invocations of the same toolchain therefore do not
/// share entries: nothing is meant to survive between invocations, and no
/// cross-run staleness or concurrency policy exists to reason about.
///
/// **Liveness.** The run holds an OS-level flock (`RunIsolationLock`, released
/// by the kernel when the process dies, `kill -9` included) on its directory
/// for as long as it may build against it. Acquired before the directory is
/// created, so a sweeper can never mistake a starting run for a dead one.
///
/// **Lifetime and invalidation.**
/// - Reset: the directory is created fresh by this run, so it starts empty.
/// - Corruption: `rollover(past:)` moves the run to the next generation
///   directory. The failed generation is *never deleted while the run is
///   alive*, because other in-process builds may still be reading it; it is
///   removed with the rest of the run's directory by a later sweep. A
///   rollover is idempotent per failed generation (concurrent failures on
///   the same generation share one new generation) and bounded by
///   `maximumGenerations`; past the bound every build then runs without a shared
///   cache (the failing one retries once with its own private cache) rather than accumulating disk.
/// - Disk: the first resolution under a scratch root starts one sweep, on a
///   utility-priority background queue after ownership is recorded, so
///   resolution (and the build waiting on it) never waits for a deletion.
///   The sweep removes sibling `.module-cache*` directories whose owner lock
///   can be acquired (owner dead), lock files that belong to no directory
///   and that nobody holds, and legacy un-owned names only when they are
///   provably idle (see `sweepLegacyIfIdle`). A live owner's directory is
///   never touched. Anything that cannot be removed stays for the next
///   sweep: it is unreachable by any build, so this is a disk-bound matter,
///   not a correctness one.
public actor SharedModuleCacheNamespace {
    public static let shared = SharedModuleCacheNamespace()

    /// Generations one run may use before it stops using a shared cache.
    static let maximumGenerations = 4

    private struct Owner {
        let base: URL
        let lock: RunIsolationLock
        var generation: Int

        func path(generation: Int) -> URL {
            base.appendingPathComponent("g\(generation)", isDirectory: true)
        }
    }

    private var owners: [String: Owner] = [:]
    /// Scratch roots whose owner could not be established; not retried every
    /// build (each retry would re-sweep), the run just builds uncached.
    private var unavailableScratchRoots: Set<String> = []
    private let runToken = String(UUID().uuidString.prefix(8)).lowercased()
    /// Sweeps in flight; only tests wait on it (`waitForSweeps`).
    private let sweeps = DispatchGroup()

    /// A lock file nobody holds that pairs with no cache directory is only collected once it is this
    /// old: an owner locks before it creates its directory, so a younger one may belong to a run that
    /// is between those two steps.
    static let orphanLockGrace: TimeInterval = ToolBudgets.orphanLockGraceSeconds
    /// A legacy un-owned directory is only removed once nothing in it changed for this long: an older
    /// binary building against it keeps writing, and such a binary cannot be asked whether it is alive.
    static let legacyIdleThreshold: TimeInterval = ToolBudgets.legacyDirectoryIdleSeconds

    private let sweep: @Sendable (URL, URL) -> Void

    public init() {
        sweep = { scratchRoot, own in Self.sweepLeftovers(under: scratchRoot, keeping: own, now: Date()) }
    }

    /// Tests substitute the sweep to observe that resolution does not wait for it.
    init(sweep: @escaping @Sendable (_ scratchRoot: URL, _ own: URL) -> Void) {
        self.sweep = sweep
    }

    /// Returns once every sweep this namespace started has finished (tests only).
    func waitForSweeps() async {
        await withCheckedContinuation { continuation in
            sweeps.notify(queue: .global()) { continuation.resume() }
        }
    }

    private static func lockRoot(under scratchRoot: URL) -> URL {
        scratchRoot.appendingPathComponent(".mutantkit-module-cache-locks", isDirectory: true)
    }

    /// The path a build in a sandbox under `scratchRoot` should point
    /// `-module-cache-path` at, or `nil` when this run could not establish
    /// ownership of a cache (the build then runs without a shared cache).
    /// Every call for one scratch root returns the current generation's path.
    public func moduleCachePath(scratchRoot rawScratchRoot: URL, workingDirectory: URL) async -> URL? {
        // One owner per physical scratch root: `/var/...` and `/private/var/...` must not become two owners.
        try? FileManager.default.createDirectory(at: rawScratchRoot, withIntermediateDirectories: true)
        let scratchRoot = rawScratchRoot.resolvingSymlinksInPath().standardizedFileURL
        let key = scratchRoot.path
        if unavailableScratchRoots.contains(key) { return nil }
        if let owner = owners[key] { return owner.path(generation: owner.generation) }

        let fingerprint = await ToolchainCacheFingerprintProbe.shared.fingerprint(workingDirectory: workingDirectory)
        // Re-check after the suspension: another caller may have established the owner.
        if unavailableScratchRoots.contains(key) { return nil }
        if let owner = owners[key] { return owner.path(generation: owner.generation) }

        let base = scratchRoot.appendingPathComponent(
            WorkspaceManager.moduleCacheDirectoryName(forFingerprint: fingerprint.digest) + "-" + runToken, isDirectory: true
        )
        // Lock first, directory second: a sweeper must never see a directory whose owner has not locked it.
        // The directory is created eagerly so a run that never builds still leaves something the sweep
        // can pair with its lock file.
        guard let lock = try? Self.acquireLock(for: base.lastPathComponent, under: scratchRoot),
              (try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)) != nil
        else {
            unavailableScratchRoots.insert(key)
            return nil
        }
        let sweepGroup = sweeps
        let sweep = sweep
        sweepGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            sweep(scratchRoot, base)
            sweepGroup.leave()
        }
        let owner = Owner(base: base, lock: lock, generation: 1)
        owners[key] = owner
        return owner.path(generation: 1)
    }

    /// The lock is identified by `(scratch root, directory name)`, never by the cache directory's own
    /// path: the scratch root always exists, so the owner (which locks before the directory exists) and a
    /// sweeper (which looks after) cannot canonicalize the path differently and end up on different files.
    private static func acquireLock(for directoryName: String, under scratchRoot: URL) throws -> RunIsolationLock {
        try RunIsolationLock.acquire(
            projectRoot: scratchRoot, lockRoot: lockRoot(under: scratchRoot), destination: lockDestination(directoryName)
        )
    }

    private static func lockDestination(_ directoryName: String) -> String {
        "shared-module-cache/" + directoryName
    }

    /// Moves the run off a generation that failed. Returns the generation to
    /// retry against: a new one when `failed` is current, the current one when
    /// another build already rolled past `failed`, and `nil` when `failed` is
    /// not a directory this run owns or the generation bound is exhausted.
    /// Never deletes anything.
    public func rollover(past failed: URL) -> URL? {
        for (key, owner) in owners {
            guard failed.path.hasPrefix(owner.base.path + "/") else { continue }
            if unavailableScratchRoots.contains(key) { return nil }
            if failed.path != owner.path(generation: owner.generation).path {
                return owner.path(generation: owner.generation)
            }
            guard owner.generation < Self.maximumGenerations else {
                // Persistent failure: stop using a shared cache for the rest of the run.
                unavailableScratchRoots.insert(key)
                return nil
            }
            owners[key]?.generation += 1
            return owners[key].map { $0.path(generation: $0.generation) }
        }
        return nil
    }

    private static func canonicalLockURL(for name: String, under scratchRoot: URL) -> URL {
        RunIsolationLock.lockURL(
            projectRoot: scratchRoot.resolvingSymlinksInPath().standardizedFileURL,
            lockRoot: lockRoot(under: scratchRoot).resolvingSymlinksInPath().standardizedFileURL,
            destination: lockDestination(name)
        )
    }

    /// Removes what no live run owns under `scratchRoot`: dead owners' directories, orphaned lock
    /// files and idle legacy directories. Runs off the resolution path; `now` is a parameter so tests
    /// can place files in the past.
    static func sweepLeftovers(under scratchRoot: URL, keeping own: URL, now: Date) {
        let fileManager = FileManager.default
        let prefix = WorkspaceManager.moduleCacheDirectoryPrefix
        let names = (try? fileManager.contentsOfDirectory(atPath: scratchRoot.path)) ?? []
        var knownLockPaths: Set<String> = [canonicalLockURL(for: own.lastPathComponent, under: scratchRoot).path]
        for name in names where name.hasPrefix(prefix) {
            let url = scratchRoot.appendingPathComponent(name, isDirectory: true)
            if url.path == own.path { continue }
            if isLegacyUnownedName(name) {
                sweepLegacyIfIdle(url, now: now)
                continue
            }
            let lockPath = canonicalLockURL(for: name, under: scratchRoot).path
            knownLockPaths.insert(lockPath)
            // Owner-named directory: removable only while we hold its lock.
            guard let lock = try? acquireLock(for: name, under: scratchRoot) else { continue }
            if (try? fileManager.removeItem(at: url)) != nil || !fileManager.fileExists(atPath: url.path) {
                // We hold the lock of a directory nobody can start using again (its token is unique).
                try? fileManager.removeItem(atPath: lockPath)
                knownLockPaths.remove(lockPath)
            }
            lock.release()
        }
        sweepOrphanLocks(under: scratchRoot, knownLockPaths: knownLockPaths, now: now)
    }

    /// A lock file that pairs with no cache directory (the owner's `createDirectory` failed after it
    /// locked, or the directory was deleted by hand) is removed only when every one of these holds:
    /// no directory in the scratch root maps to it, nobody holds its OS lock (probed with a
    /// non-blocking exclusive lock we keep while unlinking), and it is older than `orphanLockGrace`.
    /// A held or young file is left for a later sweep.
    private static func sweepOrphanLocks(under scratchRoot: URL, knownLockPaths: Set<String>, now: Date) {
        let fileManager = FileManager.default
        let root = lockRoot(under: scratchRoot).resolvingSymlinksInPath().standardizedFileURL
        let files = (try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "lock" && !knownLockPaths.contains(file.standardizedFileURL.path) {
            let descriptor = file.path.withCString { PlatformLibc.open($0, O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK) }
            guard descriptor >= 0 else { continue }
            defer { PlatformLibc.close(descriptor) }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { continue }
            var status = stat()
            guard fstat(descriptor, &status) == 0 else { continue }
            let modified = Date(timeIntervalSince1970: TimeInterval(status.modificationSeconds))
            guard now.timeIntervalSince(modified) > orphanLockGrace else { continue }
            // Unlink only the file we hold: the path must still name the inode we locked.
            var onDisk = stat()
            guard lstat(file.path, &onDisk) == 0, onDisk.st_ino == status.st_ino, onDisk.st_dev == status.st_dev else { continue }
            try? fileManager.removeItem(at: file)
        }
    }

    /// Legacy un-owned directories (written by versions before run-private ownership) carry no
    /// owner and no lock, so this version cannot prove it created one, nor that an older binary
    /// is not building against it right now. It therefore removes one only when it is a real
    /// directory (never a symlink, never followed) and nothing under it, itself included, was
    /// modified or read (`atime`) for `legacyIdleThreshold`. That is a heuristic, not a
    /// proof: a filesystem mounted `noatime` hides reads, and an older binary that starts using the
    /// directory between the scan and the removal loses it (a clang module cache is rebuilt on
    /// demand, so the cost is a rebuild, not a wrong result). Unreadable content counts as in use.
    private static func sweepLegacyIfIdle(_ url: URL, now: Date) {
        guard let newest = newestActivity(in: url) else { return }
        guard now.timeIntervalSince(newest) > legacyIdleThreshold else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Newest `mtime`/`atime` of `directory` and everything below it, without following
    /// symlinks; `nil` when `directory` is not a real directory or any part cannot be read.
    private static func newestActivity(in directory: URL) -> Date? {
        var status = stat()
        guard lstat(directory.path, &status) == 0, (status.st_mode & S_IFMT) == S_IFDIR,
              let children = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
        else { return nil }
        var newest = latestTimestamp(status)
        for child in children {
            let url = directory.appendingPathComponent(child)
            var childStatus = stat()
            guard lstat(url.path, &childStatus) == 0 else { return nil }
            newest = max(newest, latestTimestamp(childStatus))
            if (childStatus.st_mode & S_IFMT) == S_IFDIR {
                guard let below = newestActivity(in: url) else { return nil }
                newest = max(newest, below)
            }
        }
        return newest
    }

    private static func latestTimestamp(_ status: stat) -> Date {
        let seconds = max(status.modificationSeconds, status.accessSeconds)
        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }

    /// `.module-cache` and `.module-cache-<16 hex>` (no run token): what
    /// versions before run-private ownership wrote. Bounded migration: swept,
    /// never written.
    static func isLegacyUnownedName(_ name: String) -> Bool {
        let prefix = WorkspaceManager.moduleCacheDirectoryPrefix
        if name == prefix { return true }
        let rest = name.dropFirst(prefix.count + 1)
        return name.hasPrefix(prefix + "-") && rest.count == 16 && rest.allSatisfy(\.isHexDigit)
    }
}

private extension stat {
    /// `st_mtimespec`/`st_atimespec` on Darwin, `st_mtim`/`st_atim` on Glibc.
    var modificationSeconds: Int {
        #if canImport(Darwin)
            st_mtimespec.tv_sec
        #else
            st_mtim.tv_sec
        #endif
    }

    var accessSeconds: Int {
        #if canImport(Darwin)
            st_atimespec.tv_sec
        #else
            st_atim.tv_sec
        #endif
    }
}
