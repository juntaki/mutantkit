@testable import AppleBuildAdapters
@testable import CLI
import Foundation
import MutationModel
import Testing

/// An auto-resolved scheme is reported as auto-resolved — by doctor and by the
/// run manifest — never as one the user configured, and never omitted.
@Suite("Scheme source reporting")
struct SchemeSourceReportingTests {
    private func manifest(scheme: String?, source: SchemeSource?) -> RunManifest {
        RunManifest(
            planID: "plan", workUnitID: "wu", startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            resolvedDestination: nil, scheme: scheme, schemeSource: source, testTargets: [],
            extraTestArguments: [], mutantTimeoutSeconds: 30, baselineTimeoutSeconds: 600,
            toolchain: makeToolchain(), configurationHash: "hash"
        )
    }

    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("run-manifest-\(UUID().uuidString).json")
    }

    @Test("Doctor says an auto-resolved scheme was auto-resolved, not configured")
    func doctorAutoResolved() {
        let item = Diagnostics.schemeItem(schemes: ["App"], configured: "App", source: .autoResolved)
        #expect(item.status == .ok)
        #expect(item.detail.contains("auto-resolved"))
        #expect(!item.detail.contains("configured"))
    }

    @Test("Doctor still reports a configured scheme as configured")
    func doctorConfigured() {
        let item = Diagnostics.schemeItem(schemes: ["App", "Other"], configured: "App", source: .configured)
        #expect(item.detail.contains("configured: project.scheme"))
        #expect(Diagnostics.schemeItem(schemes: ["App"], configured: "App").detail.contains("configured: project.scheme"))
    }

    @Test("The invocation context marks a scheme configured by default and none as absent")
    func contextSource() throws {
        let detection = ProjectDetection(kind: .swiftPackageMacOS, reason: "test", projectFile: nil)
        let root = URL(fileURLWithPath: "/tmp")
        func context(_ scheme: String?, _ source: SchemeSource?) -> ResolvedInvocationContext {
            ResolvedInvocationContext(
                projectRoot: root, projectPath: nil, detection: detection,
                scheme: scheme, schemeSource: source, resolvedDestination: nil
            )
        }
        #expect(context("S", nil).schemeSource == .configured)
        #expect(context("S", .autoResolved).schemeSource == .autoResolved)
        #expect(context(nil, .autoResolved).schemeSource == nil)
    }

    @Test("The manifest records the scheme and how it was chosen")
    func manifestRoundTrip() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try manifest(scheme: "App", source: .autoResolved).write(to: url)
        let read = try RunManifest.read(from: url)
        #expect(read.scheme == "App")
        #expect(read.schemeSource == .autoResolved)
    }

    @Test("A manifest written before schemeSource existed decodes it as nil")
    func manifestBackwardCompatible() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try manifest(scheme: "App", source: .configured).write(to: url)
        var object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        object.removeValue(forKey: "schemeSource")
        try JSONSerialization.data(withJSONObject: object).write(to: url)
        let read = try RunManifest.read(from: url)
        #expect(read.schemeSource == nil)
        #expect(read.scheme == "App")
    }
}
