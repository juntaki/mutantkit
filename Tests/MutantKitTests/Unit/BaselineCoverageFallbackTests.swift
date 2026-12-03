import Foundation
@testable import MutationExecution
import MutationModel
import Testing

/// A per-test pass leaves the adapter's coverage output holding only what its last run measured. A map that
/// cannot answer "no test reaches this line" (partial) must therefore not be replaced by
/// a whole-suite read of that output: it would call nearly every line uncovered (observed on a Linux run:
/// 77 of 80 mutants scored `noCoverage` in milliseconds).
@Suite("A per-test pass that cannot rule a line out is not replaced by a read of what it left behind")
struct BaselineCoverageFallbackTests {
    private struct Adapter: TestAdapter, TestSelecting, CoverageMeasuring {
        let perTest: PerTestCoverageMap?
        let leftover: CoverageMap
        var survives = false
        var readCoverageSurvivesPerTestPass: Bool { survives }

        func runBaseline(_: BuildArtifact, in _: URL, timeoutSeconds _: Double) async throws -> TestRunResult { fatalError("unused") }
        func runMutant(_: MutationPoint, artifact _: BuildArtifact, in _: URL, timeoutSeconds _: Double) async throws -> TestRunResult {
            fatalError("unused")
        }

        func runMutant(
            _: MutationPoint, artifact _: BuildArtifact, in _: URL, timeoutSeconds _: Double, selectedTests _: Set<TestIdentifier>?
        ) async throws -> TestRunResult { fatalError("unused") }

        func measurePerTestCoverage(artifact _: BuildArtifact, in _: URL, timeoutSeconds _: Double, scope _: Set<String>?,
                                    baselineTestDurations: [String: Double]?) async
            -> PerTestCoverageMap? { perTest }

        func readCoverage(in _: URL, projectRoot _: URL) async -> CoverageMap? { leftover }
    }

    private let test = TestIdentifier(target: "T", qualifiedName: "S/a()")
    private let artifact = BuildArtifact(
        productsDirectory: URL(fileURLWithPath: "/tmp"), productHash: "h", xctestrunPath: nil,
        command: CommandRecord(executable: "/usr/bin/true", arguments: [], workingDirectory: "/")
    )

    private func measure(
        _ perTest: PerTestCoverageMap?, selectCoveringTests: Bool = true, survives: Bool = false
    ) async -> BaselineCoverageMeasurement.Result {
        let leftover = CoverageMap(executedLines: ["A.swift": [1]], source: "leftover", mappedLines: ["A.swift": [1, 2, 3]])
        let measurement = BaselineCoverageMeasurement(
            configuration: Configuration(execution: ExecutionSettings(measureCoverage: true, selectCoveringTests: selectCoveringTests)),
            cache: nil, cacheKey: nil, scope: nil
        )
        return await measurement.measure(
            with: Adapter(perTest: perTest, leftover: leftover, survives: survives), against: artifact,
            in: URL(fileURLWithPath: "/tmp"), projectRoot: URL(fileURLWithPath: "/tmp"), timeoutSeconds: 1, baselineTestDurations: nil
        )
    }

    @Test("A complete map scoped from suites answers coverage itself, not the last unit's output")
    func scopedMapDoesNotFallBackToLeftover() async {
        let scoped = PerTestCoverageMap(
            coveringTests: ["A.swift": [1: [test]]], source: "s", mappedLines: ["A.swift": [1, 2, 3]], isScopedFromSuites: true
        )
        let result = await measure(scoped)
        #expect(result.perTestCoverage != nil)
        #expect(result.coverage?.source == "s")
    }

    @Test("A partial map leaves coverage unknown too")
    func partialMapDoesNotFallBackToLeftover() async {
        let partial = PerTestCoverageMap(
            coveringTests: ["A.swift": [1: [test]]], source: "s", unattributedTests: [TestIdentifier(target: "T", qualifiedName: "S/b()")]
        )
        let result = await measure(partial)
        #expect(result.coverage == nil)
    }

    @Test("A per-test pass that measured nothing leaves coverage unknown as well")
    func failedPassDoesNotFallBackToLeftover() async {
        let result = await measure(nil)
        #expect(result.coverage == nil)
    }

    @Test("With no per-test pass at all the whole-suite read still applies")
    func noPassStillReadsWholeSuite() async {
        let result = await measure(nil, selectCoveringTests: false)
        #expect(result.coverage?.source == "leftover")
    }

    @Test("An adapter whose whole-suite read does not depend on the per-test pass keeps it")
    func independentReadStillApplies() async {
        let partial = PerTestCoverageMap(
            coveringTests: ["A.swift": [1: [test]]], source: "s", unattributedTests: [TestIdentifier(target: "T", qualifiedName: "S/b()")]
        )
        let result = await measure(partial, survives: true)
        #expect(result.coverage?.source == "leftover")
    }
}
