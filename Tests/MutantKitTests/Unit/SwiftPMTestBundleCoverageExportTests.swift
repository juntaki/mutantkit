@testable import AppleBuildAdapters
import Foundation
import MutationExecution
import Testing

@Suite("SwiftPM test bundle coverage export")
struct SwiftPMTestBundleCoverageExportTests {
    private func makeProducts(bundles: [String]) throws -> URL {
        let root = TestTemp.root.appendingPathComponent("mutantkit-bundles-\(UUID().uuidString)")
        for bundle in bundles {
            let macOS = root.appendingPathComponent("\(bundle).xctest/Contents/MacOS", isDirectory: true)
            try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
            try Data().write(to: macOS.appendingPathComponent(bundle))
        }
        // Things that are not test bundles must be ignored.
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("Other.framework/Contents/MacOS", isDirectory: true), withIntermediateDirectories: true
        )
        try Data().write(to: root.appendingPathComponent("loose-file"))
        return root
    }

    @Test("Every test bundle's executable is found, in path order, and nothing else")
    func findsEveryBundle() throws {
        let root = try makeProducts(bundles: ["ZetaTests", "AlphaTests"])
        defer { try? FileManager.default.removeItem(at: root) }

        let found = SwiftPMTestBundleCoverageExport.testBundleInventory(in: root)?.executables ?? []
        #expect(found.map { $0.lastPathComponent } == ["AlphaTests", "ZetaTests"])
        #expect(found.allSatisfy { $0.path.contains(".xctest/Contents/MacOS/") })
    }

    @Test("The first bundle is the positional binary and each other bundle is an -object")
    func exportArgumentsListEveryBundle() {
        let profile = URL(fileURLWithPath: "/p/default.profdata")
        let bundles = ["/b/A", "/b/B", "/b/C"].map { URL(fileURLWithPath: $0) }

        #expect(SwiftPMTestBundleCoverageExport.exportArguments(profileData: profile, executables: bundles) == [
            "llvm-cov", "export", "-skip-functions", "-format=text", "-instr-profile=/p/default.profdata", "/b/A",
            "-object", "/b/B", "-object", "/b/C"
        ])
        #expect(SwiftPMTestBundleCoverageExport.exportArguments(profileData: profile, executables: []).isEmpty)
    }

    @Test("An export deserialized once answers both the names-a-file check and the line parse, as the Data entry points do")
    func singleParseMatchesDataEntryPoints() throws {
        let json = #"""
        {"type":"llvm.coverage.json.export","version":"3.0.1","data":[{"files":[{"filename":"/w/Sources/X.swift",
        "segments":[[1,1,2,true,true,false],[2,1,0,false,false,false]]}]}]}
        """#
        let data = Data(json.utf8)
        let document = try JSONSerialization.jsonObject(with: data)
        let root = URL(fileURLWithPath: "/w")
        #expect(SwiftPMTestBundleCoverageExport.namesAFile(document: document) == SwiftPMTestBundleCoverageExport.namesAFile(data))
        #expect(SwiftPMTestBundleCoverageExport.namesAFile(document: document))
        guard case let .parsed(executed, mapped) = SourceCoverageReader.parseDetailedOutcome(document: document, projectRoot: root),
              case let .parsed(executedData, mappedData) = SourceCoverageReader.parseDetailedOutcome(data, projectRoot: root)
        else { Issue.record("export did not parse"); return }
        #expect(executed == executedData && mapped == mappedData)
        #expect(executed["Sources/X.swift"] == [1, 2])
        #expect(!SwiftPMTestBundleCoverageExport.namesAFile(document: nil))
        #expect(!SwiftPMTestBundleCoverageExport.namesAFile(document: try JSONSerialization.jsonObject(
            with: Data(#"{"data":[{"files":[]}]}"#.utf8)
        )))
        // The shape `-skip-functions` produces has no `functions` or `totals` key.
        #expect(!json.contains("functions") && !json.contains("totals"))
        guard case .malformed = SourceCoverageReader.parseDetailedOutcome(document: nil, projectRoot: root),
              case .malformed = SourceCoverageReader.parseDetailedOutcome(
                  document: try JSONSerialization.jsonObject(with: Data(#"{"type":"llvm.coverage.json.export","data":[{}]}"#.utf8)),
                  projectRoot: root
              )
        else { Issue.record("malformed export did not fail closed"); return }
    }

    @Test("With fewer than two bundles an earlier export is removed and none is written")
    func staleExportIsRemovedWhenNotNeeded() async throws {
        let root = try makeProducts(bundles: ["OnlyTests"])
        defer { try? FileManager.default.removeItem(at: root) }
        let codecov = root.appendingPathComponent("codecov", isDirectory: true)
        try FileManager.default.createDirectory(at: codecov, withIntermediateDirectories: true)
        let stale = codecov.appendingPathComponent(SwiftPMTestBundleCoverageExport.outputFileName)
        try Data("stale".utf8).write(to: stale)

        let outcome = await SwiftPMTestBundleCoverageExport.refresh(productsDirectory: root, codecovDirectory: codecov)

        #expect(outcome == .notNeeded(skippedBundles: []))
        #expect(!FileManager.default.fileExists(atPath: stale.path), "a stale export would be merged into this run's coverage")
    }

    private func codecovDirectory(in root: URL, withProfile: Bool = true) throws -> URL {
        let codecov = root.appendingPathComponent("codecov", isDirectory: true)
        try FileManager.default.createDirectory(at: codecov, withIntermediateDirectories: true)
        if withProfile { try Data().write(to: codecov.appendingPathComponent("default.profdata")) }
        return codecov
    }

    @Test("A complete export of every bundle is written and reported as exported")
    func completeExportIsWritten() async throws {
        let root = try makeProducts(bundles: ["ATests", "BTests"])
        defer { try? FileManager.default.removeItem(at: root) }
        let codecov = try codecovDirectory(in: root)

        let outcome = await SwiftPMTestBundleCoverageExport.refresh(
            productsDirectory: root, codecovDirectory: codecov, run: { _, _ in result(output: "{\"ok\":1}") }
        )

        #expect(outcome == .exported(skippedBundles: []))
        let written = try Data(contentsOf: codecov.appendingPathComponent(SwiftPMTestBundleCoverageExport.outputFileName))
        #expect(String(decoding: written, as: UTF8.self) == "{\"ok\":1}")
    }

    @Test("An export restricted to files lists them after the bundles, and one that names none of them is repeated without the restriction")
    func restrictedExportMustNameAFile() async throws {
        let profile = URL(fileURLWithPath: "/p/default.profdata")
        let bundles = ["/b/A", "/b/B"].map { URL(fileURLWithPath: $0) }
        let sources = ["/w/Sources/X.swift"].map { URL(fileURLWithPath: $0) }
        #expect(SwiftPMTestBundleCoverageExport.exportArguments(profileData: profile, executables: bundles, sources: sources) == [
            "llvm-cov", "export", "-skip-functions", "-format=text", "-instr-profile=/p/default.profdata", "/b/A", "-object", "/b/B",
            "/w/Sources/X.swift"
        ])

        let root = try makeProducts(bundles: ["ATests", "BTests"])
        defer { try? FileManager.default.removeItem(at: root) }
        let codecov = try codecovDirectory(in: root)

        // Nothing named: the export is repeated without the restriction, whose answer is complete.
        let runs = ArgumentsBox()
        let empty = await SwiftPMTestBundleCoverageExport.refresh(
            productsDirectory: root, codecovDirectory: codecov, sources: sources,
            run: { args, _ in
                await runs.set(args)
                return args.contains("/w/Sources/X.swift") ? result(output: "{\"data\":[{\"files\":[]}]}") : result(output: "{\"full\":1}")
            }
        )
        #expect(empty == .exported(skippedBundles: []), "no map may be lost because the filter matched nothing")
        #expect(await !runs.value.contains("/w/Sources/X.swift"), "the last export is the unrestricted one")
        let written = try Data(contentsOf: codecov.appendingPathComponent(SwiftPMTestBundleCoverageExport.outputFileName))
        #expect(String(decoding: written, as: UTF8.self) == "{\"full\":1}")
        let named = await SwiftPMTestBundleCoverageExport.refresh(
            productsDirectory: root, codecovDirectory: codecov, sources: sources,
            run: { _, _ in result(output: "{\"data\":[{\"files\":[{\"filename\":\"/w/Sources/X.swift\"}]}]}") }
        )
        #expect(named == .exported(skippedBundles: []))
    }

    @Test("A leftover bundle with no executable is skipped and named; the others are still exported")
    func strayBundleIsSkippedNotFatal() async throws {
        let root = try makeProducts(bundles: ["ATests", "BTests"])
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("GhostTests.xctest/Contents/MacOS", isDirectory: true), withIntermediateDirectories: true
        )
        let codecov = try codecovDirectory(in: root)
        let arguments = ArgumentsBox()

        let outcome = await SwiftPMTestBundleCoverageExport.refresh(
            productsDirectory: root, codecovDirectory: codecov, run: { args, _ in await arguments.set(args); return result() }
        )

        #expect(outcome == .exported(skippedBundles: ["GhostTests.xctest"]))
        let exported = await arguments.value
        #expect(!exported.contains { $0.contains("GhostTests") }, "the skipped bundle must not be exported")
        #expect(exported.contains { $0.hasSuffix("ATests") } && exported.contains { $0.hasSuffix("BTests") })
    }

    @Test("A bundle with files under another name, or no Contents/MacOS at all, is classified apart")
    func inventoryDistinguishesEmptyFromUnidentified() throws {
        let root = try makeProducts(bundles: ["ATests"])
        defer { try? FileManager.default.removeItem(at: root) }
        let renamed = root.appendingPathComponent("RenamedTests.xctest/Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: renamed, withIntermediateDirectories: true)
        try Data().write(to: renamed.appendingPathComponent("SomethingElse"))
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("BareTests.xctest", isDirectory: true), withIntermediateDirectories: true
        )

        let inventory = try #require(SwiftPMTestBundleCoverageExport.testBundleInventory(in: root))

        #expect(inventory.executables.map(\.lastPathComponent) == ["ATests"])
        #expect(inventory.emptyBundles.map(\.lastPathComponent) == ["BareTests.xctest"])
        #expect(inventory.unreadableBundles.map(\.lastPathComponent) == ["RenamedTests.xctest"])
    }

    @Test("A bundle whose Contents/MacOS cannot be listed is unidentified, not empty")
    func permissionDeniedBundleIsUnidentified() throws {
        let root = try makeProducts(bundles: ["ATests"])
        let locked = root.appendingPathComponent("LockedTests.xctest/Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: root)
        }

        let inventory = try #require(SwiftPMTestBundleCoverageExport.testBundleInventory(in: root))

        #expect(inventory.emptyBundles.isEmpty)
        #expect(inventory.unreadableBundles.map(\.lastPathComponent) == ["LockedTests.xctest"])
    }

    @Test("A bundle that may hold an executable under another name makes the export incomplete")
    func unidentifiedBundleIsIncomplete() async throws {
        let root = try makeProducts(bundles: ["ATests", "BTests"])
        defer { try? FileManager.default.removeItem(at: root) }
        let renamed = root.appendingPathComponent("RenamedTests.xctest/Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: renamed, withIntermediateDirectories: true)
        try Data().write(to: renamed.appendingPathComponent("SomethingElse"))
        let codecov = try codecovDirectory(in: root)
        let ran = RanFlag()

        let outcome = await SwiftPMTestBundleCoverageExport.refresh(
            productsDirectory: root, codecovDirectory: codecov, run: { _, _ in await ran.set(); return result() }
        )

        guard case let .incomplete(reason) = outcome else { Issue.record("expected incomplete, got \(outcome)"); return }
        #expect(reason.contains("RenamedTests.xctest"))
        #expect(await !ran.value)
    }

    @Test("One real bundle plus a leftover one needs no all-bundles export and is not incomplete")
    func strayBundleInSingleBundlePackage() async throws {
        let root = try makeProducts(bundles: ["OnlyTests"])
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("GhostTests.xctest", isDirectory: true), withIntermediateDirectories: true
        )
        let codecov = try codecovDirectory(in: root)
        let ran = RanFlag()

        let outcome = await SwiftPMTestBundleCoverageExport.refresh(
            productsDirectory: root, codecovDirectory: codecov, run: { _, _ in await ran.set(); return result() }
        )

        #expect(outcome == .notNeeded(skippedBundles: ["GhostTests.xctest"]))
        #expect(await !ran.value)
    }

    @Test("A failed, truncated or unrunnable export is incomplete and leaves no output file")
    func failedExportIsIncomplete() async throws {
        let root = try makeProducts(bundles: ["ATests", "BTests"])
        defer { try? FileManager.default.removeItem(at: root) }
        let codecov = try codecovDirectory(in: root)
        let output = codecov.appendingPathComponent(SwiftPMTestBundleCoverageExport.outputFileName)
        try Data("stale".utf8).write(to: output)

        let runners: [SwiftPMTestBundleCoverageExport.ExportRunner] = [
            { _, _ in result(exit: 1) },
            { _, _ in result(complete: false) },
            { _, _ in result(output: "") },
            { _, _ in nil }
        ]
        for runner in runners {
            let outcome = await SwiftPMTestBundleCoverageExport.refresh(
                productsDirectory: root, codecovDirectory: codecov, run: runner
            )
            guard case .incomplete = outcome else { Issue.record("expected incomplete, got \(outcome)"); continue }
            #expect(!FileManager.default.fileExists(atPath: output.path), "a stale or partial export must not survive")
        }
    }

    @Test("Several bundles with no merged profile are incomplete")
    func missingProfileIsIncomplete() async throws {
        let root = try makeProducts(bundles: ["ATests", "BTests"])
        defer { try? FileManager.default.removeItem(at: root) }
        let codecov = try codecovDirectory(in: root, withProfile: false)

        let outcome = await SwiftPMTestBundleCoverageExport.refresh(
            productsDirectory: root, codecovDirectory: codecov, run: { _, _ in result() }
        )

        guard case .incomplete = outcome else { Issue.record("expected incomplete, got \(outcome)"); return }
    }

    @Test("A previous export that cannot be removed is incomplete")
    func failedRemovalIsIncomplete() async throws {
        let root = try makeProducts(bundles: ["ATests", "BTests"])
        let codecov = try codecovDirectory(in: root)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codecov.path)
            try? FileManager.default.removeItem(at: root)
        }
        try Data("stale".utf8).write(to: codecov.appendingPathComponent(SwiftPMTestBundleCoverageExport.outputFileName))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: codecov.path)

        let outcome = await SwiftPMTestBundleCoverageExport.refresh(
            productsDirectory: root, codecovDirectory: codecov, run: { _, _ in result() }
        )

        guard case .incomplete = outcome else { Issue.record("expected incomplete, got \(outcome)"); return }
    }

    @Test("A products directory that cannot be listed is incomplete, not zero bundles")
    func unlistableProductsDirectoryIsIncomplete() async throws {
        let missing = TestTemp.root.appendingPathComponent("mutantkit-none-\(UUID().uuidString)")

        let outcome = await SwiftPMTestBundleCoverageExport.refresh(
            productsDirectory: missing, codecovDirectory: missing.appendingPathComponent("codecov"), run: { _, _ in result() }
        )

        guard case .incomplete = outcome else { Issue.record("expected incomplete, got \(outcome)"); return }
    }
}

private actor ArgumentsBox {
    private(set) var value: [String] = []
    func set(_ arguments: [String]) { value = arguments }
}

private actor RanFlag {
    private(set) var value = false
    func set() { value = true }
}

private func result(exit: Int32 = 0, output: String = "{}", complete: Bool = true) -> ProcessResult {
    ProcessResult(
        exitCode: exit, standardOutput: Data(output.utf8), standardError: Data(), durationSeconds: 0.1,
        timedOut: false, terminatingSignal: nil, outputComplete: complete
    )
}
