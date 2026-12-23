// Foundation is needed off Darwin only.
#if !canImport(Darwin)
    import Foundation
#endif

/// Where the run's fixed cost went, derived from `GateTimingRecorder` spans.
/// Observation only: nothing here feeds scheduling or a verdict.
///
/// Two costs were previously visible only as a gap in `perf` ("other /
/// unaccounted"): the instrumented rebuild that the first per-test coverage unit
/// pays, and the schemata chunk builds.
public struct FixedCostTiming: Codable, Sendable, Hashable {
    /// Wall time of the first coverage-enabled `swift test` of the per-test coverage pass: the instrumented
    /// rebuild of the baseline sandbox plus that first unit's own test run (the two are one process and are not
    /// separable without changing how coverage is measured). Already inside `BaselineRecord.profilingDurationSeconds`.
    /// `nil` when no such run was timed (no per-test coverage pass, a cache hit, or another adapter).
    public let coverageRebuildSeconds: Double?
    /// Schemata chunk builds grouped by target and wave. A wave is a set of chunk builds of one target whose
    /// intervals overlap (chunks that ran concurrently); chunks run one after another fall in different waves.
    public let chunkBuilds: [ChunkBuildWave]
    /// Wall time covered by any chunk build (the union of every build interval, across targets).
    public let chunkBuildWallSeconds: Double

    public struct ChunkBuildWave: Codable, Sendable, Hashable {
        public let target: String
        /// 0-based, in start order within `target`.
        public let wave: Int
        public let chunkCount: Int
        /// Sum of the builds' own durations (CPU-slot time, not wall).
        public let sumSeconds: Double
        /// First start to last end of the wave.
        public let wallSeconds: Double

        public init(target: String, wave: Int, chunkCount: Int, sumSeconds: Double, wallSeconds: Double) {
            self.target = target
            self.wave = wave
            self.chunkCount = chunkCount
            self.sumSeconds = sumSeconds
            self.wallSeconds = wallSeconds
        }
    }

    public var chunkBuildCount: Int { chunkBuilds.reduce(0) { $0 + $1.chunkCount } }
    public var chunkBuildSumSeconds: Double { chunkBuilds.reduce(0) { $0 + $1.sumSeconds } }

    public init(coverageRebuildSeconds: Double?, chunkBuilds: [ChunkBuildWave], chunkBuildWallSeconds: Double) {
        self.coverageRebuildSeconds = coverageRebuildSeconds
        self.chunkBuilds = chunkBuilds
        self.chunkBuildWallSeconds = chunkBuildWallSeconds
    }

    public static let coverageRebuildSpan = "coverage.rebuild"
    public static let chunkBuildSpan = "chunk.build"

    /// `nil` when the spans hold neither a rebuild nor a chunk build, so a run that paid neither says nothing.
    public init?(spans: [GateTimingRecorder.Span]) {
        let rebuild = spans.filter { $0.name == Self.coverageRebuildSpan }.map(\.durationSeconds)
        let builds = spans.filter { $0.name == Self.chunkBuildSpan }
        guard !rebuild.isEmpty || !builds.isEmpty else { return nil }

        var waves: [ChunkBuildWave] = []
        for (target, group) in Dictionary(grouping: builds, by: { $0.target ?? "unknown" }).sorted(by: { $0.key < $1.key }) {
            var wave = 0
            var current: [GateTimingRecorder.Span] = []
            var currentEnd = -Double.infinity
            func flush() {
                guard let first = current.first else { return }
                waves.append(ChunkBuildWave(
                    target: target, wave: wave, chunkCount: current.count,
                    sumSeconds: current.reduce(0) { $0 + $1.durationSeconds },
                    wallSeconds: currentEnd - first.startOffsetSeconds
                ))
                wave += 1
                current = []
            }
            for span in group.sorted(by: { $0.startOffsetSeconds < $1.startOffsetSeconds }) {
                if !current.isEmpty, span.startOffsetSeconds >= currentEnd { flush(); currentEnd = -Double.infinity }
                current.append(span)
                currentEnd = max(currentEnd, span.startOffsetSeconds + span.durationSeconds)
            }
            flush()
        }

        var union = 0.0
        var unionEnd = -Double.infinity
        for span in builds.sorted(by: { $0.startOffsetSeconds < $1.startOffsetSeconds }) {
            let end = span.startOffsetSeconds + span.durationSeconds
            if span.startOffsetSeconds >= unionEnd {
                union += span.durationSeconds
            } else if end > unionEnd {
                union += end - unionEnd
            }
            unionEnd = max(unionEnd, end)
        }
        self.init(
            // Only the first rebuild: later calls are not rebuilds.
            coverageRebuildSeconds: rebuild.first, chunkBuilds: waves, chunkBuildWallSeconds: union
        )
    }
}
