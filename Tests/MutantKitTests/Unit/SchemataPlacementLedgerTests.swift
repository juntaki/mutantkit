import Foundation
@testable import MutationExecution
import MutationModel
import SwiftCoreOperators
import SwiftFrontend
import Testing

@Suite("SchemataMutationRunner.PlacementLedger")
struct SchemataPlacementLedgerTests {
    private typealias Runner = SchemataMutationRunner

    private let point: MutationPoint

    init() throws {
        point = try #require(try CoreOperatorExpansionTestSupport.discover(
            "func flag() -> Bool { true }\n", operatorID: BoolLiteralInversionOperator.descriptor.id, relativePath: "Widget.swift"
        ).first)
    }

    private func entry(_ target: String) -> SchemataPlanEntry {
        SchemataPlanEntry(
            mutationID: point.id, placement: .embedded(placements: []), conflictGroup: nil,
            projectIdentity: "App.xcodeproj", target: target, module: target, product: "\(target).app"
        )
    }

    private func program(_ targets: String...) -> SchemataProgram {
        SchemataProgram(
            chunkID: "chunk-\(targets.joined())", sourceEmbeddingID: "embedding", loweredSources: [], entries: targets.map(entry)
        )
    }

    private func verified(_ target: String) -> Runner.EntryRunOutcome {
        let ref = PlannedMutationRef.forPoint(point, planID: "plan", workUnitID: "wu")
        let observations = MutationObservations(
            plannedMutation: ref, sourceApplication: nil, build: nil, coverage: nil, test: nil,
            infrastructureFailureDiagnosis: "scripted"
        )
        return .verified(Runner.TargetRecord(
            targetIdentity: Runner.targetIdentity(for: entry(target)),
            record: MutationVerdictVerifier.verify(observations, policy: .permissive),
            durationSeconds: 0, testDurationSeconds: nil
        ))
    }

    private func fallback(_ reason: Runner.SchemataFallbackReason) -> Runner.EntryRunOutcome {
        .isolatedFallback(mutationID: point.id, reason: reason)
    }

    private func violation(_ ledger: Runner.PlacementLedger) -> Runner.PlacementViolation? {
        #expect(throws: Runner.PlacementViolation.self) { _ = try ledger.settlement() }
    }

    private func placement(_ target: String) -> Runner.Placement {
        Runner.Placement(mutationID: point.id, target: Runner.targetIdentity(for: entry(target)))
    }

    @Test("The reason comes from the lowest target that fell back, in either record order", arguments: [false, true])
    func reasonPrecedence(reversed: Bool) throws {
        let chunks = [(program("A"), fallback(.knownUncovered)), (program("B"), fallback(.hangBudgetExceeded))]
        var ledger = try Runner.PlacementLedger(programs: chunks.map(\.0))
        for (program, outcome) in reversed ? chunks.reversed() : chunks {
            ledger.record([outcome], from: program)
        }
        #expect(try ledger.settlement().fallbacks == [point.id: .knownUncovered])
    }

    @Test("An infrastructure reason outranks a lower target's other reason")
    func infrastructureReasonFirst() throws {
        var ledger = try Runner.PlacementLedger(programs: [program("A"), program("B")])
        ledger.record([fallback(.knownUncovered)], from: program("A"))
        ledger.record([fallback(.sharedChunkBuildFailure)], from: program("B"))
        #expect(try ledger.settlement().fallbacks == [point.id: .sharedChunkBuildFailure])
    }

    @Test("A placement's first fallback reason is kept")
    func firstReasonOfOnePlacement() throws {
        var ledger = try Runner.PlacementLedger(programs: [program("A")])
        ledger.record([fallback(.knownUncovered), fallback(.hangBudgetExceeded)], from: program("A"))
        #expect(try ledger.settlement().fallbacks == [point.id: .knownUncovered])
    }

    @Test("A placement nothing reported, with no kill and no fallback, is not scored")
    func missingPlacement() throws {
        var ledger = try Runner.PlacementLedger(programs: [program("A"), program("B")])
        ledger.record([verified("A")], from: program("A"))
        #expect(violation(ledger) == .missingOutcome([placement("B")]))
    }

    @Test("A placement verified twice is rejected")
    func duplicateOutcome() throws {
        var ledger = try Runner.PlacementLedger(programs: [program("A")])
        ledger.record([verified("A"), verified("A")], from: program("A"))
        #expect(violation(ledger) == .duplicateOutcome(placement("A")))
    }

    @Test("An outcome for a placement the chunk does not hold is rejected")
    func foreignOutcome() throws {
        var ledger = try Runner.PlacementLedger(programs: [program("A")])
        ledger.record([verified("B")], from: program("A"))
        #expect(violation(ledger) == .foreignOutcome(point.id, chunkID: "chunk-A"))

        var unplanned = try Runner.PlacementLedger(programs: [program("A")])
        unplanned.record([fallback(.knownUncovered)], from: program("B"))
        #expect(violation(unplanned) == .foreignOutcome(point.id, chunkID: "chunk-B"))
    }

    @Test("A placement planned twice, in two chunks or in one, is rejected before anything runs")
    func plannedTwice() {
        for programs in [[program("A"), program("A")], [program("A", "A")]] {
            #expect(throws: Runner.PlacementViolation.plannedTwice(placement("A"))) {
                _ = try Runner.PlacementLedger(programs: programs)
            }
        }
    }
}
