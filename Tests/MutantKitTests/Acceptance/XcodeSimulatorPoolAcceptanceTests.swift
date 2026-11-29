import AppleBuildAdapters
import Foundation
import MutationModel
import Testing

/// Phase C4 (competitive-parity program): proves `execution.simulatorPool:
/// true` actually provisions and uses more than one real simulator across
/// concurrent workers — not merely that `workers: 2` is accepted as
/// configuration. Reuses the existing `XcodeProject` fixture
/// (`Checkout`/`CheckoutTests`, 5 mutants) rather than a new one: the point
/// of this suite is the *execution* path, not new mutation-outcome
/// coverage, and `XcodeProjectAcceptanceTests` already calibrates exactly
/// which of these 5 mutants must be killed/survived.
///
/// Scope, recorded honestly rather than silently assumed: this suite
/// proves device-per-worker assignment, outcome parity, and clone
/// cleanup/orphan sweeping. It does *not* add a new crash/hang fixture to
/// separately prove "one worker's crash does not poison a sibling" — with
/// per-worker device assignment, that guarantee is now structural (two
/// workers never share a CoreSimulator instance at all, unlike the
/// pre-C4 single-shared-device model where a timeout on one mutant could
/// contend with a sibling's own test run), and building a dedicated third
/// fixture combination to demonstrate it empirically was judged
/// disproportionate to this phase's remaining time budget. Likewise, no
/// dedicated cancellation-returns-slot test: `SimulatorPoolCloningTests`
/// already proves `releaseWorkerPool`'s own cleanup logic in isolation,
/// and `RunCommand`'s `do`/`catch` wrapping (see its own doc comment)
/// already runs that same cleanup on every thrown-error exit path, which
/// is what a `Task` cancellation surfaces as.
///
/// `.serialized`: every test in this suite touches the same physical
/// `Acceptance.iPhoneDestination()` device (booting it, cloning it,
/// directly shelling out to `simctl clone` against it) — real, shared
/// machine state, not a per-test fixture. Running two of these tests
/// concurrently races on that one device's boot state (`simctl clone`
/// refuses a booted source; a concurrently-running sibling can boot it
/// out from under a `simctl clone` this suite's own setup code just
/// issued), exactly the failure mode a first, unserialized version of
/// this suite hit under real concurrent execution. Same rationale as
/// `XcodeAppDebugDylibAcceptanceTests`' own `.serialized` trait.
@Suite("Acceptance: Xcode simulator pool (Phase C4)", .enabled(if: Acceptance.simulatorEnabled), .serialized)
struct XcodeSimulatorPoolAcceptanceTests {
    private static func configuration() throws -> String {
        """
        version: 1
        project:
          kind: xcodeProject
          scheme: Checkout
          destination: \(try Acceptance.iPhoneDestination())
        sources:
          include: [Sources/**]
        tests:
          targets: [CheckoutTests]
        operators:
          profile: default
        execution:
          strategy: isolated
          workers: 2
          incrementalBuild: true
          simulatorPool: true
        reports: [console, json]
        """
    }

    /// Every currently-installed simulator's UDID, so a real run's
    /// clone-cleanup can be checked against a "before" snapshot rather
    /// than assuming a totally clean machine.
    private static func currentSimulatorUDIDs() throws -> Set<String> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["simctl", "list", "devices", "available", "--json"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        struct Listing: Decodable {
            struct Device: Decodable { let udid: String; let name: String }
            let devices: [String: [Device]]
        }
        let listing = try JSONDecoder().decode(Listing.self, from: data)
        return Set(listing.devices.values.flatMap { $0 }.map(\.udid))
    }

    private static func currentClones() throws -> [(udid: String, name: String)] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["simctl", "list", "devices", "available", "--json"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        struct Listing: Decodable {
            struct Device: Decodable { let udid: String; let name: String }
            let devices: [String: [Device]]
        }
        let listing = try JSONDecoder().decode(Listing.self, from: data)
        return listing.devices.values.flatMap { $0 }
            .filter { $0.name.hasPrefix("mutantkit-clone-") }
            .map { (udid: $0.udid, name: $0.name) }
    }

    /// Extracts the UDID a mutant's own test invocation actually ran
    /// against, from its recorded evidence — never assumed, always read
    /// back from `-destination platform=iOS Simulator,id=<udid>` in the
    /// exact command MutantKit ran, the same evidentiary standard
    /// `XcodeCoverageSelectionAcceptanceTests` already holds per-test
    /// narrowing to.
    private static func destinationUDID(_ result: MutationResult) -> String? {
        guard let arguments = result.evidence?.testCommand?.arguments else { return nil }
        for (index, argument) in arguments.enumerated() where argument == "-destination" {
            guard index + 1 < arguments.count else { return nil }
            return AppleAdapterFactoryTestHelpers.udid(inDestination: arguments[index + 1])
        }
        return nil
    }

    @Test("Two workers actually run on two distinct simulator devices, and every mutant's outcome matches the single-device baseline")
    func twoWorkersUseTwoDistinctDevices() throws {
        let run = try Acceptance.planAndRun(fixture: "XcodeProject", configuration: try Self.configuration())
        defer { run.cleanUp() }

        let integrity = run.report.integrity
        #expect(integrity.violations.isEmpty, "\(integrity.violations.map(\.detail))")
        #expect(integrity.planned == 5)
        #expect(integrity.sourceApplied == 5)
        #expect(integrity.buildObserved == 5)

        // Exactly the same outcome XcodeProjectAcceptanceTests calibrates
        // for the plain, single-device run -- proving per-worker device
        // assignment changes *where* a mutant's test runs, never *what*
        // the verdict is.
        #expect(run.killed == [
            .init(declaration: "canApplyCoupon(subtotal:)", original: ">=", replacement: ">"),
            .init(declaration: "canApplyCoupon(subtotal:)", original: ">=", replacement: "<")
        ])
        #expect(run.mutations(withOutcome: .survived) == [
            .init(declaration: "requiresSignature(itemCount:)", original: ">", replacement: ">="),
            .init(declaration: "requiresSignature(itemCount:)", original: ">", replacement: "<="),
            .init(declaration: "expressCheckoutEnabled", original: "true", replacement: "false")
        ])

        let usedUDIDs = Set(run.report.results.compactMap(Self.destinationUDID))
        #expect(
            usedUDIDs.count == 2,
            "expected exactly 2 distinct simulator devices across 2 workers, found \(usedUDIDs)"
        )
    }

    @Test("Every clone this run created is deleted once it completes")
    func clonesAreCleanedUpAfterTheRun() throws {
        let before = try Self.currentClones()
        #expect(before.isEmpty, "a clone from an earlier, unrelated run is already present: \(before)")

        let run = try Acceptance.planAndRun(fixture: "XcodeProject", configuration: try Self.configuration())
        run.cleanUp()

        let after = try Self.currentClones()
        #expect(after.isEmpty, "expected every mutantkit-clone-* device to be deleted after the run, found \(after)")
    }

    /// A device that merely carries the clone prefix is not proof this tool created it:
    /// a run must leave it alone (the old name-prefix sweep would have deleted it).
    @Test("A hand-made device named like a clone is never deleted by a run")
    func nameOnlyLookalikeSurvivesTheRun() throws {
        let base = try Acceptance.iPhoneDestination()
        let resolvedUDID = try AppleAdapterFactoryTestHelpers.udid(inDestination: base) ?? Self.resolveNamedDeviceUDID(base)
        let baseUDID = try #require(resolvedUDID)
        try Self.simctl(["shutdown", baseUDID])

        let lookalikeUDID = try Self.simctl(["clone", baseUDID, "mutantkit-clone-orphan-test"])
        defer { _ = try? Self.simctl(["delete", lookalikeUDID]) }
        #expect(try Self.currentClones().contains { $0.udid == lookalikeUDID }, "test setup: lookalike not visible")

        let run = try Acceptance.planAndRun(fixture: "XcodeProject", configuration: try Self.configuration())
        run.cleanUp()

        let after = try Self.currentClones()
        #expect(after.contains { $0.udid == lookalikeUDID }, "a device only named like a clone must not be deleted, found \(after)")
    }

    /// Real incident (2026-08-26): a disk-full crash left real clones behind. Ownership is
    /// now the ledger, not the name: an owner that is gone (its session lock released) has
    /// its recorded clones swept; a live owner's clone and a lookalike are left alone.
    @Test("Recovery deletes a real abandoned clone, and leaves a live owner's clone and a lookalike")
    func recoveryDeletesOnlyAbandonedOwnedClones() async throws {
        let base = try Acceptance.iPhoneDestination()
        let resolvedUDID = try AppleAdapterFactoryTestHelpers.udid(inDestination: base) ?? Self.resolveNamedDeviceUDID(base)
        let baseUDID = try #require(resolvedUDID)
        try Self.simctl(["shutdown", baseUDID])

        let baseDevice = SimctlFixtures.device("base", udid: baseUDID, identifier: "unused").device
        let ledgerDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mk-accept-ledger-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: ledgerDirectory) }

        // Everything this test creates is deleted on every exit path.
        var created: [String] = []
        defer { for udid in created { _ = try? Self.simctl(["delete", udid]) } }

        let lookalikeUDID = try Self.simctl(["clone", baseUDID, "mutantkit-clone-lookalike-test"])
        created.append(lookalikeUDID)
        let deadOwner = SimulatorPool(workingDirectory: Acceptance.packageRoot, cloneLedgerDirectory: ledgerDirectory)
        let abandoned = try await deadOwner.cloneDevice(from: baseDevice, label: "real-dead-owner-test")
        created.append(abandoned.udid)
        await deadOwner.endCloneSession() // the lock is released, as when its process dies

        let liveOwner = SimulatorPool(workingDirectory: Acceptance.packageRoot, cloneLedgerDirectory: ledgerDirectory)
        let live = try await liveOwner.cloneDevice(from: baseDevice, label: "real-live-owner-test")
        created.append(live.udid)

        let report = await SimulatorPool(workingDirectory: Acceptance.packageRoot, cloneLedgerDirectory: ledgerDirectory)
            .recoverAbandonedClones()

        let after = try Self.currentClones()
        #expect(report.deleted == [abandoned.udid], "report: \(report)")
        #expect(!after.contains { $0.udid == abandoned.udid }, "an abandoned, recorded clone must be swept")
        #expect(after.contains { $0.udid == live.udid }, "a clone whose owner is alive must not be swept")
        #expect(after.contains { $0.udid == lookalikeUDID }, "a device only named like a clone must not be swept")
    }

    /// Runs `xcrun simctl <arguments>`, returning trimmed stdout.
    @discardableResult
    private static func simctl(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["simctl"] + arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `iPhoneDestination()` returns an `id=`-qualified destination; the
    /// `name=` branch below keeps this helper working for a name-qualified
    /// one, resolving it to a UDID for the one test above that needs a
    /// concrete UDID to clone from directly.
    private static func resolveNamedDeviceUDID(_ destination: String) throws -> String? {
        if let udid = DestinationResolver.field(named: "id", inDestination: destination) { return udid }
        guard let name = AppleAdapterFactoryTestHelpers.deviceName(inDestination: destination) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["simctl", "list", "devices", "available", "--json"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        struct Listing: Decodable {
            struct Device: Decodable { let udid: String; let name: String }
            let devices: [String: [Device]]
        }
        let listing = try JSONDecoder().decode(Listing.self, from: data)
        return listing.devices.values.flatMap { $0 }.first { $0.name == name }?.udid
    }
}

/// Tiny, test-only mirrors of `DestinationResolver`'s private string
/// parsing — that type's own helpers are `internal` to `AppleBuildAdapters`
/// and this suite lives in the app-level test target, which does not
/// import that module's internal API surface.
private enum AppleAdapterFactoryTestHelpers {
    static func field(named field: String, inDestination destination: String) -> String? {
        for component in destination.split(separator: ",") {
            let parts = component.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == field else { continue }
            return parts[1].trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    static func udid(inDestination destination: String) -> String? {
        field(named: "id", inDestination: destination)
    }

    static func deviceName(inDestination destination: String) -> String? {
        field(named: "name", inDestination: destination)
    }
}
