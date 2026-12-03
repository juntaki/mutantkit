import Foundation
import MutationExecution
import MutationModel
import Testing

/// Direct unit tests for `TimeoutController.mutantLimitSeconds(selectedTests:)`.
/// A selection-size clamp lived here previously and was removed (see
/// `TimeoutController.swift`'s doc comment). A narrowed run is now bounded from what its own tests
/// took in the baseline, and every other selection (none, empty, one the baseline has no
/// durations for) keeps the whole-suite-scaled `mutantLimitSeconds`.
@Suite("Timeout controller: selected-test-aware resolution")
struct TimeoutControllerTests {
    private let addTest = TestIdentifier(target: "FooTests", qualifiedName: "AddTests/testAdd")
    private let subTest = TestIdentifier(target: "FooTests", qualifiedName: "SubTests/testSub")
    private let mulTest = TestIdentifier(target: "FooTests", qualifiedName: "MulTests/testMul")

    private func controller(baselineDuration: Double = 62) -> TimeoutController {
        let settings = TimeoutSettings(
            mutant: MutantTimeoutSettings(
                strategy: .adaptive, multiplier: 3, minimumSeconds: 30, maximumSeconds: 300,
                overheadAllowanceSeconds: 60
            )
        )
        return TimeoutController(settings: settings, baselineDurationSeconds: baselineDuration)
    }

    @Test("A known, non-empty selection resolves to the same whole-suite number, not a narrower clamp")
    func selectionPresentMatchesWholeSuite() {
        let controller = controller()
        // 62s baseline -> whole-suite mutantLimitSeconds = min(max(62*3+60, 30), 300) = 246.
        #expect(controller.mutantLimitSeconds == 246)

        let resolved = controller.mutantLimitSeconds(selectedTests: [addTest])

        #expect(resolved == controller.mutantLimitSeconds)
    }

    @Test("A single selected test does not resolve to a small floor")
    func singleTestDoesNotResolveToFloor() {
        let controller = controller()

        let resolved = controller.mutantLimitSeconds(selectedTests: [addTest])

        #expect(resolved == controller.mutantLimitSeconds)
    }

    @Test("Selection size never changes the resolved limit")
    func selectionSizeNeverChangesResolvedLimit() {
        let controller = controller()

        let one = controller.mutantLimitSeconds(selectedTests: [addTest])
        let three = controller.mutantLimitSeconds(selectedTests: [addTest, subTest, mulTest])

        #expect(one == controller.mutantLimitSeconds)
        #expect(three == controller.mutantLimitSeconds)
    }

    @Test("nil selectedTests resolves to the whole-suite-scaled limit unchanged")
    func nilSelectionFallsBack() {
        let controller = controller()

        let resolved = controller.mutantLimitSeconds(selectedTests: nil)

        #expect(resolved == controller.mutantLimitSeconds)
    }

    @Test("An empty selectedTests set resolves to the whole-suite-scaled limit unchanged")
    func emptySelectionFallsBack() {
        let controller = controller()

        let resolved = controller.mutantLimitSeconds(selectedTests: [])

        #expect(resolved == controller.mutantLimitSeconds)
    }

    @Test("Before a baseline is recorded, the selected-test path still matches the unselected one")
    func selectedTestPathWorksWithoutBaseline() {
        let controller = TimeoutController(settings: TimeoutSettings())

        let resolved = controller.mutantLimitSeconds(selectedTests: [addTest])

        #expect(resolved == controller.mutantLimitSeconds)
    }

    // MARK: Limits from the selected tests' baseline durations

    private func timed(_ durations: [String: Double], baselineDuration: Double = 12.5) -> TimeoutController {
        controller(baselineDuration: baselineDuration).recordingBaseline(durationSeconds: baselineDuration, testDurations: durations)
    }

    private static let durations = [
        "FooTests.AddTests/testAdd": 0.5, "FooTests.SubTests/testSub": 2.0, "FooTests.MulTests/testMul": 10.0
    ]

    @Test("A narrowed selection is bounded by the same rule from its own tests' baseline duration")
    func narrowedSelectionUsesItsOwnDurations() {
        let controller = timed(Self.durations)
        #expect(controller.mutantLimitSeconds == 97.5, "12.5 s baseline -> 12.5*3 + 60")

        // 0.5 s selected -> 0.5*3 + 60 = 61.5 s, not the whole-suite 300 s.
        #expect(controller.mutantLimitSeconds(selectedTests: [addTest]) == 61.5)
        // 0.5 + 2.0 -> 7.5 + 60.
        #expect(controller.mutantLimitSeconds(selectedTests: [addTest, subTest]) == 67.5)
    }

    @Test("The minimum applies and the limit never exceeds the whole-suite limit")
    func narrowedLimitIsClamped() {
        let settings = TimeoutSettings(mutant: MutantTimeoutSettings(
            strategy: .adaptive, multiplier: 3, minimumSeconds: 100, maximumSeconds: 300, overheadAllowanceSeconds: 60
        ))
        let narrow = TimeoutController(settings: settings).recordingBaseline(durationSeconds: 5, testDurations: Self.durations)
        #expect(narrow.mutantLimitSeconds == 100, "5 s baseline -> 75 s, raised to the minimum")
        #expect(narrow.mutantLimitSeconds(selectedTests: [addTest]) == 100)

        let slow = timed(["FooTests.AddTests/testAdd": 500], baselineDuration: 10)
        #expect(slow.mutantLimitSeconds == 90, "10 s baseline -> 90 s")
        #expect(slow.mutantLimitSeconds(selectedTests: [addTest]) == 90, "never above the whole-suite limit")
    }

    @Test("One selected test without a baseline duration keeps the whole-suite limit")
    func missingDurationKeepsWholeSuiteLimit() {
        let controller = timed(["FooTests.AddTests/testAdd": 0.5])
        #expect(controller.mutantLimitSeconds(selectedTests: [addTest, subTest]) == controller.mutantLimitSeconds)
        #expect(timed([:]).mutantLimitSeconds(selectedTests: [addTest]) == 97.5)
    }

    @Test("No durations, a nil or an empty selection keep the whole-suite limit")
    func noDurationsKeepsWholeSuiteLimit() {
        let controller = timed(Self.durations)
        #expect(controller.mutantLimitSeconds(selectedTests: nil) == 97.5)
        #expect(controller.mutantLimitSeconds(selectedTests: []) == 97.5)
        #expect(self.controller().mutantLimitSeconds(selectedTests: [addTest]) == 246)
    }

    @Test("A selected test also answers for its parameterised children, and not for a name that merely starts alike")
    func childrenCountAndLookalikesDoNot() {
        let parameterised = TestIdentifier(target: "FooTests", qualifiedName: "AddTests/testAdd")
        let controller = timed([
            "FooTests.AddTests/testAdd/(1)": 1.0, "FooTests.AddTests/testAdd/(2)": 2.0, "FooTests.AddTests/testAddMore": 50.0
        ], baselineDuration: 53)
        #expect(controller.mutantLimitSeconds(selectedTests: [parameterised]) == 69, "1 + 2 s -> 9 + 60")
    }

    @Test("A fixed strategy keeps its one limit for every selection")
    func fixedStrategyIsUnchanged() {
        let settings = TimeoutSettings(mutant: MutantTimeoutSettings(strategy: .fixed, maximumSeconds: 120))
        let controller = TimeoutController(settings: settings).recordingBaseline(durationSeconds: 10, testDurations: Self.durations)
        #expect(controller.mutantLimitSeconds(selectedTests: [addTest]) == 120)
    }

    @Test("The baseline's wall time outside its tests (a coverage rebuild) is not charged to a narrowed run")
    func baselineWallTimeOutsideTestsIsNotCharged() {
        // 12.5 s in tests, 233 s of baseline wall (coverage rebuild): the narrowed limit stays 3*0.5 + 60.
        let controller = timed(Self.durations, baselineDuration: 233)
        #expect(controller.mutantLimitSeconds == 300, "233*3 + 60 = 759, capped")
        #expect(controller.mutantLimitSeconds(selectedTests: [addTest]) == 61.5)
    }

    @Test("A narrowed limit is narrowed only while its selection is not retired, and retiring is shared by copies")
    func retiringReturnsTheWholeSuiteLimit() {
        let controller = timed(Self.durations)
        #expect(controller.isNarrowed(limit: 61.5, selectedTests: [addTest]))
        #expect(!controller.isNarrowed(limit: 97.5, selectedTests: [addTest]), "the whole-suite limit is not narrowed")
        #expect(!controller.isNarrowed(limit: 61.5, selectedTests: nil))

        let copy = controller.recordingBaseline(durationSeconds: 12.5, testDurations: Self.durations)
        controller.retireNarrowedLimit(for: [addTest], controlSeconds: nil)
        #expect(controller.isRetired([addTest]))
        #expect(controller.mutantLimitSeconds(selectedTests: [addTest]) == 97.5)
        #expect(copy.mutantLimitSeconds(selectedTests: [addTest]) == 97.5, "a copy shares the retirement")
        #expect(
            controller.isNarrowed(limit: 61.5, selectedTests: [addTest]),
            "a run that started under the narrowed limit before the retirement is still a narrowed run"
        )
        #expect(controller.mutantLimitSeconds(selectedTests: [subTest]) == 66, "2.0*3 + 60: another selection keeps its narrowed limit")
    }

    @Test("A selection retired with a measured control runs under the limit resolved from it, and never below a larger one")
    func retiringToTheMeasuredLimit() {
        let controller = timed(Self.durations)
        #expect(controller.measuredLimitSeconds(controlSeconds: 5) == 75)
        #expect(controller.measuredLimitSeconds(controlSeconds: 100) == 97.5, "never above the whole-suite limit")
        controller.retireNarrowedLimit(for: [subTest], controlSeconds: 5)
        #expect(controller.mutantLimitSeconds(selectedTests: [subTest]) == 75, "5*3 + 60, not the share's 66")
        #expect(controller.isNarrowed(limit: 75, selectedTests: [subTest]))
        controller.retireNarrowedLimit(for: [subTest], controlSeconds: 1)
        #expect(controller.mutantLimitSeconds(selectedTests: [subTest]) == 75, "a smaller measurement does not lower it")
    }
}
