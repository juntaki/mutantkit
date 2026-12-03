@testable import AppleBuildAdapters
import Foundation
import MutationExecution
import MutationModel
@testable import SwiftPMToolchain
import Testing

@Suite("A mutant's selected tests run directly only when swift test would have reported the same outcome")
struct SwiftPMDirectMutantRunnerTests {
    private let bundle = URL(fileURLWithPath: "/p/.build/debug/WidgetsTests.xctest/Contents/MacOS/WidgetsTests")

    private func result(exit: Int32 = 0, timedOut: Bool = false, signal: Int32? = nil, complete: Bool = true) -> ProcessResult {
        ProcessResult(
            exitCode: exit, standardOutput: Data(), standardError: Data(),
            durationSeconds: 0.01, timedOut: timedOut, terminatingSignal: signal, outputComplete: complete
        )
    }

    /// Observed with `swift test --skip-build --parallel --num-workers 1 --filter F --xunit-output X` printing
    /// `CommandLine.arguments` from a test: the helper gets the bundle, swift test's flags in order, the bundle
    /// again and the library.
    @Test("argv is the one swift test hands the helper, one --filter per selected test")
    func argumentsMatchSwiftTest() {
        let report = URL(fileURLWithPath: "/s/x.xml")
        let arguments = SwiftPMDirectMutantRunner.arguments(
            testBundleBinary: bundle, leadingArguments: ["-j", "3"], parallelismFlags: ["--parallel", "--num-workers", "1"],
            filters: ["^A$", "^B$"], report: report
        )
        #expect(arguments == [
            "--test-bundle-path", bundle.path, "-j", "3", "--skip-build", "--xunit-output", "/s/x.xml",
            "--parallel", "--num-workers", "1", "--filter", "^A$", "--filter", "^B$",
            bundle.path, "--testing-library", "swift-testing"
        ])
    }

    /// Observed with strace on Linux (Swift 6.4.2): swift test hands the ELF its own arguments unchanged
    /// (whatever order they were given), then `--testing-library swift-testing`; here in the order `runTests` gives them.
    @Test("on Linux the test ELF gets swift test's arguments and the library, nothing else")
    func linuxArgumentsMatchSwiftTest() {
        let elf = URL(fileURLWithPath: "/p/.build/debug/PPackageTests.xctest")
        let arguments = SwiftPMDirectMutantRunner.arguments(
            testBundleBinary: elf, leadingArguments: ["-j", "3", "--build-system", "native"],
            parallelismFlags: ["--parallel", "--num-workers", "1"], filters: ["^A$"],
            report: URL(fileURLWithPath: "/s/x.xml"), platform: .linux
        )
        #expect(arguments == [
            "-j", "3", "--build-system", "native", "--skip-build", "--xunit-output", "/s/x.xml",
            "--parallel", "--num-workers", "1", "--filter", "^A$", "--testing-library", "swift-testing"
        ])
    }

    @Test("on Linux the launch is the test ELF with the products directory appended to LD_LIBRARY_PATH")
    func linuxLaunch() async throws {
        let directory = TestTemp.root.appendingPathComponent("lx-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let elf = directory.appendingPathComponent("PPackageTests.xctest")
        #expect(await SwiftPMTestingHelper.locate(testBundleBinary: elf, platform: .linux) == .unavailable(
            "the test binary \(elf.path) is not an executable file"
        ))
        try Data("#!/bin/sh\n".utf8).write(to: elf)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: elf.path)
        guard case let .found(launch) = await SwiftPMTestingHelper.locate(testBundleBinary: elf, platform: .linux) else {
            Issue.record("expected the ELF to be launchable")
            return
        }
        #expect(launch.helper == elf)
        #expect(launch.environment["NO_COLOR"] == "1")
        #expect(launch.environment["LD_LIBRARY_PATH"]?.hasSuffix(directory.path) == true)
    }

    @Test("The helper writes the Swift Testing sibling of the requested report, where classify reads it")
    func helperReportIsTheSibling() {
        let requested = URL(fileURLWithPath: "/s/mutantkit-xunit-1.xml")
        #expect(SwiftPMDirectMutantRunner.helperReportPath(requested: requested).path == "/s/mutantkit-xunit-1-swift-testing.xml")
    }

    @Test("Only a timeout or a fully observed exit of 0 or 1 is taken from the direct run")
    func authority() {
        #expect(SwiftPMDirectMutantRunner.isAuthoritative(result(exit: 0)))
        #expect(SwiftPMDirectMutantRunner.isAuthoritative(result(exit: 1)))
        #expect(SwiftPMDirectMutantRunner.isAuthoritative(result(exit: 15, timedOut: true)))
        // swift test reports a trapped helper through its own diagnostic, which the crash confirmation needs.
        #expect(!SwiftPMDirectMutantRunner.isAuthoritative(result(exit: 0, signal: 11)))
        #expect(!SwiftPMDirectMutantRunner.isAuthoritative(result(exit: 2)))
        #expect(!SwiftPMDirectMutantRunner.isAuthoritative(result(exit: 0, complete: false)))
    }

    private func run(_ status: TestRunStatus) -> TestRunResult {
        TestRunResult(
            status: status, summary: nil,
            command: CommandRecording.record(
                executable: "/usr/bin/true", arguments: [], workingDirectory: URL(fileURLWithPath: "/tmp"), result: nil
            ),
            resultArtifactPath: nil, diagnosis: "", cleanupVerified: true
        )
    }

    @Test("A discarded direct run's transcript is gone before the swift test repeat, and a repeat that passes is not scored")
    func repeatClearsEvidenceAndNeverClears() async throws {
        let transcript = TestTemp.root.appendingPathComponent("t-\(UUID().uuidString).bin")
        try Data("startup+hit".utf8).write(to: transcript)
        var sawTranscript = true
        let passed = try await SwiftPackageMacOSAdapter.repeatingDiscardedRun(
            workspace: URL(fileURLWithPath: "/tmp"), remainingSeconds: 5, transcriptPath: transcript.path
        ) { _ in
            sawTranscript = FileManager.default.fileExists(atPath: transcript.path)
            return run(.passed)
        }
        #expect(!sawTranscript)
        #expect(passed.status == .infrastructureFailure)

        let failed = try await SwiftPackageMacOSAdapter.repeatingDiscardedRun(
            workspace: URL(fileURLWithPath: "/tmp"), remainingSeconds: 5, transcriptPath: nil
        ) { _ in run(.failed) }
        #expect(failed.status == .failed)

        let noTime = try await SwiftPackageMacOSAdapter.repeatingDiscardedRun(
            workspace: URL(fileURLWithPath: "/tmp"), remainingSeconds: 0, transcriptPath: nil
        ) { _ in run(.failed) }
        #expect(noTime.status == .infrastructureFailure)
    }
}

@Suite("The developer directory is looked up once per process")
struct DeveloperRootCacheTests {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.lock(); value += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    @Test("A second launch reuses the answer of the first instead of spawning xcode-select again")
    func lookedUpOnce() async {
        // The stub answers with the real developer directory: the answer is cached for the whole process, and a
        // made-up one would break any test running in parallel that launches the helper.
        let real = Process()
        real.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        real.arguments = ["-p"]
        let pipe = Pipe()
        real.standardOutput = pipe
        try? real.run()
        let answer = pipe.fileHandleForReading.readDataToEndOfFile()
        real.waitUntilExit()
        DeveloperRootCache.reset()
        let counter = Counter()
        let runner: ProcessRunner = { _, _, _, _ in
            counter.increment()
            return ProcessResult(
                exitCode: 0, standardOutput: answer, standardError: Data(),
                durationSeconds: 0, timedOut: false, terminatingSignal: nil, outputComplete: true
            )
        }
        let binary = URL(fileURLWithPath: "/p/.build/debug/T.xctest/Contents/MacOS/T")
        _ = await SwiftPMTestingHelper.locate(testBundleBinary: binary, processRunner: runner)
        let afterFirst = counter.count
        _ = await SwiftPMTestingHelper.locate(testBundleBinary: binary, processRunner: runner)
        _ = await SwiftPMTestingHelper.locate(testBundleBinary: binary, processRunner: runner)
        #expect(counter.count == afterFirst)
        #expect(DeveloperRootCache.value != nil)
    }
}
