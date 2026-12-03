import Foundation
import MutationExecution
import MutationModel
import SwiftPMToolchain

extension SwiftPackageMacOSAdapter {
    /// Measures one unit (a test, or a whole suite) of Swift Testing tests without `swift test`: the test bundle's own binary is run through
    /// `swiftpm-testing-helper` with a profile file of its own (`SwiftPMDirectCoverageRunner`), and that
    /// profile is exported against every test bundle, restricted to `scope`, exactly as the serial
    /// measurement exports its merged profile. Plus `ambient`: what every `swift test` run executes.
    ///
    /// `nil` whenever the run cannot be proven to have isolated exactly this test and produced a profile;
    /// the caller then measures the unit the ordinary way, so a declined direct run never costs the unit
    /// its attribution.
    func measureUnitDirectly(
        _ unit: CoverageUnit, target: String, ambient: CoverageMap, workspace: URL, timeoutSeconds: Double, scope: Set<String>?
    ) async -> CoverageMap? {
        guard let expectedTestCount = unit.expectedTestCount else { return nil }
        // Either would put arguments on the serial command line that the direct one does not carry.
        guard configuration.tests.extraArguments.isEmpty, !configuration.tests.parallel else { return nil }
        let products = productsDirectory(in: resolvedWorkspace(workspace)).resolvingSymlinksInPath()
        guard let binary = SwiftPMTestProductResolver.resolve(productsDirectory: products, testTarget: target),
              let exportBinaries = Self.coverageExportBinaries(testBinary: binary, products: products) else { return nil }

        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("mutantkit-direct-coverage-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        guard let toolchain = await SwiftPMCoverageExporter.toolchain(workingDirectory: resolvedWorkspace(workspace)) else {
            return nil
        }
        guard case let .succeeded(outcome) = await SwiftPMDirectCoverageRunner.run(
            testBundleBinary: binary, filter: unit.filter, expectedTestCount: expectedTestCount,
            leadingArguments: jobBudget.swiftArguments(coverage: true) + HostToolchain.buildSystemArguments(),
            workingDirectory: resolvedWorkspace(workspace),
            scratchDirectory: scratch, timeoutSeconds: timeoutSeconds
        ) else { return nil }
        let sources = scope.map { $0.sorted().map { workspace.appendingPathComponent($0) } } ?? []
        guard case let .exported(json) = await SwiftPMCoverageExporter.export(
            profileURL: outcome.profileURL, binaries: exportBinaries, sources: sources, scratchDirectory: scratch,
            timeoutSeconds: ToolBudgets.coverageExportSeconds, toolchain: toolchain
        ) else { return nil }
        // One parse serves both the "names a file" check and the line extraction (the export is megabytes).
        let document = try? JSONSerialization.jsonObject(with: json)
        guard scope == nil || SwiftPMTestBundleCoverageExport.namesAFile(document: document) else { return nil }

        // The export is parsed as it is, not through `SourceCoverageReader.read`: a unit that runs nothing
        // in the mutated files is a legitimate (empty) measurement here, and the ambient coverage added
        // below is what `read` would call "something ran".
        guard case let .parsed(executed, mapped) = SourceCoverageReader.parseDetailedOutcome(
            document: document, projectRoot: workspace
        ) else {
            return nil
        }
        let measured = CoverageMap(executedLines: executed, source: ambient.source, mappedLines: mapped)
        return Self.merged(measured, with: ambient)
    }

    /// The binaries the profile is exported against: every test bundle on macOS (each test target may be its
    /// own bundle), the one test image on Linux. `nil` when a bundle could not be identified.
    static func coverageExportBinaries(
        testBinary: URL, products: URL, platform: HostPlatform = .current
    ) -> [URL]? {
        if platform == .linux { return [testBinary] }
        guard let inventory = SwiftPMTestBundleCoverageExport.testBundleInventory(in: products),
              inventory.unreadableBundles.isEmpty, !inventory.executables.isEmpty else { return nil }
        return inventory.executables
    }

    /// What a `swift test --filter` run executes beyond the selected test: it first lists XCTest tests,
    /// which instantiates every `XCTestCase` subclass, so their initializers (and whatever they reach) run
    /// on every invocation. The direct runner never starts XCTest, so without this a mutant there would
    /// look unreached although every run executes it. Measured once, by a run whose filter selects nothing.
    func measureAmbientCoverage(workspace: URL, timeoutSeconds: Double, scope: Set<String>?) async -> CoverageMap? {
        // A run that did not complete leaves the previous unit's coverage in the directory: not ambient.
        guard (try? await runTests(
            in: workspace, timeoutSeconds: timeoutSeconds, enableCoverage: true, skipBuild: true,
            testFilters: ["^NoSuchTarget\\.NoSuchSuite/none$"]
        )) != nil else { return nil }
        return await readCoverage(
            productsDirectory: productsDirectory(in: resolvedWorkspace(workspace)), projectRoot: workspace, scope: scope
        )
    }

    static func merged(_ map: CoverageMap, with other: CoverageMap) -> CoverageMap {
        func union(_ lhs: [String: Set<Int>], _ rhs: [String: Set<Int>]) -> [String: Set<Int>] {
            lhs.merging(rhs) { $0.union($1) }
        }
        return CoverageMap(
            executedLines: union(map.executedLines, other.executedLines), source: map.source,
            mappedLines: union(map.mappedLines ?? [:], other.mappedLines ?? [:])
        )
    }
}
