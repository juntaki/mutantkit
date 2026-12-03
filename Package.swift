// swift-tools-version:6.0
//
// The `mutantkit` package: the CLI, its libraries, and the test target.
import PackageDescription

// Linux (stages 1-3 of the Linux port) builds and tests the portable modules below: the planner,
// MutationExecution, the SwiftPM adapter path of AppleBuildAdapters, and the CLI. What stays
// macOS-only is left out of the Linux manifest here, never made to compile by weakening it: the
// Mach-O schemata runtime, the research executables, and the Xcode/simulator tests.

let portableProducts: [Product] = [
    // Exposed so Fuzz/Package.swift (a separate SwiftPM package -- see
    // its own header comment for why) can depend on it by path without
    // a plain `swift build`/`swift build --build-tests` here pulling
    // libFuzzer's own executable (and its `main()`-less driver target)
    // into this package's normal build graph.
    .library(name: "MuterCompatibility", targets: ["MuterCompatibility"]),

    .library(name: "MutationModel", targets: ["MutationModel"]),

    .library(name: "SwiftFrontend", targets: ["SwiftFrontend"]),

    .library(name: "SwiftCoreOperators", targets: ["SwiftCoreOperators"]),

    .library(name: "ApplePlatformOperators", targets: ["ApplePlatformOperators"]),

    .executable(name: "mutantkit", targets: ["CLI"])
]

let portableTargets: [Target] = [
    // MARK: Core

    .target(
        name: "MutationModel",
        dependencies: [.product(name: "Crypto", package: "swift-crypto")]
    ),

    .target(
        name: "SwiftFrontend",
        dependencies: [
            "MutationModel",
            .product(name: "SwiftSyntax", package: "swift-syntax"),
            .product(name: "SwiftParser", package: "swift-syntax"),
            .product(name: "SwiftOperators", package: "swift-syntax")
        ]
    ),

    // MARK: Operators

    .target(name: "SwiftCoreOperators", dependencies: ["SwiftFrontend"]),

    .target(name: "ApplePlatformOperators", dependencies: ["SwiftFrontend"]),

    .target(
        name: "MutationPlanner",
        dependencies: ["SwiftFrontend", "SwiftCoreOperators", "ApplePlatformOperators"]
    ),

    // MARK: Output

    .target(name: "Reporting", dependencies: ["MutationModel"]),

    // MARK: SwiftPM host seam

    // The pieces of the SwiftPM adapter that differ between macOS and Linux
    // (toolchain and llvm tool location, test-product layout) plus the xunit reader.
    // Depends only on `MutationModel` so Linux builds it today.
    .target(name: "SwiftPMToolchain", dependencies: ["MutationModel"]),

    // MARK: Execution

    // Linux-only system-call shim (the no-overwrite rename); empty elsewhere.
    .target(name: "MutantKitPlatformC"),

    // Deliberately does *not* depend on `MutantKitSchemataRuntimeC`:
    // the host collector only reads the plain-text evidence file the
    // runtime writes (see `SchemataEvidenceCollector`), never calls
    // into the C library itself — that library is linked into the
    // target *under test*, a different process entirely.
    .target(
        name: "MutationExecution",
        dependencies: [
            "MutationModel", "SwiftFrontend", "MutantKitPlatformC",
            .product(name: "Crypto", package: "swift-crypto")
        ]
    ),

    .target(
        name: "MuterCompatibility",
        dependencies: ["MutationModel", .product(name: "Yams", package: "Yams")]
    ),

    // MARK: Adapters and CLI

    // The Xcode/simulator half of this target compiles on Linux but is never selected there
    // (`AppleAdapterFactory` refuses an Xcode project off macOS); the SwiftPM half is the Linux path.
    .target(
        name: "AppleBuildAdapters",
        dependencies: ["MutationExecution", "SwiftCoreOperators", "MutationPlanner", "SwiftPMToolchain"]
    ),

    .executableTarget(
        name: "CLI",
        dependencies: [
            "MutationModel", "MutationPlanner", "MutationExecution",
            "AppleBuildAdapters", "Reporting", "MuterCompatibility", "SwiftPMToolchain", "MutantKitPlatformC",
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
            .product(name: "Yams", package: "Yams")
        ]
    )
]

// Linux runs these files of Tests/MutantKitTests: the ones that build against the Linux
// manifest above. Files that need Xcode, a simulator or other macOS-only facilities are
// not part of the Linux build.
let portableTestSources: [String] = [
    // The SwiftPM acceptance suites (MUTANTKIT_ACCEPTANCE=1): plan and run the real binary on Linux too.
    "Acceptance/AcceptanceRun+DefaultArgumentGenerator.swift",
    "Acceptance/AcceptanceSupport.swift",
    "Acceptance/LogicalConnectorSchemataIsolatedDifferentialAcceptanceTests.swift",
    "Acceptance/RelationalOperatorSchemataIsolatedDifferentialAcceptanceTests.swift",
    "Acceptance/ReturnValueSchemataIsolatedDifferentialAcceptanceTests.swift",
    "Acceptance/SchemataConfirmationDifferentialAcceptanceTests.swift",
    "Acceptance/SchemataIsolatedDifferentialAcceptanceTests.swift",
    "Acceptance/TernaryBranchSwapSchemataIsolatedDifferentialAcceptanceTests.swift",
    "Acceptance/UnaryNotSchemataIsolatedDifferentialAcceptanceTests.swift",
    "Acceptance/SchemataSupportedMatrixSwiftPMMacOSAcceptanceTests.swift",
    "Acceptance/SwiftPackageMacOSAcceptanceTests.swift",
    "Acceptance/SwiftPackageMacOSProjectPathAcceptanceTests.swift",
    "Acceptance/SwiftPackageMacOSXCTestXUnitAcceptanceTests.swift",
    "Integrity/MutationScoreTests.swift",
    "OperatorFixtures/BoolLiteralInversionTests.swift",
    "OperatorFixtures/OperatorContractTests.swift",
    "OperatorFixtures/RelationalOperatorReplacementTests.swift",
    "Regression/DocumentationLinksResolveTests.swift",
    "Regression/OperatorParityMatrixTests.swift",
    "Regression/ProcessSupervisorBypassRegressionTests.swift",
    "Regression/RunReportTrustedIngressRegressionTests.swift",
    "Regression/RunSessionAndVerdictPolicyRegressionTests.swift",
    "Regression/SchemataMainActorDefaultIsolationRegressionTests.swift",
    "Regression/SchemataWorkspaceAndBaselineRegressionTests.swift",
    "Regression/ShippedGuidancePerformanceClaimTests.swift",
    "Regression/SimulatorRuntimeIdentifierGuardTests.swift",
    "Regression/V2InvariantsAuditRegressionSupport.swift",
    "Regression/XcodeAdapterStructuralGuardRegressionTests.swift",
    "Support/BoundedProcessWait.swift",
    "Support/Builders.swift",
    "Support/CancellationAfterRootExitFixture.swift",
    "Support/CleanupVerificationFixtures.swift",
    "Support/DescendantSentinelAfterRootExitFixture.swift",
    "Support/ForcedIncompleteOutputFixture.swift",
    "Support/MinimalELF.swift",
    "Support/MinimalMachO.swift",
    "Support/MinimalMachOCString.swift",
    "Support/ProcessFixtureSupport.swift",
    "Support/ProcessSupervisorOwnershipFixture.swift",
    "Support/ReadinessHandshake.swift",
    "Support/SubprocessTestGate.swift",
    "Support/TestSupport.swift",
    "Support/LinuxProcessObserver.swift",
    "Support/TestTemp.swift",
    "Support/UnverifiedCleanupFixture.swift",
    "Unit/AppleAdapterFactoryHostSupportTests.swift",
    "Unit/ArithmeticOperatorReplacementREDTests.swift",
    "Unit/ArithmeticOperatorReplacementSchemataLowererOperandKindTests.swift",
    "Unit/ArithmeticOperatorReplacementSchemataLowererShadowTests.swift",
    "Unit/ArithmeticOperatorReplacementSchemataLowererTests.swift",
    "Unit/BoolLiteralSchemataLowererTests.swift",
    "Unit/BudgetSelectorTests.swift",
    "Unit/BudgetSelectorV2Tests.swift",
    "Unit/CompilerCrashSignatureTests.swift",
    "Unit/ConfigurationValidationTests.swift",
    "Unit/ConfigurationValidationUncoveredRulesTests.swift",
    "Unit/ContinuationResumeRemovalOperatorREDTests.swift",
    "Unit/CoreOperatorExpansionApplicationREDTests.swift",
    "Unit/CoreOperatorExpansionTestSupport.swift",
    "Unit/CoreOperatorRegistryExpansionTests.swift",
    "Unit/DiffScopeTests.swift",
    "Unit/ElseClauseDeletionOperatorREDTests.swift",
    "Unit/ExactEditDeduplicationTests.swift",
    "Unit/ExecutionProfileResolverTests.swift",
    "Unit/ExplicitLabelRemovalOperatorREDTests.swift",
    "Unit/FileDescriptorBudgetTests.swift",
    "Unit/ForegroundEventReplacementOperatorREDTests.swift",
    "Unit/GlobTests.swift",
    "Unit/ELFCodeHashTests.swift",
    "Unit/LinuxEntryLanesTests.swift",
    "Unit/ELFImageTests.swift",
    "Unit/ELFReceiptExtractorTests.swift",
    "Unit/SchemataMergedChunksTests.swift",
    "Unit/SchemataRuntimeELFHarnessTests.swift",
    "Unit/SchemataRuntimeELFIdentityTests.swift",
    "Unit/SchemataRuntimeLinuxPlatformTests.swift",
    "Unit/HostResourcePreflightTests.swift",
    "Unit/HostToolchainTests.swift",
    "Unit/HitAreaShapeRemovalOperatorREDTests.swift",
    "Unit/InlineSuppressionDirectiveTests.swift",
    "Unit/LLVMCoverageExporterTests.swift",
    "Unit/LogicalConnectorReplacementOperatorTests.swift",
    "Unit/LogicalConnectorReplacementSchemataLowererTests.swift",
    "Unit/MutationApplicationTests.swift",
    "Unit/MutationIDTests.swift",
    "Unit/MutationPlannerEndToEndTests.swift",
    "Unit/MutationRegistryTests.swift",
    "Unit/MutationSuppressionTests.swift",
    "Unit/MuterConfigImporterDecodingTests.swift",
    "Unit/MuterConfigImporterExcludeCallsTests.swift",
    "Unit/MuterConfigImporterTranslationTests.swift",
    "Unit/MuterConfigImporterVersionTests.swift",
    "Unit/NilCoalescingFallbackOperatorREDTests.swift",
    "Unit/NilCoalescingFallbackSchemataLowererTests.swift",
    "Unit/OperatorBudgetSummaryTests.swift",
    "Unit/PostAwaitCancellationGuardRemovalOperatorREDTests.swift",
    "Unit/ProcessSupervisorCheckedPrimitivesTests.swift",
    "Unit/ProcessSupervisorCleanupVerificationTests.swift",
    "Unit/ProcessSupervisorDrainClassificationTests.swift",
    "Unit/ProcessSupervisorFileDescriptorLeakTests.swift",
    "Unit/ProcessSupervisorLinuxContainmentTests.swift",
    "Unit/ProcessSupervisorOutputCompletenessTests.swift",
    "Unit/ProcessSupervisorOwnershipTests.swift",
    "Unit/ProcessSupervisorResidueTests.swift",
    "Unit/ProcessSupervisorSpawnedProcessSignalStateTests.swift",
    "Unit/ProcessSupervisorStallDetectionTests.swift",
    "Unit/ProcessSupervisorZeroBaseReviewFindingsTests.swift",
    "Unit/ProcessTreeTests.swift",
    "Unit/ProofIdentityTests.swift",
    "Unit/QualityGateSettingsTests.swift",
    "Unit/RangeBoundaryReplacementOperatorREDTests.swift",
    "Unit/ReadinessHandshakeTests.swift",
    "Unit/RelationalOperatorReplacementSchemataLowererOperandKindTests.swift",
    "Unit/RelationalOperatorReplacementSchemataLowererTests.swift",
    "Unit/RequiredDecodeIntroductionOperatorREDTests.swift",
    "Unit/ResultArtifactExclusiveRenameTests.swift",
    "Unit/ReturnValueReplacementOperatorREDTests.swift",
    "Unit/ReturnValueReplacementSchemataLowererTests.swift",
    "Unit/RunIsolationLockTests.swift",
    "Unit/RuntimeIdentityHashTests.swift",
    "Unit/SchemataBuildReceiptTests.swift",
    "Unit/SchemataBuildSandboxPoolTests.swift",
    "Unit/SchemataLowererRegistryTests.swift",
    "Unit/SchemataLoweringSharedCoreSourceTests.swift",
    "Unit/SchemataLoweringSharedCoreTests.swift",
    "Unit/SchemataLoweringTests.swift",
    "Unit/Sha256CrossPlatformVectorsTests.swift",
    "Unit/SharedModuleCacheFingerprintTests.swift",
    "Unit/SideEffectCallRemovalOperatorREDTests.swift",
    "Unit/SourceDiffTests.swift",
    "Unit/SourceFileWalkerTests.swift",
    "Unit/SwiftPMTestProductResolverTests.swift",
    "Unit/StaticInitializerCoverageWrapperTests.swift",
    "Unit/StderrDiagnosticsWriterGuardTests.swift",
    "Unit/SyntaxFixtureCoverageTests.swift",
    "Unit/TaskIDRemovalOperatorREDTests.swift",
    "Unit/TernaryBranchSwapOperatorREDTests.swift",
    "Unit/TernaryBranchSwapSchemataLowererOperandKindTests.swift",
    "Unit/TernaryBranchSwapSchemataLowererTests.swift",
    "Unit/ToolBudgetGuardTests.swift",
    "Unit/ToolchainProbeContainmentRefusalTests.swift",
    "Unit/UnaryNotRemovalOperatorREDTests.swift",
    "Unit/UnaryNotRemovalSchemataLowererTests.swift"
]

#if os(Linux)
    let hostProducts: [Product] = [
        // The same static archive macOS ships (see the other branch): schemata on Linux links it into a chunk build.
        .library(name: "MutantKitSchemataRuntime", type: .static, targets: ["MutantKitSchemataRuntimeC"])
    ]
    let hostTargets: [Target] = [
        .target(name: "MutantKitSchemataRuntimeC"),
        .testTarget(
            name: "MutantKitTests",
            dependencies: [
                "MutationModel", "SwiftFrontend", "SwiftCoreOperators",
                "ApplePlatformOperators", "MutationPlanner", "MutationExecution", "Reporting", "MuterCompatibility",
                "SwiftPMToolchain", "AppleBuildAdapters", "CLI", "MutantKitSchemataRuntimeC"
            ],
            sources: portableTestSources,
            resources: [.copy("Fixtures")]
        )
    ]
#else
    let hostProducts: [Product] = [
        // `.static`, explicitly: an `xcodebuild`-driven target (see
        // `SchemataXcodeRuntimeAcceptanceTests`) links this via a plain
        // `-L<path> -lMutantKitSchemataRuntime` build-setting override, not
        // through SwiftPM's own dependency graph — that needs one discrete
        // `.a` file (`libMutantKitSchemataRuntime.a`, named after this
        // *product*, not the `MutantKitSchemataRuntimeC` target it wraps)
        // at a known, stable name, not whatever an "automatic" product
        // would produce.
        .library(name: "MutantKitSchemataRuntime", type: .static, targets: ["MutantKitSchemataRuntimeC"])
    ]

    let hostTargets: [Target] = [
        // MARK: Schemata runtime

        // Linked into a mutated build under test, never into MutantKit
        // itself — the target-under-test's process calls
        // `__mutantkitIsActive`, MutantKit's own process never does. A
        // plain C target (not Swift) so it imports into any Swift module
        // with no ABI-stability requirements of its own, and so it can be
        // built once and reused verbatim regardless of which Swift version
        // the target under test compiles with.
        .target(name: "MutantKitSchemataRuntimeC"),

        // Classifies which mutations of a plan a schemata run can embed: it runs
        // SchemataChunkPlanner.plan (the same target-resolution/registry
        // machinery a real run uses) to determine authoritative embedded
        // membership, not just a lowerer's own `analyze()`. See
        // Sources/SchemataEligibilityClassifier/EligibilityClassification.swift's
        // doc comment. `MutantKitTests` `@testable import`s it.
        .executableTarget(
            name: "SchemataEligibilityClassifier",
            dependencies: [
                "MutationModel", "SwiftFrontend", "SwiftCoreOperators", "MutationPlanner", "AppleBuildAdapters",
                .product(name: "ArgumentParser", package: "swift-argument-parser")
            ]
        ),

        // MARK: Tests

        .testTarget(
            name: "MutantKitTests",
            dependencies: [
                "MutationModel", "SwiftFrontend", "SwiftCoreOperators",
                "ApplePlatformOperators", "MutationPlanner", "MutationExecution",
                "AppleBuildAdapters", "Reporting", "MuterCompatibility", "SwiftPMToolchain",
                "CLI", "SchemataEligibilityClassifier",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                // Not imported by any test file — a target dependency here
                // exists only so `swift build --build-tests` (already run
                // before every test invocation) also produces
                // `libMutantKitSchemataRuntime.a`. `SchemataXcodeRuntimeAcceptanceTests`
                // needs that file to already exist, the same way
                // `AcceptanceSupport.binary()` needs the `mutantkit`
                // executable to already exist — neither acceptance suite
                // shells out to `swift build` itself, which from inside an
                // already-running `swift test` would deadlock on this
                // package's own build lock.
                "MutantKitSchemataRuntimeC"
            ],
            resources: [.copy("Fixtures")]
        )
    ]
#endif

let package = Package(
    name: "MutantKit",
    platforms: [.macOS(.v14)],
    products: portableProducts + hostProducts,
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-syntax.git", from: "604.0.0"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.8.0"),
        .package(url: "https://github.com/jpsim/Yams.git", from: "6.2.0"),
        // The one crypto API on every platform (`import Crypto`). Pinned to one
        // exact version so SHA-256 / hashing cannot move without a deliberate
        // edit here. 5.x needs Swift 6.2+ (Xcode 26+); 6.4.2 and 26.6 both qualify.
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "5.2.0")
    ],
    targets: portableTargets + hostTargets
)
