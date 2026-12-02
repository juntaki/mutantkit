import Foundation
@testable import MutationExecution
import MutationModel
import Testing

@Suite("SchemataMutationRunner.LaneLedger")
struct SchemataLaneLedgerTests {
    private func outcome(_ id: String) -> SchemataMutationRunner.EntryRunOutcome {
        .isolatedFallback(mutationID: MutationID(rawValue: id), reason: .hangBudgetExceeded)
    }

    @Test("after a hang-budget overflow the unstarted entries belong to the overflow closure, not to a failed reclone")
    func overflowOwnsUnstartedEntries() async {
        let ledger = SchemataMutationRunner.LaneLedger(entryCount: 5, hangBudget: 0)
        _ = await ledger.take()
        _ = await ledger.take()
        #expect(await ledger.settled(0, outcome("a"), verifiedTimeout: true))

        // Another lane still had an entry in flight and now fails to reclone.
        #expect(await ledger.abort().isEmpty)
        #expect(await ledger.aborted == false)
        #expect(await ledger.startedCount == 2)
        #expect(await ledger.take() == nil)
    }

    @Test("a failed reclone before any overflow reports every entry that never started, once")
    func abortOwnsUnstartedEntries() async {
        let ledger = SchemataMutationRunner.LaneLedger(entryCount: 5, hangBudget: 0)
        _ = await ledger.take()
        #expect(await ledger.abort() == [1, 2, 3, 4])
        #expect(await ledger.aborted)
        #expect(await ledger.abort().isEmpty)
        #expect(await ledger.take() == nil)
        // An in-flight entry that overflows afterwards does not hand the aborted entries to the closure again.
        _ = await ledger.settled(0, outcome("a"), verifiedTimeout: true)
        #expect(await ledger.aborted)
    }

    @Test("entries are handed out once each, in order, until the queue is stopped")
    func takeOrder() async {
        let ledger = SchemataMutationRunner.LaneLedger(entryCount: 3, hangBudget: 3)
        #expect(await ledger.take() == 0)
        #expect(await ledger.take() == 1)
        #expect(await ledger.take() == 2)
        #expect(await ledger.take() == nil)
    }
}
