import MutationModel
import SwiftFrontend

extension SchemataMutationRunner {
    /// One target placement of one mutation.
    struct Placement: Hashable, Sendable {
        let mutationID: MutationID
        let target: TargetExecutionIdentity
    }

    /// A placement's terminal state; a placement with none has not returned yet.
    enum PlacementState {
        case verified(TargetRecord)
        /// `superseded` is the record a hang-budget overflow withdrew after it had been verified. It still counts
        /// when the MutationID has a kill.
        case fallback(SchemataFallbackReason, superseded: TargetRecord?)

        var record: TargetRecord? {
            switch self {
            case let .verified(record): record
            case let .fallback(_, superseded): superseded
            }
        }
    }

    /// A break in the one-outcome-per-planned-placement contract. Nothing can be scored from such a run.
    enum PlacementViolation: Error, Equatable, CustomStringConvertible {
        case plannedTwice(Placement)
        case foreignOutcome(MutationID, chunkID: String)
        case duplicateOutcome(Placement)
        case missingOutcome([Placement])

        var description: String {
            let detail = switch self {
            case let .plannedTwice(placement): "\(placement) is planned more than once"
            case let .foreignOutcome(id, chunkID): "chunk \(chunkID) reported \(id.rawValue) for a placement it does not hold"
            case let .duplicateOutcome(placement): "\(placement) was verified twice"
            case let .missingOutcome(placements): "no outcome for \(placements)"
            }
            return "schemata placement invariant broken: \(detail)"
        }
    }

    /// What the placements of one run add up to, in `MutationID` order wherever it is a list.
    struct Settlement {
        /// Each scored mutation's verified records, in target-identity order.
        var scored: [[TargetRecord]] = []
        var fallbacks: [MutationID: SchemataFallbackReason] = [:]
        /// Only a partial settlement: mutations with a planned placement that never settled.
        var unexecuted: [MutationID] = []
    }

    /// Every planned placement and the one terminal state it reached: the only record of what chunks returned,
    /// read both by a running chunk's hang-budget overflow and by the final aggregation.
    struct PlacementLedger {
        private var expected: [MutationID: Set<TargetExecutionIdentity>] = [:]
        private var states: [Placement: PlacementState] = [:]
        private var violation: PlacementViolation?

        /// Throws, before anything is built, for programs that plan a placement twice.
        init(programs: [SchemataProgram]) throws {
            for program in programs {
                for entry in program.entries where entry.isEmbedded {
                    let target = SchemataMutationRunner.targetIdentity(for: entry)
                    if !expected[entry.mutationID, default: []].insert(target).inserted {
                        throw PlacementViolation.plannedTwice(Placement(mutationID: entry.mutationID, target: target))
                    }
                }
            }
        }

        /// Records what one chunk returned. A chunk holds at most one placement per `MutationID`, which is what
        /// identifies the placement of a fallback outcome.
        mutating func record(_ outcomes: [EntryRunOutcome], from program: SchemataProgram) {
            var own: [MutationID: TargetExecutionIdentity] = [:]
            for entry in program.entries where entry.isEmbedded {
                own[entry.mutationID] = SchemataMutationRunner.targetIdentity(for: entry)
            }
            for outcome in outcomes {
                let id = outcome.mutationID
                guard let target = own[id], expected[id]?.contains(target) == true else {
                    violation = violation ?? .foreignOutcome(id, chunkID: program.chunkID)
                    continue
                }
                let placement = Placement(mutationID: id, target: target)
                switch (states[placement], outcome) {
                case let (nil, .verified(record)) where record.targetIdentity == target:
                    states[placement] = .verified(record)
                case let (nil, .isolatedFallback(_, reason)):
                    states[placement] = .fallback(reason, superseded: nil)
                case let (.verified(record), .isolatedFallback(_, reason)):
                    states[placement] = .fallback(reason, superseded: record)
                case (.fallback, .isolatedFallback):
                    break // the first reason is the cause; a later overflow adds nothing
                case (nil, .verified):
                    violation = violation ?? .foreignOutcome(id, chunkID: program.chunkID)
                case (_, .verified):
                    violation = violation ?? .duplicateOutcome(placement)
                }
            }
        }

        /// Records what a cancelled chunk settled before the cancel. Only a MutationID with a single planned
        /// placement is kept: a hang-budget overflow can still withdraw a seen placement while a sibling is
        /// outstanding, so a multi-placement record of an in-flight chunk is not final.
        mutating func recordRetained(_ outcomes: [EntryRunOutcome], from program: SchemataProgram) {
            // An unplanned MutationID is kept too, so `record` still reports it as foreign.
            record(outcomes.filter { (expected[$0.mutationID]?.count ?? 1) == 1 }, from: program)
        }

        /// Whether some other planned placement of `mutationID` has not returned yet.
        func awaitsSibling(of mutationID: MutationID, besides target: TargetExecutionIdentity) -> Bool {
            (expected[mutationID] ?? []).contains {
                $0 != target && states[Placement(mutationID: mutationID, target: $0)] == nil
            }
        }

        /// A kill in any placement scores the mutation from every record it has, whatever the others did.
        /// Otherwise any fallback sends the whole `MutationID` to isolated mode, with the reason of the lowest
        /// target identity that fell back, an infrastructure reason (which a qualification run never tolerates)
        /// ahead of any other; otherwise every planned placement must be verified.
        func settlement() throws -> Settlement {
            if let violation { throw violation }
            var result = Settlement()
            for (mutationID, targets) in expected.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                let placements = targets.sorted().map { Placement(mutationID: mutationID, target: $0) }
                let records = placements.compactMap { states[$0]?.record }
                if !records.contains(where: { $0.record.outcome.isKilled }) {
                    let reasons = placements.compactMap { placement -> SchemataFallbackReason? in
                        guard case let .fallback(reason, _) = states[placement] else { return nil }
                        return reason
                    }
                    if let reason = reasons.first(where: \.isInfrastructure) ?? reasons.first {
                        result.fallbacks[mutationID] = reason
                        continue
                    }
                    let missing = placements.filter { states[$0] == nil }
                    if !missing.isEmpty { throw PlacementViolation.missingOutcome(missing) }
                }
                result.scored.append(records)
            }
            return result
        }

        /// What a cancelled run settled: a MutationID whose every planned placement reached a terminal state is
        /// settled by the normal rules; one with any placement missing was not executed, even if another placement
        /// killed it (its per-target evidence would be incomplete). `unexecuted` lists those, and nothing here
        /// throws `missingOutcome`: missing is expected. A recording violation still throws.
        func partialSettlement() throws -> Settlement {
            if let violation { throw violation }
            var result = Settlement()
            for (mutationID, targets) in expected.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                let placements = targets.sorted().map { Placement(mutationID: mutationID, target: $0) }
                guard placements.allSatisfy({ states[$0] != nil }) else {
                    result.unexecuted.append(mutationID)
                    continue
                }
                let records = placements.compactMap { states[$0]?.record }
                if !records.contains(where: { $0.record.outcome.isKilled }) {
                    let reasons = placements.compactMap { placement -> SchemataFallbackReason? in
                        guard case let .fallback(reason, _) = states[placement] else { return nil }
                        return reason
                    }
                    if let reason = reasons.first(where: \.isInfrastructure) ?? reasons.first {
                        result.fallbacks[mutationID] = reason
                        continue
                    }
                }
                result.scored.append(records)
            }
            return result
        }
    }

    /// The run's one `PlacementLedger`, shared by concurrently running chunks.
    actor SharedPlacementLedger {
        private var ledger: PlacementLedger

        init(programs: [SchemataProgram]) throws {
            ledger = try PlacementLedger(programs: programs)
        }

        /// Read at the moment a hang-budget overflow fires, never at chunk start, so a sibling chunk that
        /// returned meanwhile is seen.
        func snapshot() -> PlacementLedger { ledger }

        /// Called once per chunk, after it fully returns.
        func record(_ outcomes: [EntryRunOutcome], from program: SchemataProgram) {
            ledger.record(outcomes, from: program)
        }

        /// Called once per cancelled chunk, with what settled before the cancel.
        func recordRetained(_ outcomes: [EntryRunOutcome], from program: SchemataProgram) {
            ledger.recordRetained(outcomes, from: program)
        }
    }
}

extension SchemataMutationRunner.SchemataFallbackReason {
    /// The schemata machinery itself failed (`SchemataQualification.infrastructureFallbackReasons`).
    var isInfrastructure: Bool {
        switch self {
        case .buildReceiptUnavailable, .sharedChunkBuildFailure: true
        case .activation, .hangBudgetExceeded, .knownUncovered, .multiTargetUnscorablePlacement, .narrowedLimitRetired: false
        }
    }
}
