@testable import MutationExecution
import MutationModel
import Testing

@Suite("Activation across product inventories")
struct ProductInventoryActivationTests {
    @Test("Different inventories prove neither equality nor difference")
    func differingInventoriesAreUnknown() {
        #expect(MutationEvidenceAssembler.activationEvidence(
            mutantHash: "m", mutantInventory: "two", baselineHash: "b", baselineInventory: "one"
        ) == nil)
    }

    @Test("The same inventory with different code is a change")
    func sameInventoryComparesContent() {
        #expect(MutationEvidenceAssembler.activationEvidence(
            mutantHash: "m", mutantInventory: "one", baselineHash: "b", baselineInventory: "one"
        ) == .buildProductDiffersFromBaseline(mutantHash: "m", baselineHash: "b"))
    }
}
