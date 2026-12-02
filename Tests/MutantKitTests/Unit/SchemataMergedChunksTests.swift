import Foundation
import MutationExecution
import MutationModel
import MutationPlanner
import SwiftCoreOperators
import SwiftFrontend
import Testing

/// Lowerers whose points do not overlap share one program (one build) instead of one program each, and the
/// per-lowerer programs they were before stay available when the merged one cannot be built.
@Suite("SchemataChunkPlanner: lowerers share a program")
struct SchemataMergedChunksTests {
    private static let backend = SchemataBackendInfo(
        backendID: "swiftpm-process-executor", backendVersion: 1, toolchainHash: "sha256:toolchain", buildArgumentsHash: "sha256:args"
    )
    private static let target = SchemataTargetInfo(projectIdentity: "App.xcodeproj", target: "App", module: "App", product: "App.app")
    private static let path = "Widget.swift"
    private static let source = """
    func flag() -> Bool { true }
    func less(_ a: Int, _ b: Int) -> Bool { a < b }
    func both(_ a: Bool, _ b: Bool) -> Bool { a && b }
    """

    private func points() throws -> [MutationPoint] {
        try [
            BoolLiteralInversionOperator.descriptor.id,
            "swift.core.relational-operator-replacement",
            "swift.core.logical-connector-replacement"
        ].flatMap { try CoreOperatorExpansionTestSupport.discover(Self.source, operatorID: $0, relativePath: Self.path) }
    }

    private func plan(merge: Bool, maxChunkSize: Int = 200) throws -> SchemataChunkPlanResult {
        try SchemataChunkPlanner.plan(
            mutationPlan: makePlan(mutations: points()), registry: SchemataLowererRegistry(),
            sources: [Self.path: Data(Self.source.utf8)], targetInfo: [Self.path: [Self.target]], backend: Self.backend,
            maxChunkSize: maxChunkSize, mergeLowerers: merge
        )
    }

    @Test("Non-overlapping points of different lowerers are one program; a lowerer per program is the old shape")
    func oneProgramInsteadOfOnePerLowerer() throws {
        let separate = try plan(merge: false)
        let merged = try plan(merge: true)
        let lowerers = Set(separate.schemataPlan.entries.compactMap(\.lowererID))
        #expect(lowerers.count == 3)
        #expect(separate.programs.count >= 3)
        // Relational replacement offers two candidates per operator at one token, so those need two waves.
        #expect(merged.programs.count < separate.programs.count)
        #expect(merged.programs.count == 2)
    }

    @Test("Every mutation is embedded once, by its own lowerer, with its own compilation unit")
    func entriesKeepTheirLowerer() throws {
        let separate = try plan(merge: false)
        let merged = try plan(merge: true)
        func lowererByMutation(_ result: SchemataChunkPlanResult) -> [MutationID: String] {
            Dictionary(uniqueKeysWithValues: result.schemataPlan.entries.compactMap { entry in
                entry.lowererID.map { (entry.mutationID, $0) }
            })
        }
        #expect(lowererByMutation(merged) == lowererByMutation(separate))
        let mergedEntries = merged.programs.flatMap(\.entries)
        #expect(Set(mergedEntries.map(\.mutationID)).count == mergedEntries.count)
        #expect(Set(mergedEntries.compactMap(\.selectorToken)).count == mergedEntries.count)
        // Namespace per chunk, dense local indices within it.
        for program in merged.programs {
            let tokens = program.entries.compactMap(\.selectorToken)
            #expect(Set(tokens.map(\.namespace)).count == 1)
            #expect(Set(tokens.map(\.localIndex)) == Set((1 ... tokens.count).map { UInt32($0) }))
        }
    }

    @Test("A merged program declares one descriptor per lowerer in the file and each call site uses its own")
    func descriptorsAreOnePerUnit() throws {
        let merged = try plan(merge: true)
        let program = try #require(merged.programs.first { Set($0.entries.compactMap(\.lowererID)).count == 3 })
        let text = try #require(program.loweredSources.first { $0.relativePath == Self.path }).contents
        let descriptors = text.components(separatedBy: "let __mutantkitUnitDescriptor_").dropFirst().map { String($0.prefix(12)) }
        #expect(Set(descriptors).count == 3)
        #expect(text.components(separatedBy: "func __mutantkitRegisterUnitV3").count == 2, "the shared declarations appear once")
        for suffix in descriptors { #expect(text.contains("__mutantkitIsActiveV3(__mutantkitUnitDescriptor_\(suffix),")) }
    }

    @Test("The same points lower to the same program whatever order the lowerers were registered in")
    func registrationOrderDoesNotMatter() throws {
        let forward = try plan(merge: true)
        let reversed = try SchemataChunkPlanner.plan(
            mutationPlan: makePlan(mutations: points()),
            registry: SchemataLowererRegistry(lowerers: SchemataLowererRegistry.builtIn.reversed()),
            sources: [Self.path: Data(Self.source.utf8)], targetInfo: [Self.path: [Self.target]], backend: Self.backend
        )
        #expect(forward.programs.map(\.sourceEmbeddingID) == reversed.programs.map(\.sourceEmbeddingID))
        #expect(forward.programs.map(\.chunkID) == reversed.programs.map(\.chunkID))
    }

    @Test("A merged program carries the per-lowerer programs; a single-lowerer program does not")
    func perLowererProgramsAreKept() throws {
        let merged = try plan(merge: true)
        let several = try #require(merged.programs.first { Set($0.entries.compactMap(\.lowererID)).count > 1 })
        let replan = try #require(several.perLowererPrograms)
        let fallback = try replan()
        // Each is one lowerer's, covers exactly the merged program's mutations between them, and is final.
        #expect(fallback.count == Set(several.entries.compactMap(\.lowererID)).count)
        #expect(Set(fallback.flatMap(\.entries).map(\.mutationID)) == Set(several.entries.map(\.mutationID)))
        for each in fallback {
            #expect(Set(each.entries.compactMap(\.lowererID)).count == 1)
            #expect(each.perLowererPrograms.map { _ in false } ?? true)
            #expect(each.chunkID != several.chunkID)
        }
        #expect(Set(fallback.map(\.chunkID)).count == fallback.count)
        let separate = try plan(merge: false)
        #expect(separate.programs.allSatisfy { $0.perLowererPrograms.map { _ in false } ?? true })
    }

    @Test("A group whose wave holds one lowerer's points is that lowerer's own program, as before")
    func singleLowererWaveIsUnchanged() throws {
        let separate = try plan(merge: false)
        let merged = try plan(merge: true)
        let mergedByIDs = Dictionary(uniqueKeysWithValues: merged.programs.map { (Set($0.entries.map(\.mutationID)), $0) })
        for program in separate.programs {
            // A per-lowerer program whose points are alone in a merged wave keeps its chunk ID and content.
            if let twin = mergedByIDs[Set(program.entries.map(\.mutationID))] {
                #expect(twin.chunkID == program.chunkID)
                #expect(twin.sourceEmbeddingID == program.sourceEmbeddingID)
            }
        }
    }

    @Test("The merged plan survives the same validation as any other plan")
    func mergedPlanValidates() throws {
        let merged = try plan(merge: true)
        let data = try JSONEncoder().encode(merged.schemataPlan)
        _ = try SchemataPlan.decodeAndValidate(data, against: makePlan(mutations: points()))
    }
}
