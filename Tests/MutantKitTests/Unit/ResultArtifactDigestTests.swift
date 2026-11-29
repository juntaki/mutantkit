@testable import CLI
import Foundation
@testable import MutationExecution
@testable import MutationModel
import Testing

/// A result artifact reference is only the artifact while the file still has the digest recorded
/// with it and its run is the report's: anything else is reported, never presented as evidence.
struct ResultArtifactDigestTests {
    private let plan = makePlan(mutations: [])

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("artifact-digest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func store(_ root: URL, token: String = "t1") -> ResultArtifactStore {
        ResultArtifactStore(
            root: root.appendingPathComponent(".mutantkit/artifacts"), planID: plan.planID, workUnitID: plan.workUnitID, runToken: token
        )
    }

    private func publish(
        _ store: ResultArtifactStore, in root: URL, content: String = "bundle"
    ) throws -> ResultArtifactStore.Published {
        let source = root.appendingPathComponent("src-\(UUID().uuidString)/result.xcresult")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: source)
        return try store.publish(source, mutationID: "mut_1", label: nil, moveSource: false)
    }

    private func verify(
        _ published: ResultArtifactStore.Published, digest: String?, root: URL,
        planID: String? = nil, unit: String?? = nil, fresh: Bool = true
    ) -> ResultArtifactStore.Verification {
        ResultArtifactStore.verify(
            published.reference, digest: digest, under: root.appendingPathComponent(".mutantkit/artifacts"),
            planID: planID ?? plan.planID, workUnitID: unit ?? plan.workUnitID, fresh: fresh
        )
    }

    @Test("Publishing records the content digest and the run's plan and work unit")
    func publishRecordsDigestAndRunIdentity() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = store(root)
        let published = try publish(store, in: root)

        #expect(published.digest == (try ResultArtifactStore.digest(of: store.root.appendingPathComponent(published.reference))))
        let state = try JSONDecoder().decode(
            ResultArtifactRunState.self,
            from: Data(contentsOf: store.runDirectory.appendingPathComponent(ResultArtifactStore.stateFileName))
        )
        #expect(state.planID == plan.planID && state.workUnitID == plan.workUnitID)
        try store.seal()
        let sealed = try JSONDecoder().decode(
            ResultArtifactRunState.self,
            from: Data(contentsOf: store.runDirectory.appendingPathComponent(ResultArtifactStore.stateFileName))
        )
        #expect(sealed.planID == plan.planID && sealed.sealedAtMilliseconds != nil)
    }

    @Test("A directory bundle's digest covers every file, name and nested path")
    func directoryDigestCoversContent() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = root.appendingPathComponent("b.xcresult")
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Data"), withIntermediateDirectories: true)
        try Data("one".utf8).write(to: bundle.appendingPathComponent("Data/a"))
        let before = try ResultArtifactStore.digest(of: bundle)
        #expect(try ResultArtifactStore.digest(of: bundle) == before)
        try Data("two".utf8).write(to: bundle.appendingPathComponent("Data/a"))
        let edited = try ResultArtifactStore.digest(of: bundle)
        #expect(edited != before)
        try FileManager.default.moveItem(at: bundle.appendingPathComponent("Data/a"), to: bundle.appendingPathComponent("Data/b"))
        #expect(try ResultArtifactStore.digest(of: bundle) != edited)
    }

    @Test("An unchanged bundle of the report's own run verifies")
    func intactVerifies() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let published = try publish(store(root), in: root)
        #expect(verify(published, digest: published.digest, root: root) == .verified)
    }

    @Test("A changed bundle fails; a missing one fails; a reference without a digest is only not verifiable")
    func tamperedMissingLegacy() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = store(root)
        let published = try publish(store, in: root)
        let file = store.root.appendingPathComponent(published.reference)

        #expect(verify(published, digest: nil, root: root) == .notVerifiable("no content digest was recorded with this reference"))
        try Data("swapped".utf8).write(to: file)
        guard case .failed = verify(published, digest: published.digest, root: root) else {
            Issue.record("a changed bundle must fail")
            return
        }
        try FileManager.default.removeItem(at: file)
        guard case .failed = verify(published, digest: published.digest, root: root) else {
            Issue.record("a bundle missing from a retained run must fail")
            return
        }
        // Retention removed the whole run: nothing to judge, and not a failure of the report.
        try FileManager.default.removeItem(at: store.runDirectory)
        guard case .notVerifiable = verify(published, digest: published.digest, root: root) else {
            Issue.record("a run removed by retention is not verifiable")
            return
        }
        guard case .notVerifiable = ResultArtifactStore.verify(
            "mut_1/result.xcresult", digest: nil, under: store.root, planID: plan.planID, workUnitID: plan.workUnitID, fresh: true
        ) else {
            Issue.record("a legacy-layout reference is not verifiable")
            return
        }
    }

    @Test("A resumed or cache-served result is checked against its digest but not linked to this run")
    func earlierRunIsNotLinked() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let published = try publish(store(root), in: root)
        // The earlier run's plan differs from the report's: fine for a served result, never for a fresh one.
        #expect(verify(published, digest: published.digest, root: root, planID: "edited-plan", fresh: false)
            == .notVerifiable("served from an earlier run, whose record cannot be linked to this report's run"))
        guard case .failed = verify(published, digest: "file:wrong", root: root, planID: "edited-plan", fresh: false) else {
            Issue.record("a served result's changed bundle must still fail")
            return
        }
    }

    @Test("A run record of another plan or work unit fails; a record that cannot link the run is not verifiable")
    func runIdentityLink() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = store(root)
        let published = try publish(store, in: root)

        guard case .failed = verify(published, digest: published.digest, root: root, planID: "another-plan") else {
            Issue.record("another plan's report must not accept this run")
            return
        }
        guard case .failed = verify(published, digest: published.digest, root: root, unit: .some("another-unit")) else {
            Issue.record("another work unit's report must not accept this run")
            return
        }
        guard case .notVerifiable = verify(published, digest: published.digest, root: root, unit: .some(nil)) else {
            Issue.record("a report without a work unit cannot be linked")
            return
        }
        // A record from before the identity was recorded: no link.
        let stateURL = store.runDirectory.appendingPathComponent(ResultArtifactStore.stateFileName)
        try JSONEncoder().encode(ResultArtifactRunState(runToken: "t1", sealedAtMilliseconds: nil)).write(to: stateURL)
        guard case .notVerifiable = verify(published, digest: published.digest, root: root) else {
            Issue.record("a legacy run record cannot be linked")
            return
        }
        try FileManager.default.removeItem(at: stateURL)
        guard case .notVerifiable = verify(published, digest: published.digest, root: root) else {
            Issue.record("a missing run record cannot be linked")
            return
        }
    }

    @Test("The digest round-trips through evidence and a legacy record decodes without one")
    func evidenceCodable() throws {
        let evidence = MutationEvidence(
            sourceBeforeHash: "a", sourceAfterHash: "b", sourceDiff: "d", resultArtifact: "w/t/m/f", resultArtifactDigest: "file:x",
            testAttempts: [TestAttemptEvidence(
                selectedTests: nil, status: "passed", summary: nil, command: nil,
                resultArtifact: "w/t/m/g", resultArtifactDigest: "file:y", waveIndex: 0
            )]
        )
        let decoded = try JSONDecoder().decode(MutationEvidence.self, from: JSONEncoder().encode(evidence))
        #expect(decoded.resultArtifactDigest == "file:x" && decoded.testAttempts[0].resultArtifactDigest == "file:y")
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(evidence)) as? [String: Any])
        json["resultArtifactDigest"] = nil
        let legacy = try JSONDecoder().decode(MutationEvidence.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(legacy.resultArtifact == "w/t/m/f" && legacy.resultArtifactDigest == nil)
    }

    // MARK: verify-run

    private func report(citing published: ResultArtifactStore.Published?, digest: String?) throws -> RunReport {
        let point = try makeAnchoredPoint()
        let plan = makePlan(mutations: [point])
        let evidence = MutationEvidence(
            sourceBeforeHash: "a", sourceAfterHash: "b", sourceDiff: "d",
            resultArtifact: published?.reference, resultArtifactDigest: digest
        )
        return makeReport(plan: plan, results: [makeResult(point: point, outcome: .survived, evidence: evidence)])
    }

    private func check(_ report: RunReport, root: URL) -> ReverificationCheck? {
        VerifyRunCommand.resultArtifactsCheck(report: report, root: root)
    }

    @Test("verify-run: no bundle cited, no check")
    func verifyRunNoBundle() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(check(try report(citing: nil, digest: nil), root: root) == nil)
    }

    @Test("verify-run: intact passes; changed or missing fails; legacy reference is not verifiable")
    func verifyRunStatuses() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let point = try makeAnchoredPoint()
        let owning = makePlan(mutations: [point])
        let store = ResultArtifactStore(
            root: root.appendingPathComponent(".mutantkit/artifacts"), planID: owning.planID, workUnitID: owning.workUnitID, runToken: "t1"
        )
        let published = try publish(store, in: root)

        #expect(check(try report(citing: published, digest: published.digest), root: root)?.status == .pass)
        #expect(check(try report(citing: published, digest: nil), root: root)?.status == .notVerifiable)
        #expect(check(try report(citing: published, digest: "file:wrong"), root: root)?.status == .fail)
        try FileManager.default.removeItem(at: store.root.appendingPathComponent(published.reference))
        let missing = check(try report(citing: published, digest: published.digest), root: root)
        #expect(missing?.status == .fail)
        #expect(missing?.mutationIDs.count == 1)
        try FileManager.default.removeItem(at: store.runDirectory)
        #expect(check(try report(citing: published, digest: published.digest), root: root)?.status == .notVerifiable)
    }

    @Test("Retention keeps a run the report cites only through an attempt bundle")
    func retentionProtectsAttemptBundles() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let point = try makeAnchoredPoint()
        let owning = makePlan(mutations: [point])
        let artifacts = root.appendingPathComponent(".mutantkit/artifacts")
        func sealedRun(_ token: String, at time: Int64) throws -> ResultArtifactStore.Published {
            let store = ResultArtifactStore(root: artifacts, planID: owning.planID, workUnitID: owning.workUnitID, runToken: token)
            let published = try publish(store, in: root)
            try store.seal()
            let stateURL = store.runDirectory.appendingPathComponent(ResultArtifactStore.stateFileName)
            try JSONEncoder().encode(ResultArtifactRunState(runToken: token, sealedAtMilliseconds: time)).write(to: stateURL)
            return published
        }
        let old = try sealedRun("old", at: 1)
        _ = try sealedRun("new", at: 3)
        let evidence = MutationEvidence(
            sourceBeforeHash: "a", sourceAfterHash: "b", sourceDiff: "d",
            testAttempts: [TestAttemptEvidence(
                selectedTests: nil, status: "passed", summary: nil, command: nil,
                resultArtifact: old.reference, resultArtifactDigest: old.digest, waveIndex: 0
            )]
        )
        let report = makeReport(plan: owning, results: [makeResult(point: point, outcome: .survived, evidence: evidence)])

        _ = RunCommand.pruneResultArtifacts(in: artifacts, plan: owning, keep: 1, report: report)

        #expect(FileManager.default.fileExists(atPath: artifacts.appendingPathComponent(old.reference).path))
    }

    @Test("Result artifact runs retention cannot remove are one counted operational issue, not only stderr")
    func retentionFailuresAreOneOperationalIssue() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let owning = makePlan(mutations: [])
        let artifacts = root.appendingPathComponent(".mutantkit/artifacts")
        var locked: [URL] = []
        defer { for url in locked { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path) } }
        for (token, time) in [("old1", Int64(1)), ("old2", 2), ("new", 3)] {
            let directory = artifacts.appendingPathComponent(owning.workUnitID).appendingPathComponent(token)
            let inner = directory.appendingPathComponent("bundle")
            try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: inner.appendingPathComponent("a.json"))
            try JSONEncoder().encode(ResultArtifactRunState(runToken: token, sealedAtMilliseconds: time))
                .write(to: directory.appendingPathComponent(ResultArtifactStore.stateFileName))
            if token != "new" {
                try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: inner.path)
                locked.append(inner)
            }
        }
        let report = makeReport(plan: owning, results: [])

        let pruned = RunCommand.pruneResultArtifacts(in: artifacts, plan: owning, keep: 1, report: report)

        let issues = pruned.operationalIssues.filter { $0.kind == .evidenceRetentionIncomplete }
        #expect(issues.count == 1)
        #expect(issues.first?.diagnosis.contains("2 item(s)") == true)
        #expect(issues.first?.severity == .warning)
    }

    // MARK: wave-exhausted path

    @Test("A survivor that exhausts its waves keeps the last wave's published bundle, not a dropped reference")
    func waveExhaustedKeepsLastBundle() async throws {
        let fixture = WaveEarlyKillFixture()
        let artifacts = WaveEarlyKillFixture.makeTempDir(prefix: "mutantkit-wave-artifacts")
        defer { try? FileManager.default.removeItem(at: artifacts) }
        let testA = TestIdentifier(target: "FakeTests", qualifiedName: "SomeClass/testA")
        let testB = TestIdentifier(target: "FakeTests", qualifiedName: "SomeClass/testB")

        let outcome = try await fixture.run(
            count: 1, testBatchSize: 10,
            coverage: { points in [points[0].file: [points[0].line: [testA, testB]]] },
            waveOutcomes: { points in [points[0].id: [testA: .passed, testB: .passed]] },
            artifactsRoot: artifacts
        )

        let result = try #require(outcome.report.results.first)
        #expect(result.outcome == .survived)
        let evidence = try #require(result.evidence)
        let last = try #require(evidence.testAttempts.last)
        #expect(last.resultArtifact != nil && last.resultArtifactDigest != nil)
        #expect(evidence.resultArtifact == last.resultArtifact, "the final reference must be the last wave's published bundle")
        #expect(evidence.resultArtifactDigest == last.resultArtifactDigest)
        let reference = try #require(evidence.resultArtifact)
        #expect(ResultArtifactStore.verify(
            reference, digest: evidence.resultArtifactDigest, under: artifacts,
            planID: outcome.report.planID, workUnitID: outcome.report.workUnitID, fresh: true
        ) == .verified)
    }
}
