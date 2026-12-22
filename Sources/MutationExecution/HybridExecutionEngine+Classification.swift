import Foundation
import MutationModel
import SwiftFrontend

// Moved out of `HybridExecutionEngine.swift` unchanged, to keep that file under the lint length limit.
public extension HybridExecutionEngine {
    /// What `SchemataRunOrchestration.classify(_:)` determined about a
    /// plan: which programs were actually lowered, which `MutationID`s
    /// they cover, and the pristine pre-lowering source content
    /// `SchemataMutationRunner` needs for honest source-level evidence.
    /// Moved verbatim from the private `SchemataRunOrchestration
    /// .Classification`, renamed `SchemataClassification` and made
    /// `public` (plan §3 Step 3): it now crosses the `CLI` ->
    /// `MutationExecution` boundary the *other* direction from `Context` —
    /// produced by `classify(_:)`, which stays CLI-side per this plan's §0
    /// module-boundary finding, and consumed by the engine (`runHybrid`,
    /// from plan Step 4 onward). Every field type is already
    /// `MutationExecution`-reachable: `SchemataProgram` (`SwiftFrontend`),
    /// `MutationID`/`SchemataUnsupportedReason` (`MutationModel`).
    struct SchemataClassification {
        public let programs: [SchemataProgram]
        public let embeddedIDs: Set<MutationID>
        public let sources: [String: Data]
        /// Every non-embedded entry's own
        /// `SchemataPlanEntry.fallbackReason` — already computed by
        /// `SchemataChunkPlanner.plan`/each lowerer's own
        /// `analyze(_:source:)`, previously read only for `embeddedIDs`
        /// membership and discarded otherwise. Every `MutationID` not in
        /// `embeddedIDs` has an entry here (a plan's own completeness
        /// guarantee — `SchemataPlan.decodeAndValidate` requires exactly
        /// one entry per input mutation).
        public let plannerFallbackReasons: [MutationID: SchemataUnsupportedReason]

        public init(
            programs: [SchemataProgram], embeddedIDs: Set<MutationID>, sources: [String: Data],
            plannerFallbackReasons: [MutationID: SchemataUnsupportedReason]
        ) {
            self.programs = programs
            self.embeddedIDs = embeddedIDs
            self.sources = sources
            self.plannerFallbackReasons = plannerFallbackReasons
        }
    }
}
