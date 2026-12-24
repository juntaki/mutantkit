@testable import MutationExecution
import Testing

@Suite("SchemataMutationRunner.WorkerSplit: no more concurrent chunk builds than the mutants can use")
struct SchemataWorkerSplitTests {
    private typealias Split = SchemataMutationRunner.WorkerSplit

    @Test("A tiny plan runs one chunk at a time, so later chunks reuse the first one's build slot")
    func tinyPlanIsSerial() {
        let split = Split(workers: 3, chunks: 3, mutants: 5)
        #expect(split.chunks == 1)
        #expect(split.lanes == 3)
    }

    @Test("Concurrent chunks grow with the mutant count, capped by chunks and workers")
    func growsWithMutants() {
        let per = Split.minMutantsPerChunk
        #expect(Split(workers: 4, chunks: 4, mutants: per + 1).chunks == 2)
        #expect(Split(workers: 4, chunks: 4, mutants: 100 * per).chunks == 4)
        #expect(Split(workers: 4, chunks: 2, mutants: 100 * per).chunks == 2)
        #expect(Split(workers: 0, chunks: 0, mutants: 0).chunks == 1)
    }
}
