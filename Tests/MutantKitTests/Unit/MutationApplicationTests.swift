import Foundation
@testable import MutationExecution
import MutationModel
@testable import SwiftFrontend
import Testing

/// Applying a mutation is a byte splice and nothing more. These tests pin down
/// that it stays that way: exactly the planned bytes change, the result is still
/// a Swift program, and a source that has moved on gets a refusal instead of a
/// corrupted file.
@Suite("Mutation application")
struct MutationApplicationTests {
    private static let source = """
    struct Cart {
        var isOpen = true

        func isReady() -> Bool { return true }
    }
    """

    @Test("Applying changes only the bytes inside the planned range")
    func onlyTheMutatedRangeChanges() throws {
        let data = Data(Self.source.utf8)
        let points = try discover(Self.source, path: "Sources/Cart.swift", using: Operators.boolLiteral)

        for point in points {
            let applied = try MutationApplication.apply(point, to: data)

            let before = [UInt8](data)
            let after = [UInt8](applied.mutatedSource)
            let range = point.utf8Range

            // Everything before the range is untouched.
            #expect(Array(before[0 ..< range.start]) == Array(after[0 ..< range.start]))

            // The replacement occupies exactly the planned range.
            let delta = point.replacementText.utf8.count - point.originalText.utf8.count
            let replaced = Array(after[range.start ..< range.end + delta])
            #expect(replaced == Array(point.replacementText.utf8))

            // Everything after the range is untouched, allowing for the shift the
            // splice itself introduced.
            #expect(Array(before[range.end...]) == Array(after[(range.end + delta)...]))
        }
    }

    @Test("The mutated source is still a valid Swift program")
    func mutatedOutputStillParses() throws {
        let data = Data(Self.source.utf8)
        let points = try discover(Self.source, path: "Sources/Cart.swift")

        #expect(!points.isEmpty)
        for point in points {
            let applied = try MutationApplication.apply(point, to: data)
            #expect(
                parsesWithoutError(applied.mutatedSource),
                "\(point.originalText) -> \(point.replacementText) produced source that does not parse"
            )
        }
    }

    /// Refusing is the entire point. A tool that applies to a file it does not
    /// recognise produces either invalid Swift or — far worse — valid Swift that
    /// mutates something nobody planned.
    @Test("Applying to changed source throws instead of corrupting the file")
    func applyingToChangedSourceThrows() throws {
        let points = try discover(Self.source, path: "Sources/Cart.swift", using: Operators.boolLiteral)
        let point = points[0]

        let changed = """
        // An edit that arrived after the plan was written.
        struct Cart {
            var isOpen = true

            func isReady() -> Bool { return true }
        }
        """

        #expect(throws: ApplicationError.self) {
            try MutationApplication.apply(point, to: Data(changed.utf8))
        }

        // And the refusal is diagnosable, not just a thrown error: this is what
        // becomes a `notApplied` result rather than a silent `survived`.
        do {
            _ = try MutationApplication.apply(point, to: Data(changed.utf8))
            Issue.record("expected the anchor to be rejected")
        } catch let error as ApplicationError {
            #expect(error.verification != nil)
            #expect(error.verification?.isValid == false)
            #expect(error.description.contains("Anchor rejected"))
        }
    }

    @Test("Application produces evidence that proves it happened")
    func applicationProducesProof() throws {
        let data = Data(Self.source.utf8)
        let point = try discover(Self.source, path: "Sources/Cart.swift", using: Operators.boolLiteral)[0]

        let applied = try MutationApplication.apply(point, to: data)
        let evidence = applied.evidence

        #expect(evidence.provesSourceApplication)
        #expect(evidence.sourceBeforeHash != evidence.sourceAfterHash)
        #expect(evidence.sourceBeforeHash == ContentHash.of(data))
        #expect(evidence.sourceAfterHash == ContentHash.of(applied.mutatedSource))
        #expect(!evidence.sourceDiff.isEmpty)
        // The before-hash is what the plan anchored against, so evidence and
        // plan can be reconciled without re-reading the file.
        #expect(evidence.sourceBeforeHash == point.sourceFileHash)
    }

    @Test("Writing in place leaves the mutated bytes on disk")
    func applyingInPlaceWritesTheFile() throws {
        let point = try discover(Self.source, path: "Sources/Cart.swift", using: Operators.boolLiteral)[0]

        let url = TestTemp.root
            .appendingPathComponent("apply-\(UUID().uuidString).swift")
        try Data(Self.source.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let applied = try MutationApplication.applyInPlace(point, fileAt: url)
        let onDisk = try Data(contentsOf: url)

        #expect(onDisk == applied.mutatedSource)
        #expect(ContentHash.of(onDisk) == applied.evidence.sourceAfterHash)
    }

    // MARK: - Unicode

    /// Byte offsets and character offsets are not the same number, and a tool
    /// that mixes them up splices into the middle of a multi-byte scalar. The
    /// fixture puts CJK text and emoji ahead of every mutation site so the two
    /// offsets cannot coincide.
    @Test("Multi-byte characters before the site do not move the splice")
    func unicodeBeforeTheSiteDoesNotShiftTheSplice() throws {
        let source = try Fixture.text("UnicodeHeavy")
        let data = Data(source.utf8)
        let points = try discover(source, path: "Sources/UnicodeHeavy.swift")

        #expect(!points.isEmpty)

        for point in points {
            let applied = try MutationApplication.apply(point, to: data)
            let mutated = String(decoding: applied.mutatedSource, as: UTF8.self)

            // A splice at a character offset would land earlier than the byte
            // offset and shred a multi-byte scalar; the round trip through
            // UTF-8 decoding would then not be lossless.
            #expect(Array(mutated.utf8) == [UInt8](applied.mutatedSource))
            #expect(!mutated.unicodeScalars.contains("\u{FFFD}"), "the splice corrupted a multi-byte scalar")
            #expect(parsesWithoutError(applied.mutatedSource))

            // Every multi-byte run in the file is still intact.
            for preserved in ["🎌🍣🍜", "🍣 寿司セット", "特盛り！🍜🍱🎌", "日本語のコメント", "発送済み 📦"] {
                #expect(mutated.contains(preserved), "\(preserved) did not survive the splice")
            }
        }
    }

    /// Derives the expected offset from the raw bytes independently, and proves
    /// the two offsets genuinely disagree for this fixture — otherwise the test
    /// above would pass just as happily on a character-offset implementation.
    @Test("The anchor is a byte offset, not a character offset")
    func anchorsAreByteOffsets() throws {
        let source = try Fixture.text("UnicodeHeavy")
        let points = try discover(source, path: "Sources/UnicodeHeavy.swift", using: Operators.boolLiteral)

        let point = try #require(points.first { $0.originalText == "false" })
        let expectedByteOffset = try #require(utf8Offset(of: "false", in: source))
        #expect(point.utf8Range.start == expectedByteOffset)

        let characterOffset = source.distance(
            from: source.startIndex,
            to: try #require(source.range(of: "false")).lowerBound
        )
        #expect(
            characterOffset != expectedByteOffset,
            "the fixture must contain multi-byte characters before the first site"
        )
    }
}

/// A rewritten source must never carry the whole-second modification time an incremental build recorded for an
/// earlier version of it: the Swift driver on Linux then skips it and the previous mutant's object is linked.
@Suite("Mutation application: rewrites are visible to an incremental build")
struct SourceRewriteTests {
    private static func wholeSecond(_ url: URL) throws -> Double {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try #require(attributes[.modificationDate] as? Date).timeIntervalSince1970.rounded(.down)
    }

    @Test("Two mutants of one file written within one second get different whole-second times")
    func mutantsWrittenInOneSecondGetDifferentSeconds() throws {
        let source = "func f(_ a: Int, _ b: Int) -> Bool { a < b }\n"
        let points = try discover(source, path: "Sources/F.swift", using: Operators.relational)
        #expect(points.count >= 2)
        let url = TestTemp.root.appendingPathComponent("rewrite-\(UUID().uuidString).swift")
        try Data(source.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let pristine = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date

        var seconds: [Double] = []
        for point in points.prefix(4) {
            try MutationApplication.applyInPlace(point, fileAt: url)
            seconds.append(try Self.wholeSecond(url))
            // The restore puts the pristine bytes back with the pristine time, as `WorkspaceManager` does.
            try Data(source.utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: pristine as Any], ofItemAtPath: url.path)
        }
        #expect(Set(seconds).count == seconds.count, "whole-second times: \(seconds)")
    }

    @Test("A stamp is later than the file's previous time and every earlier stamp of the path")
    func stampIsStrictlyLater() {
        let now = Date(timeIntervalSince1970: 2_000_000_000.4)
        let path = "/tmp/stamp-\(UUID().uuidString)"
        let first = SourceRewrite.nextStamp(for: path, previous: nil, now: now)
        #expect(first == 2_000_000_000)
        #expect(SourceRewrite.nextStamp(for: path, previous: nil, now: now) == first + 1)
        #expect(SourceRewrite.nextStamp(for: path, previous: Date(timeIntervalSince1970: 2_000_000_010.9), now: now) == 2_000_000_011)
        #expect(SourceRewrite.nextStamp(for: path + "-other", previous: nil, now: now) == first)
    }
}

/// `CompiledSourceWitness`: whether a build compiled one source, read from the driver's output file maps.
@Suite("CompiledSourceWitness: proof that a build compiled the mutated file")
struct CompiledSourceWitnessTests {
    private let root: URL
    private let source: URL

    init() throws {
        let base = TestTemp.root.appendingPathComponent("witness-\(UUID().uuidString)")
        root = base.appendingPathComponent(".build/x86_64/debug")
        source = base.appendingPathComponent("Sources/Loop/Loop.swift")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Loop.build"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("let a = 1".utf8).write(to: source)
    }

    private func output(_ name: String) -> URL { root.appendingPathComponent("Loop.build/\(name)") }

    private func writeMap(at map: URL, listing listed: URL) throws {
        let entries: [String: Any] = [
            "": ["swift-dependencies": output("primary.swiftdeps").path],
            listed.path: [
                "dependencies": output("Loop.d").path, "diagnostics": output("Loop.dia").path,
                "object": output("Loop.swift.o").path
            ]
        ]
        try FileManager.default.createDirectory(at: map.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: entries).write(to: map)
    }

    /// Writes the file the way the compiler does: a new file renamed over the old one.
    private func rewrite(_ url: URL) throws {
        try Data("\(UUID().uuidString)".utf8).write(to: url, options: .atomic)
    }

    @Test("A compile that rewrote the dependency file but left a byte-identical object is a compile")
    func identicalObjectStillCounts() throws {
        try writeMap(at: output("output-file-map.json"), listing: source)
        for name in ["Loop.d", "Loop.dia", "Loop.swift.o"] { try rewrite(output(name)) }
        let before = CompiledSourceWitness.observe(source: source, buildRoot: root)
        try rewrite(output("Loop.d"))
        #expect(CompiledSourceWitness.finding(source: source, buildRoot: root, since: before) == .compiled)
    }

    @Test("A build that wrote none of the file's outputs did not compile it")
    func untouchedOutputsAreNoCompile() throws {
        try writeMap(at: output("output-file-map.json"), listing: source)
        for name in ["Loop.d", "Loop.dia", "Loop.swift.o"] { try rewrite(output(name)) }
        let before = CompiledSourceWitness.observe(source: source, buildRoot: root)
        #expect(CompiledSourceWitness.finding(source: source, buildRoot: root, since: before) == .notCompiled)
        #expect(throws: BuildFailure.self) {
            try CompiledSourceWitness.requireCompiled(
                source: source, buildRoot: root, since: before,
                command: CommandRecord(executable: "swift", arguments: [], workingDirectory: "/", exitCode: 0, durationSeconds: 0)
            )
        }
    }

    @Test("A first build that produced the outputs compiled the file; with no map at all nothing is proven")
    func firstBuildAndUnknownFile() throws {
        let before = CompiledSourceWitness.observe(source: source, buildRoot: root)
        #expect(CompiledSourceWitness.finding(source: source, buildRoot: root, since: before) == .notCompiled)
        try writeMap(at: output("output-file-map.json"), listing: source)
        try rewrite(output("Loop.d"))
        #expect(CompiledSourceWitness.finding(source: source, buildRoot: root, since: before) == .compiled)
        // A file no compiled target holds is not in the product at all: the hash comparison reports that, the
        // guard does not turn it into an infrastructure failure.
        let other = source.deletingLastPathComponent().appendingPathComponent("Other.swift")
        #expect(CompiledSourceWitness.finding(source: other, buildRoot: root, since: before) == .notInBuild)
    }

    @Test("A listed file of the same name that does not resolve to the mutated one is no proof, not 'not in the build'")
    func sameNameElsewhereIsNotCompiled() throws {
        let elsewhere = root.deletingLastPathComponent().appendingPathComponent("Other/LOOP.swift")
        try writeMap(at: output("output-file-map.json"), listing: elsewhere)
        let before = CompiledSourceWitness.observe(source: source, buildRoot: root)
        try rewrite(output("Loop.d"))
        #expect(CompiledSourceWitness.finding(source: source, buildRoot: root, since: before) == .notCompiled)
    }

    @Test("Every compile of the file must have run: one of two architectures left untouched is no proof")
    func everyCompileMustHaveRun() throws {
        try writeMap(at: output("output-file-map.json"), listing: source)
        let second = root.appendingPathComponent("Arm.build/Objects-normal/arm64/Loop-OutputFileMap.json")
        try FileManager.default.createDirectory(at: second.deletingLastPathComponent(), withIntermediateDirectories: true)
        let armOutputs = second.deletingLastPathComponent()
        let entries: [String: Any] = [source.path: [
            "dependencies": armOutputs.appendingPathComponent("Loop.d").path,
            "object": armOutputs.appendingPathComponent("Loop.o").path
        ]]
        try JSONSerialization.data(withJSONObject: entries).write(to: second)
        for url in [output("Loop.d"), armOutputs.appendingPathComponent("Loop.d")] { try rewrite(url) }
        let before = CompiledSourceWitness.observe(source: source, buildRoot: root)
        try rewrite(output("Loop.d"))
        #expect(CompiledSourceWitness.finding(source: source, buildRoot: root, since: before) == .notCompiled)
        try rewrite(armOutputs.appendingPathComponent("Loop.d"))
        #expect(CompiledSourceWitness.finding(source: source, buildRoot: root, since: before) == .compiled)
    }
}
