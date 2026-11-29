import Foundation
import MutationExecution
import MutationModel
import Testing

@Suite("TestPriorityStore: versioned snapshot, merged writers, reported failures")
struct TestPriorityStoreSnapshotTests {
    private static let testA = TestIdentifier(target: "FakeTests", qualifiedName: "SomeClass/testA")
    private static let testB = TestIdentifier(target: "FakeTests", qualifiedName: "SomeClass/testB")

    private func scratchURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("priority-store-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("priority.json")
    }

    private func write(_ json: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(json.utf8).write(to: url)
    }

    @Test("Persisted snapshot carries a version and round-trips")
    func versionedRoundTrip() async throws {
        let url = scratchURL()
        let store = TestPriorityStore(url: url)
        await store.recordDetection(by: Self.testB)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("\"version\""))
        let reloaded = TestPriorityStore(url: url)
        #expect(await reloaded.order([Self.testA, Self.testB]) == [Self.testB, Self.testA])
        #expect(await reloaded.takeIssues().isEmpty)
    }

    @Test("Unversioned, unknown-version and invalid snapshots are ignored whole and reported")
    func ignoredSnapshots() async throws {
        let cases = [
            "{\"detections\":{\"FakeTests/SomeClass/testB\":5}}",
            "{\"version\":999,\"detections\":{\"FakeTests/SomeClass/testB\":5}}",
            "{\"version\":1,\"detections\":{\"FakeTests/SomeClass/testB\":-3}}",
            "not json"
        ]
        for json in cases {
            let url = scratchURL()
            try write(json, to: url)
            let store = TestPriorityStore(url: url)
            #expect(await store.order([Self.testA, Self.testB]) == [Self.testA, Self.testB], "\(json)")
            let issues = await store.takeIssues()
            #expect(issues.map(\.kind) == [.priorityHistoryIgnored], "\(json)")
        }
    }

    @Test("Two writers on one file lose no detections")
    func concurrentWritersMerge() async throws {
        let url = scratchURL()
        let first = TestPriorityStore(url: url)
        let second = TestPriorityStore(url: url)
        await first.recordDetection(by: Self.testA)
        await second.recordDetection(by: Self.testB)
        await first.recordDetection(by: Self.testA)
        let reloaded = TestPriorityStore(url: url)
        // testA killed twice, testB once: both writers' entries survive.
        #expect(await reloaded.order([Self.testB, Self.testA]) == [Self.testA, Self.testB])
        let data = try Data(contentsOf: url)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let counts = try #require(object["detections"] as? [String: Int])
        #expect(counts.values.sorted() == [1, 2])
    }

    @Test("A persistence failure is reported, not swallowed, and does not disturb in-run ordering")
    func persistenceFailureReported() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("priority-blocked-\(UUID().uuidString)")
        try Data().write(to: directory) // a file where the parent directory must be
        let store = TestPriorityStore(url: directory.appendingPathComponent("priority.json"))
        await store.recordDetection(by: Self.testB)
        #expect(await store.order([Self.testA, Self.testB]) == [Self.testB, Self.testA])
        #expect(await store.takeIssues().map(\.kind) == [.priorityHistoryWriteFailed])
    }

    @Test("Writers running at once on one file lose no detection")
    func contendedWritersMerge() async throws {
        let url = scratchURL()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0 ..< 8 {
                group.addTask {
                    let store = TestPriorityStore(url: url)
                    for _ in 0 ..< 5 { await store.recordDetection(by: Self.testA) }
                }
            }
        }
        let data = try Data(contentsOf: url)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let counts = try #require(object["detections"] as? [String: Int])
        #expect(counts.values.reduce(0, +) == 40)
    }

    @Test("A newer-version file is never overwritten; the problem is reported once")
    func newerVersionIsLeftUntouched() async throws {
        let url = scratchURL()
        let json = "{\"version\":999,\"detections\":{\"x\":7}}"
        try write(json, to: url)
        let store = TestPriorityStore(url: url)
        await store.recordDetection(by: Self.testA)
        await store.recordDetection(by: Self.testA)
        #expect(try String(contentsOf: url, encoding: .utf8) == json)
        #expect(await store.takeIssues().map(\.kind) == [.priorityHistoryIgnored, .priorityHistoryWriteFailed])
    }

    @Test("A malformed file is replaced by a valid snapshot after the first detection, reported once")
    func malformedFileIsReplaced() async throws {
        let url = scratchURL()
        try write("not json", to: url)
        let store = TestPriorityStore(url: url)
        await store.recordDetection(by: Self.testB)
        await store.recordDetection(by: Self.testB)
        #expect(await store.takeIssues().map(\.kind) == [.priorityHistoryIgnored])
        #expect(await TestPriorityStore(url: url).order([Self.testA, Self.testB]) == [Self.testB, Self.testA])
    }
}
