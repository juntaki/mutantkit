@testable import AppleBuildAdapters
import Foundation
import MutationExecution
import Testing

@Suite("TestInventory: complete or explicitly unknown")
struct TestInventoryTests {
    private func result(
        exit: Int32 = 0, timedOut: Bool = false, outputComplete: Bool = true
    ) -> ProcessResult {
        ProcessResult(
            exitCode: exit, standardOutput: Data(), standardError: Data(), durationSeconds: 0,
            timedOut: timedOut, terminatingSignal: nil, outputComplete: outputComplete, cleanupVerified: true
        )
    }

    @Test("A truncated capture is not an inventory, even when every captured line parses")
    func truncatedCaptureIsUnknown() {
        #expect(TestInventory.gate(result(outputComplete: false)) == .outputTruncated)
    }

    @Test("Failure and timeout are enumerationFailed")
    func failuresAreEnumerationFailed() {
        #expect(TestInventory.gate(result(exit: 1)) == .enumerationFailed("did not succeed"))
        #expect(TestInventory.gate(result(timedOut: true)) == .enumerationFailed("timed out"))
    }

    @Test("A clean, complete run passes the gate")
    func cleanRunPasses() {
        #expect(TestInventory.gate(result()) == nil)
    }

    @Test("A valid SwiftPM listing is complete and survives reconciliation with its configured target")
    func validListingIsComplete() {
        let inventory = SwiftPackageMacOSAdapter.parseTestIdentifiers("""
        AppTests.AddTests/testAdd
        AppTests.Suite/check()
        """).reconciled(withConfiguredTargets: ["AppTests"])
        #expect(inventory.tests?.count == 2)
        #expect(inventory.unknownReason == nil)
    }

    @Test("Unknown never exposes a test set, so no consumer can narrow on it")
    func unknownHasNoTests() {
        #expect(TestInventory.unknown(.noTests).tests == nil)
        #expect(TestInventory.complete([]).unknownReason == nil)
    }
}

@Suite("TestInventory: -only-testing selectors")
struct TestInventorySelectorTests {
    private let add = TestIdentifier(target: "AppTests", qualifiedName: "AddTests/testAdd")
    private let carry = TestIdentifier(target: "AppTests", qualifiedName: "AddTests/testAddWithCarry")
    private let sub = TestIdentifier(target: "AppTests", qualifiedName: "SubTests/testSub")
    private let other = TestIdentifier(target: "UITests", qualifiedName: "AddTests/testAdd")

    private func reconciled(_ selectors: [String]) -> TestInventory {
        TestInventory.complete([add, carry, sub, other]).reconciled(withOnlyTestingSelectors: selectors)
    }

    @Test("Target, class and method selectors keep exactly what they select")
    func selectorsScopeByPathComponent() {
        #expect(reconciled([]) == .complete([add, carry, sub, other]))
        #expect(reconciled(["AppTests"]) == .complete([add, carry, sub]))
        #expect(reconciled(["AppTests/AddTests"]) == .complete([add, carry]))
        #expect(reconciled(["AppTests/AddTests/testAdd"]) == .complete([add]))
        #expect(reconciled(["AppTests/AddTests/testAdd()"]) == .complete([add]))
        #expect(reconciled(["AppTests/SubTests", "UITests"]) == .complete([sub, other]))
        #expect(reconciled(["AppTests/AddTests", "AppTests"]) == .complete([add, carry, sub]))
    }

    @Test("A selector that matches no test makes the inventory unknown and is named")
    func unmatchedSelectorIsUnknown() {
        // Components match whole: `Add` is not the class `AddTests`.
        let inventory = reconciled(["AppTests/SubTests", "AppTests/Add"])
        #expect(inventory == .unknown(.configuredTargetsMissing(["AppTests/Add"])))
        #expect(inventory.unknownReason?.description.contains("AppTests/Add") == true)
    }

    @Test("An empty selector selects nothing, and an unknown inventory stays unknown")
    func degenerateInputsStayUnknown() {
        #expect(reconciled([""]) == .unknown(.configuredTargetsMissing([""])))
        #expect(TestInventory.unknown(.noTests).reconciled(withOnlyTestingSelectors: ["AppTests"])
            == .unknown(.noTests))
    }
}

@Suite("XCTestInvocationService: fresh result bundle")
struct FreshResultBundleTests {
    /// Fails `removeItem`, as a bundle that cannot be deleted would.
    private final class RefusingRemoval: FileManager, @unchecked Sendable {
        override func removeItem(at URL: URL) throws {
            throw CocoaError(.fileWriteNoPermission)
        }
    }

    /// Fails `createDirectory`.
    private final class RefusingCreation: FileManager, @unchecked Sendable {
        override func createDirectory(
            at url: URL, withIntermediateDirectories createIntermediates: Bool,
            attributes: [FileAttributeKey: Any]?
        ) throws {
            throw CocoaError(.fileWriteNoPermission)
        }
    }

    private func scratch() throws -> URL {
        let directory = TestTemp.root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @Test("A previous bundle that cannot be removed stops the run instead of being read as its result")
    func failedRemovalIsReported() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundle = directory.appendingPathComponent("r.xcresult")
        try Data().write(to: bundle)

        let failure = XCTestInvocationService.prepareFreshResultBundle(bundle, fileManager: RefusingRemoval())
        #expect(failure?.contains("could not be removed") == true)
    }

    @Test("A result directory that cannot be created is reported")
    func failedCreationIsReported() throws {
        let bundle = TestTemp.root
            .appendingPathComponent(UUID().uuidString).appendingPathComponent("r.xcresult")
        let failure = XCTestInvocationService.prepareFreshResultBundle(bundle, fileManager: RefusingCreation())
        #expect(failure?.contains("could not be created") == true)
    }

    @Test("An old bundle is removed and the path is clear for the new run")
    func oldBundleIsRemoved() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundle = directory.appendingPathComponent("r.xcresult")
        try Data().write(to: bundle)

        #expect(XCTestInvocationService.prepareFreshResultBundle(bundle) == nil)
        #expect(!FileManager.default.fileExists(atPath: bundle.path))
    }

    @Test("A dangling symlink at the bundle path is removed too")
    func danglingSymlinkIsRemoved() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundle = directory.appendingPathComponent("r.xcresult")
        try FileManager.default.createSymbolicLink(
            atPath: bundle.path, withDestinationPath: directory.appendingPathComponent("gone").path
        )

        #expect(XCTestInvocationService.prepareFreshResultBundle(bundle) == nil)
        #expect((try? FileManager.default.attributesOfItem(atPath: bundle.path)) == nil)
    }

    @Test("A path that never existed is fine")
    func absentBundleIsFine() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(XCTestInvocationService.prepareFreshResultBundle(directory.appendingPathComponent("n.xcresult")) == nil)
    }
}

@Suite("XCTestInvocationService: every invocation owns a fresh result bundle")
struct InvocationOwnsFreshBundleTests {
    private final class LaunchLog: @unchecked Sendable {
        var launched = 0
        var bundleExistedAtLaunch: Bool?
    }

    private func service(_ log: LaunchLog, bundle: URL) -> XCTestInvocationService {
        XCTestInvocationService(
            terminationGracePeriodSeconds: 1, resultReader: XCResultAdapter(),
            launch: { _, _, _, _ in
                log.launched += 1
                log.bundleExistedAtLaunch = FileManager.default.fileExists(atPath: bundle.path)
                return ProcessResult(
                    exitCode: 0, standardOutput: Data(), standardError: Data(), durationSeconds: 0,
                    timedOut: false, terminatingSignal: nil, outputComplete: true, cleanupVerified: true
                )
            }
        )
    }

    private func scratch() throws -> URL {
        let directory = TestTemp.root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @Test("A batch whose result directory cannot be created is not launched, and no configuration gets a result")
    func batchWithUnusableDirectoryIsNotLaunched() async throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        // A regular file where the parent directory must be: createDirectory fails.
        let blocker = directory.appendingPathComponent("Results")
        try Data().write(to: blocker)
        let bundle = blocker.appendingPathComponent("batch.xcresult")
        let log = LaunchLog()

        let results = await service(log, bundle: bundle).runBatch(
            arguments: [], resultBundle: bundle, timeoutSeconds: 1,
            configurationTestIdentifiers: ["A": ["T/a"], "B": ["T/b"]], in: directory
        )

        #expect(log.launched == 0)
        #expect(Set(results.keys) == ["A", "B"])
        #expect(results.values.allSatisfy { $0.status == .infrastructureFailure })
        #expect(results.values.allSatisfy { $0.diagnosis.contains("Not launched") })
    }

    @Test("A batch never launches over a leftover bundle at its path")
    func batchRemovesLeftoverBundle() async throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundle = directory.appendingPathComponent("batch.xcresult")
        try Data().write(to: bundle)
        let log = LaunchLog()

        _ = await service(log, bundle: bundle).runBatch(
            arguments: [], resultBundle: bundle, timeoutSeconds: 1,
            configurationTestIdentifiers: ["A": ["T/a"]], in: directory
        )

        #expect(log.launched == 1)
        #expect(log.bundleExistedAtLaunch == false)
    }
}
