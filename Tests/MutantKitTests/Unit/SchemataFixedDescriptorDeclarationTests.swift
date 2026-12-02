import Foundation
import MutationModel
import MutationPlanner
import SwiftCoreOperators
import SwiftFrontend
import Testing

/// Every chunk of one target must lower the same top-level descriptor declarations for the target's whole mutated
/// file set, so a build directory that already compiled a sibling chunk recompiles only function bodies. Only the
/// embedding ID literal (and the call sites) may differ between chunks.
@Suite("Schemata fixed descriptor declarations")
struct SchemataFixedDescriptorDeclarationTests {
    private static let backend = SchemataBackendInfo(
        backendID: "swiftpm-process-executor", backendVersion: 1, toolchainHash: "sha256:toolchain", buildArgumentsHash: "sha256:args"
    )
    private static let target = SchemataTargetInfo(projectIdentity: "App.xcodeproj", target: "App", module: "App", product: "App.app")

    /// The lines a lowering prepended to one file, with every embedding/unit literal normalized.
    private func skeleton(of file: SchemataSourceFile) -> String {
        let prefix = file.contents.split(separator: "\n", omittingEmptySubsequences: false).prefix(file.prependedLineCount)
        return prefix.joined(separator: "\n").replacingOccurrences(
            of: "\"[0-9a-f]{0,64}\"", with: "\"<ID>\"", options: .regularExpression
        )
    }

    private func twoChunkPrograms() throws -> [SchemataProgram] {
        let sourceA = "func a() -> Bool { true }\n"
        let sourceB = "func b() -> Bool { false }\n"
        let pointsA = try CoreOperatorExpansionTestSupport.discover(
            sourceA, operatorID: BoolLiteralInversionOperator.descriptor.id, relativePath: "A.swift"
        )
        let pointsB = try CoreOperatorExpansionTestSupport.discover(
            sourceB, operatorID: BoolLiteralInversionOperator.descriptor.id, relativePath: "B.swift"
        )
        let plan = makePlan(mutations: pointsA + pointsB)
        let result = try SchemataChunkPlanner.plan(
            mutationPlan: plan, registry: try SchemataLowererRegistry(),
            sources: ["A.swift": Data(sourceA.utf8), "B.swift": Data(sourceB.utf8)],
            targetInfo: ["A.swift": [Self.target], "B.swift": [Self.target]],
            backend: Self.backend, maxChunkSize: 1, mergeLowerers: false
        )
        let programs = result.programs.sorted { $0.chunkID < $1.chunkID }
        try #require(programs.count == 2)
        return programs
    }

    @Test("Sibling chunks of one target lower identical descriptor declarations for every mutated file")
    func siblingChunksShareDeclarations() throws {
        let programs = try twoChunkPrograms()
        let (a, b) = (programs[0], programs[1])
        for path in ["A.swift", "B.swift"] {
            let fileA = try #require(a.loweredSources.first { $0.relativePath == path })
            let fileB = try #require(b.loweredSources.first { $0.relativePath == path })
            #expect(fileA.prependedLineCount == fileB.prependedLineCount, "\(path) prepended line count is chunk independent")
            #expect(fileA.prependedLineCount > 0, "\(path) declares its descriptor in every chunk")
            #expect(skeleton(of: fileA) == skeleton(of: fileB), "\(path) top-level declarations are chunk independent")
        }
    }

    @Test("A unit the chunk embeds nothing in registers an empty embedding ID; the embedding ID stays chunk-specific")
    func embeddingIDStaysChunkSpecificInsideFunctionBody() throws {
        let programs = try twoChunkPrograms()
        #expect(programs[0].sourceEmbeddingID != programs[1].sourceEmbeddingID)
        for program in programs {
            let embedded = Set(program.entries.map { $0.mutationID })
            #expect(embedded.count == 1)
            let withID = program.loweredSources.filter { $0.contents.contains("\"\(program.sourceEmbeddingID)\"") }
            #expect(withID.count == 1, "exactly the file this chunk mutates carries the chunk's embedding ID")
            for file in program.loweredSources where !withID.contains(where: { $0.relativePath == file.relativePath }) {
                #expect(file.contents.contains("\"\".withCString"), "\(file.relativePath) registers an empty embedding ID")
            }
            for file in withID {
                let call = try #require(file.contents.range(of: "\"\(program.sourceEmbeddingID)\".withCString"))
                let fn = try #require(file.contents.range(of: "nonisolated func __mutantkitRegisterThisUnit_"))
                #expect(fn.lowerBound < call.lowerBound, "the ID literal sits inside the non-inlined registration function")
            }
        }
    }
}
