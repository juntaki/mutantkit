@testable import AppleBuildAdapters
import Foundation
import MutationExecution
import Testing

/// Pins the walk over `xcresulttool get test-results tests --compact`'s
/// tree against a real captured document (a two-test toy package, built
/// with `xcodebuild test` on Xcode 26.6) — the schema this exists to
/// depend on is undocumented and not guaranteed stable across Xcode
/// releases, so a real fixture catches a shape change a hand-written one
/// would not.
@Suite("Xcode test identifier enumeration")
struct XcodeTestIdentifierEnumerationTests {
    /// Captured verbatim from `xcrun xcresulttool get test-results tests
    /// --path Result.xcresult --compact` against a package with two test
    /// classes (`AddTests`, `SubTests`), one test method each, in a single
    /// `CovProbeTests` bundle.
    private static let capturedDocument = Data("""
    {"devices":[{"architecture":"arm64","deviceId":"00008132-0006196C227A801C","deviceName":"My Mac","modelName":"MacBook Air","osBuildNumber":"25F84","osVersion":"26.5.2","platform":"macOS"}],"testNodes":[{"children":[{"children":[{"children":[{"duration":"0.00094s","durationInSeconds":0.0009419918060302734,"name":"testAdd()","nodeIdentifier":"AddTests/testAdd()","nodeIdentifierURL":"test://com.apple.xcode/CovProbe/CovProbeTests/AddTests/testAdd","nodeType":"Test Case","result":"Passed"}],"name":"AddTests","nodeIdentifierURL":"test://com.apple.xcode/CovProbe/CovProbeTests/AddTests","nodeType":"Test Suite","result":"Passed"},{"children":[{"duration":"0.00045s","durationInSeconds":0.0004520416259765625,"name":"testSub()","nodeIdentifier":"SubTests/testSub()","nodeIdentifierURL":"test://com.apple.xcode/CovProbe/CovProbeTests/SubTests/testSub","nodeType":"Test Case","result":"Passed"}],"name":"SubTests","nodeIdentifierURL":"test://com.apple.xcode/CovProbe/CovProbeTests/SubTests","nodeType":"Test Suite","result":"Passed"}],"name":"CovProbeTests","nodeIdentifierURL":"test://com.apple.xcode/CovProbe/CovProbeTests","nodeType":"Unit test bundle","result":"Passed"}],"name":"CovProbe-Package","nodeType":"Test Plan","result":"Passed"}],"testPlanConfigurations":[{"configurationId":"1","configurationName":"Test Scheme Action"}]}
    """.utf8)

    @Test("Every test case is found, qualified by class, onlyTestingArgument restores the trailing ()")
    func findsEveryTestCase() {
        let found = XcodeBuildAdapter.parseTestIdentifiers(Self.capturedDocument).tests ?? []

        // Phase C13: `onlyTestingArgument` always appends `()` (required
        // for `xcodebuild` to match a Swift Testing `@Test` function via
        // `-only-testing:` at all; tolerated either way for XCTest) --
        // `qualifiedName` itself, asserted separately below, still has no
        // trailing `()`, exactly as documented.
        #expect(Set(found.map(\.onlyTestingArgument)) == [
            "CovProbeTests/AddTests/testAdd()",
            "CovProbeTests/SubTests/testSub()"
        ])
        #expect(Set(found.map(\.qualifiedName)) == [
            "AddTests/testAdd",
            "SubTests/testSub"
        ])
    }

    @Test("Every identifier is attributed to the Unit test bundle ancestor's name, not the test plan's")
    func attributesToTheTestBundleNotThePlan() {
        let found = XcodeBuildAdapter.parseTestIdentifiers(Self.capturedDocument).tests ?? []

        #expect(found.allSatisfy { $0.target == "CovProbeTests" })
        #expect(found.allSatisfy { $0.target != "CovProbe-Package" })
    }

    @Test("Malformed JSON is an unknown inventory rather than a throw or an empty list")
    func malformedJSONIsUnknown() {
        #expect(XcodeBuildAdapter.parseTestIdentifiers(Data("not json".utf8)) == .unknown(.malformedDocument))
    }

    @Test("A document with no testNodes is an unknown inventory")
    func noTestNodesIsUnknown() {
        #expect(XcodeBuildAdapter.parseTestIdentifiers(Data("{}".utf8)) == .unknown(.malformedDocument))
    }

    @Test("A Test Case node that cannot be named makes the inventory unknown among valid nodes")
    func malformedNodeAmongValidIsUnknown() {
        let document = Data("""
        {"testNodes":[{"nodeType":"Unit test bundle","name":"AppTests","children":[
          {"nodeType":"Test Case","name":"testOk()","nodeIdentifier":"AddTests/testOk()"},
          {"nodeType":"Test Case","name":"testNoIdentifier()"}]}]}
        """.utf8)

        #expect(XcodeBuildAdapter.parseTestIdentifiers(document)
            == .unknown(.unrecognizedEntries(count: 1, sample: "testNoIdentifier()")))
    }

    @Test("A Test Case outside any test bundle makes the inventory unknown")
    func testCaseWithoutBundleIsUnknown() {
        let document = Data("""
        {"testNodes":[{"nodeType":"Test Case","name":"orphan()","nodeIdentifier":"A/orphan()"}]}
        """.utf8)

        #expect(XcodeBuildAdapter.parseTestIdentifiers(document).tests == nil)
    }

    /// Captured verbatim from `xcrun xcresulttool get test-results tests
    /// --path Result.xcresult --compact` against
    /// `Fixtures/AccessibilityUISubstrate` (Phase 5A) — a real XCUITest-only
    /// bundle, built and run against an iOS 26.5 Simulator on Xcode 26.6.
    /// The load-bearing difference from `capturedDocument` above:
    /// `nodeType` is `"UI test bundle"`, never `"Unit test bundle"`.
    private static let capturedUIBundleDocument = Data("""
    {"devices":[{"architecture":"arm64","deviceId":"75EF742A-E1F8-4BB4-A0A9-2BB0EDA1D68F","deviceName":"iPhone 17 Pro","modelName":"iPhone 17 Pro","osBuildNumber":"23F77","osVersion":"26.5","platform":"iOS Simulator"}],"testNodes":[{"children":[{"children":[{"children":[{"duration":"5s","durationInSeconds":5.610079050064087,"name":"testAccessibilityAuditFindsNoIssues()","nodeIdentifier":"AccessibilityUITests/testAccessibilityAuditFindsNoIssues()","nodeIdentifierURL":"test://com.apple.xcode/AccessibilityUISubstrate/AccessibilityUITests/AccessibilityUITests/testAccessibilityAuditFindsNoIssues","nodeType":"Test Case","result":"Passed"},{"duration":"4s","durationInSeconds":4.6449549198150635,"name":"testCloseButtonHasAccessibilityLabel()","nodeIdentifier":"AccessibilityUITests/testCloseButtonHasAccessibilityLabel()","nodeIdentifierURL":"test://com.apple.xcode/AccessibilityUISubstrate/AccessibilityUITests/AccessibilityUITests/testCloseButtonHasAccessibilityLabel","nodeType":"Test Case","result":"Passed"},{"duration":"6s","durationInSeconds":6.193212985992432,"name":"testTappingFarFromTextStillTriggersAction()","nodeIdentifier":"AccessibilityUITests/testTappingFarFromTextStillTriggersAction()","nodeIdentifierURL":"test://com.apple.xcode/AccessibilityUISubstrate/AccessibilityUITests/AccessibilityUITests/testTappingFarFromTextStillTriggersAction","nodeType":"Test Case","result":"Passed"}],"name":"AccessibilityUITests","nodeIdentifierURL":"test://com.apple.xcode/AccessibilityUISubstrate/AccessibilityUITests/AccessibilityUITests","nodeType":"Test Suite","result":"Passed"}],"name":"AccessibilityUITests","nodeIdentifierURL":"test://com.apple.xcode/AccessibilityUISubstrate/AccessibilityUITests","nodeType":"UI test bundle","result":"Passed"}],"name":"AccessibilityUISubstrate","nodeType":"Test Plan","result":"Passed"}],"testPlanConfigurations":[{"configurationId":"1","configurationName":"Test Scheme Action"}]}
    """.utf8)

    @Test("A UI test bundle's own test cases are found and attributed to it, not silently dropped")
    func findsUITestBundleCases() {
        let found = XcodeBuildAdapter.parseTestIdentifiers(Self.capturedUIBundleDocument).tests ?? []

        // Before the `isTestBundleNode` fix, `currentTarget` stayed `nil`
        // for every node under a `"UI test bundle"` ancestor (only
        // `"Unit test bundle"` set it), so the `Test Case` guard in
        // `parseTestIdentifiers` never matched and this returned empty —
        // a UI test target added to `tests.targets` would enumerate as if
        // it had zero tests, even though it genuinely ran three.
        #expect(Set(found.map(\.qualifiedName)) == [
            "AccessibilityUITests/testAccessibilityAuditFindsNoIssues",
            "AccessibilityUITests/testCloseButtonHasAccessibilityLabel",
            "AccessibilityUITests/testTappingFarFromTextStillTriggersAction"
        ])
        #expect(found.allSatisfy { $0.target == "AccessibilityUITests" })
    }

    /// `testNodes` captured from an `xcodebuild test` run (Xcode 27.2, macOS) of a Swift Testing
    /// bundle; only the duration fields are removed.
    private static let capturedSwiftTestingDocument = Data("""
    {"testNodes":[{"children":[{"children":[{"name":"free()","nodeIdentifier":"free()","nodeIdentifierURL":"test://com.apple.xcode/Probe/ProbeTests/free()","nodeType":"Test Case","result":"Passed"},{"children":[{"children":[{"name":"nested()","nodeIdentifier":"NamedSuite/Inner/nested()","nodeIdentifierURL":"test://com.apple.xcode/Probe/ProbeTests/NamedSuite/Inner/nested()","nodeType":"Test Case","result":"Passed"}],"name":"Inner","nodeIdentifierURL":"test://com.apple.xcode/Probe/ProbeTests/NamedSuite/Inner","nodeType":"Test Suite","result":"Passed"},{"name":"shown","nodeIdentifier":"NamedSuite/inSuite()","nodeIdentifierURL":"test://com.apple.xcode/Probe/ProbeTests/NamedSuite/inSuite()","nodeType":"Test Case","result":"Passed"},{"children":[{"name":"1","nodeIdentifierURL":"test://com.apple.xcode/Probe/ProbeTests/NamedSuite/parameterized(value:)?args=6b86b273ff34fce19d6b804eff5a3f5747ada4eaa22f1d49c01e52ddb7875b4b","nodeType":"Arguments","result":"Passed"},{"name":"2","nodeIdentifierURL":"test://com.apple.xcode/Probe/ProbeTests/NamedSuite/parameterized(value:)?args=d4735e3a265e16eee03f59718b9b5d03019c07d8b6c51f90da3a666eec13ab35","nodeType":"Arguments","result":"Passed"}],"name":"parameterized(value:)","nodeIdentifier":"NamedSuite/parameterized(value:)","nodeIdentifierURL":"test://com.apple.xcode/Probe/ProbeTests/NamedSuite/parameterized(value:)","nodeType":"Test Case","result":"Passed"}],"name":"Display name","nodeIdentifierURL":"test://com.apple.xcode/Probe/ProbeTests/NamedSuite","nodeType":"Test Suite","result":"Passed"},{"children":[{"children":[{"name":"extended()","nodeIdentifier":"Space/InExtension/extended()","nodeIdentifierURL":"test://com.apple.xcode/Probe/ProbeTests/Space/InExtension/extended()","nodeType":"Test Case","result":"Passed"}],"name":"InExtension","nodeIdentifierURL":"test://com.apple.xcode/Probe/ProbeTests/Space/InExtension","nodeType":"Test Suite","result":"Passed"}],"name":"Space","nodeIdentifierURL":"test://com.apple.xcode/Probe/ProbeTests/Space","nodeType":"Test Suite","result":"Passed"},{"children":[{"name":"plain()","nodeIdentifier":"Plain/plain()","nodeIdentifierURL":"test://com.apple.xcode/Probe/ProbeTests/Plain/plain()","nodeType":"Test Case","result":"Passed"}],"name":"Plain","nodeIdentifierURL":"test://com.apple.xcode/Probe/ProbeTests/Plain","nodeType":"Test Suite","result":"Passed"}],"name":"ProbeTests","nodeIdentifierURL":"test://com.apple.xcode/Probe/ProbeTests","nodeType":"Unit test bundle","result":"Passed"}],"name":"Probe-Package","nodeType":"Test Plan","result":"Passed"}]}
    """.utf8)

    @Test("A Swift Testing identifier carries its suite types, never the display name or the target")
    func swiftTestingIdentifiersCarrySuiteTypes() {
        let found = XcodeBuildAdapter.parseTestIdentifiers(Self.capturedSwiftTestingDocument).tests ?? []

        #expect(Set(found.map(\.onlyTestingArgument)) == [
            "ProbeTests/free()",
            "ProbeTests/NamedSuite/inSuite()",
            "ProbeTests/NamedSuite/Inner/nested()",
            "ProbeTests/NamedSuite/parameterized(value:)",
            "ProbeTests/Plain/plain()",
            "ProbeTests/Space/InExtension/extended()"
        ])
    }

    @Test("A Swift Testing suite selector keeps exactly that suite, nested suites included")
    func swiftTestingSuiteSelectorsScope() {
        let inventory = XcodeBuildAdapter.parseTestIdentifiers(Self.capturedSwiftTestingDocument)
        func selected(_ selector: String) -> Set<String>? {
            inventory.reconciled(withOnlyTestingSelectors: [selector]).tests.map { Set($0.map(\.qualifiedName)) }
        }

        #expect(selected("ProbeTests/NamedSuite") == [
            "NamedSuite/inSuite", "NamedSuite/Inner/nested", "NamedSuite/parameterized(value:)"
        ])
        #expect(selected("ProbeTests/NamedSuite/Inner") == ["NamedSuite/Inner/nested"])
        #expect(selected("ProbeTests/Space/InExtension") == ["Space/InExtension/extended"])
        // A display name is not a selector: unknown, so the full suite runs.
        #expect(selected("ProbeTests/Display name") == nil)
    }
}
