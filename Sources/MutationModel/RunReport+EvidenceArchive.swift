public extension RunReport {
    /// This report with the run's evidence archive recorded and any archive
    /// problems appended to its operational issues. Every verdict, the
    /// integrity record and the score are carried over untouched.
    func attachingEvidenceArchive(
        _ reference: EvidenceArchiveReference?, additionalIssues: [OperationalIssue] = []
    ) -> RunReport {
        RunReport(
            copying: self, evidenceArchive: reference, operationalIssues: operationalIssues + additionalIssues,
            runtimeConfigurationHash: runtimeConfigurationHash, fixedCostTiming: fixedCostTiming
        )
    }

    /// This report with `issues` appended to its operational issues; nothing else changes.
    func appendingOperationalIssues(_ issues: [OperationalIssue]) -> RunReport {
        attachingEvidenceArchive(evidenceArchive, additionalIssues: issues)
    }

    /// This report with the run-time configuration identity recorded. The one
    /// place it is stamped: the run command derives it once from the as-configured
    /// (profile-unresolved) configuration and applies it to whatever the engine returned.
    func recordingRuntimeConfigurationHash(_ hash: String) -> RunReport {
        RunReport(
            copying: self, evidenceArchive: evidenceArchive, operationalIssues: operationalIssues,
            runtimeConfigurationHash: hash, fixedCostTiming: fixedCostTiming
        )
    }

    /// This report with the run's fixed-cost timing recorded; nothing else changes.
    func recordingFixedCostTiming(_ timing: FixedCostTiming?) -> RunReport {
        RunReport(
            copying: self, evidenceArchive: evidenceArchive, operationalIssues: operationalIssues,
            runtimeConfigurationHash: runtimeConfigurationHash, fixedCostTiming: timing
        )
    }

    private init(
        copying other: RunReport, evidenceArchive: EvidenceArchiveReference?, operationalIssues: [OperationalIssue],
        runtimeConfigurationHash: String?, fixedCostTiming: FixedCostTiming?
    ) {
        schemaVersion = other.schemaVersion
        planID = other.planID
        workUnitID = other.workUnitID
        resultWorkUnitIDs = other.resultWorkUnitIDs
        configurationHash = other.configurationHash
        self.runtimeConfigurationHash = runtimeConfigurationHash
        executionImplementationVersion = other.executionImplementationVersion
        startedAt = other.startedAt
        finishedAt = other.finishedAt
        projectRoot = other.projectRoot
        toolchain = other.toolchain
        baseline = other.baseline
        results = other.results
        integrity = other.integrity
        score = other.score
        batchExecution = other.batchExecution
        executionStrategy = other.executionStrategy
        self.operationalIssues = operationalIssues
        self.evidenceArchive = evidenceArchive
        interruption = other.interruption
        self.fixedCostTiming = fixedCostTiming
    }
}
