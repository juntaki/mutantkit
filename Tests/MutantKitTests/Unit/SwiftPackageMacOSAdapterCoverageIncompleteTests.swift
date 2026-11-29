@testable import AppleBuildAdapters
import Foundation
import MutationExecution
import MutationModel
import Testing

@Suite("SwiftPackageMacOSAdapter.readCoverage with an incomplete or partial bundle export")
struct SwiftPackageMacOSAdapterCoverageIncompleteTests {
    private let adapter = SwiftPackageMacOSAdapter(configuration: Configuration())

    private func makeProducts(bundles: [String], strays: [String] = [], profile: Bool, coverageJSON: Bool) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mutantkit-adapter-cov-\(UUID().uuidString)")
        for bundle in bundles {
            let macOS = root.appendingPathComponent("\(bundle).xctest/Contents/MacOS", isDirectory: true)
            try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
            try Data().write(to: macOS.appendingPathComponent(bundle))
        }
        for stray in strays {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent("\(stray).xctest", isDirectory: true), withIntermediateDirectories: true
            )
        }
        let codecov = root.appendingPathComponent("codecov", isDirectory: true)
        try FileManager.default.createDirectory(at: codecov, withIntermediateDirectories: true)
        if profile { try Data().write(to: codecov.appendingPathComponent("default.profdata")) }
        if coverageJSON {
            let json = """
            {"version":"2.0.1","type":"llvm.coverage.json.export","data":[{"files":[{"filename":"/proj/Sources/Foo.swift",
            "summary":{"lines":{"count":0,"covered":0,"percent":0}},"segments":[[1,1,1,true,true,false],[3,1,0,false,false,false]]}]}]}
            """
            try Data(json.utf8).write(to: codecov.appendingPathComponent("Pkg.json"))
        }
        return root
    }

    @Test("An incomplete all-bundles export makes readCoverage return nil and warn")
    func incompleteExportIsNil() async throws {
        // Two bundles but no merged profile: the export cannot be completed, so SwiftPM's partial
        // file (present here) must not be read.
        let root = try makeProducts(bundles: ["ATests", "BTests"], profile: false, coverageJSON: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = LogBox()

        let map = await adapter.readCoverage(
            productsDirectory: root, projectRoot: URL(fileURLWithPath: "/proj"),
            warnings: CoverageWarningOnce(emit: { log.append($0) })
        )

        #expect(map == nil)
        #expect(log.lines.count == 1)
        #expect(log.lines.first?.contains("coverage is incomplete") == true)
    }

    @Test("A leftover bundle does not disable coverage; the skip is warned once")
    func strayBundleKeepsCoverage() async throws {
        let root = try makeProducts(bundles: ["OnlyTests"], strays: ["GhostTests"], profile: true, coverageJSON: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = LogBox()
        let warnings = CoverageWarningOnce(emit: { log.append($0) })

        for _ in 0 ..< 3 {
            let map = await adapter.readCoverage(
                productsDirectory: root, projectRoot: URL(fileURLWithPath: "/proj"), warnings: warnings
            )
            #expect(map?.executedLines["Sources/Foo.swift"]?.contains(1) == true)
        }

        #expect(log.lines.count == 1, "the same warning repeated per test must be emitted once")
        #expect(log.lines.first?.contains("GhostTests.xctest") == true)
    }
}

private final class LogBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return storage }
    func append(_ line: String) { lock.lock(); storage.append(line); lock.unlock() }
}
