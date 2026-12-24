import MutationModel
import MutationPlanner
import Testing

/// Pins for malformed-patch and odd-path decisions in the diff reader and the
/// mandatory eligibility layer that the broader suites leave unobserved.
@Suite("Diff reader and path edge cases")
struct DiffReaderEdgeCaseTests {
    private func reason(_ diff: String) -> String? {
        do {
            _ = try DiffScope.parse(unifiedDiff: diff)
            return nil
        } catch let error as DiffScope.ParseError {
            return error.reason
        } catch {
            return "unexpected \(error)"
        }
    }

    @Test("Each combined-diff header form is refused as a combined diff")
    func combinedHeadersAreRefusedByName() {
        for header in ["diff --cc Sources/A.swift", "diff --combined Sources/A.swift", "@@@ -1,1 -1,1 +1,1 @@@"] {
            #expect(reason(header + "\n") == "combined diffs are not supported", "header: \(header)")
        }
    }

    @Test("A no-newline marker is legal once, not twice in a row after the last hunk line")
    func repeatedNoNewlineMarkerIsRefused() {
        let diff = """
        diff --git a/Sources/A.swift b/Sources/A.swift
        --- a/Sources/A.swift
        +++ b/Sources/A.swift
        @@ -1,0 +1 @@
        +let x = 1
        \\ No newline at end of file
        \\ No newline at end of file

        """
        #expect(reason(diff) == "no-newline marker outside a hunk body")
    }

    @Test("A hunk header with an empty range component is malformed")
    func emptyRangeComponentIsMalformed() {
        for header in ["@@ -1,,2 +1 @@", "@@ -1 +1,,2 @@"] {
            let diff = """
            diff --git a/Sources/A.swift b/Sources/A.swift
            --- a/Sources/A.swift
            +++ b/Sources/A.swift
            \(header)
            +let x = 1

            """
            #expect(reason(diff)?.hasPrefix("malformed hunk header") == true, "header: \(header)")
        }
    }

    @Test("A trailing slash does not hide the real last path component")
    func trailingSlashKeepsTheLastComponent() {
        #expect(SourceEligibilityPolicy.mandatoryFileVerdict(relativePath: "Sources/Foo.swift/") == nil)
        #expect(SourceEligibilityPolicy.mandatoryFileVerdict(relativePath: "Package.swift/") == .packageManifest)

        let policy = SourceEligibilityPolicy(settings: SourceSettings(include: ["**"], exclude: []))
        #expect(policy.directoryVerdict(relativePath: "Sources/.build/") == .prunedBuildOrVendorDirectory(".build"))
    }
}
