import Foundation
import Testing

/// Guards that every `SwiftCoreOperators` schemata lowerer goes through the
/// ONE shared lowering core (`SchemataLoweringCore`) instead of carrying its
/// own copy of `lower` / `validateAndAssignTokens` / `splice` /
/// `assertInvariants` / `deriveSourceEmbeddingID`. A ninth cloned lowerer, or a
/// scaffold copy creeping back into one of the eight, fails here.
@Suite("SchemataLoweringSharedCoreSource")
struct SchemataLoweringSharedCoreSourceTests {
    private static let sourceDirectory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/SwiftCoreOperators")

    private static let scaffoldMarkers = [
        "validateAndAssignTokens", "deriveSourceEmbeddingID", "assertInvariants", "firstOverlap",
        "struct FileUnit", "struct SplicedFile", "CompilationUnitID.derive", "SHA256Digest"
    ]

    private static func lowererFiles() throws -> [(name: String, text: String)] {
        let names = try FileManager.default.contentsOfDirectory(atPath: sourceDirectory.path)
            .filter { $0.contains("SchemataLowerer") && $0.hasSuffix(".swift") }.sorted()
        return try names.map { ($0, try String(contentsOf: sourceDirectory.appendingPathComponent($0), encoding: .utf8)) }
    }

    @Test("no lowerer file carries a copy of the lowering scaffold")
    func noScaffoldCopies() throws {
        let files = try Self.lowererFiles()
        #expect(files.count >= 8)
        for (name, text) in files {
            for marker in Self.scaffoldMarkers {
                #expect(!text.contains(marker), "\(name) still contains the lowering scaffold marker `\(marker)`")
            }
        }
    }

    @Test("every lowerer type conforms to CoreSchemataLowerer and its lower delegates to the shared core")
    func everyLowererDelegatesToCore() throws {
        let files = try Self.lowererFiles()
        let all = files.map(\.text).joined(separator: "\n")
        let lowererTypes = all.matches(of: /struct (\w+SchemataLowerer): SchemataLowerer/).map { String($0.1) }
        #expect(lowererTypes.count == 8, "expected 8 lowerers, found \(lowererTypes)")
        for type in lowererTypes {
            #expect(all.contains("extension \(type): CoreSchemataLowerer"), "\(type) is not a CoreSchemataLowerer")
        }
        let delegations = all.matches(of: /try SchemataLoweringCore\.lower\(self, chunk, sources: sources\)/).count
        #expect(delegations == lowererTypes.count, "\(delegations) delegations for \(lowererTypes.count) lowerers")
        #expect(all.matches(of: /func lower\(_ chunk: SchemataChunk/).count == lowererTypes.count)
    }
}
