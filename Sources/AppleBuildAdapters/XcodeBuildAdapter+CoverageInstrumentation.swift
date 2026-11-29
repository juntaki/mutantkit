import Foundation
import MutationExecution
import MutationModel
import MutationPlanner

extension XcodeBuildAdapter {
    /// Builds the coverage-instrumented products and hands them to `body`, with the configured sources'
    /// static and global initializers wrapped in closures for as long as `body` runs.
    ///
    /// xccov reports a line only when the compiler emitted a counter for it. A lazy initializer
    /// (`static var enabled = true`) is run once, outside any instrumented function, and a constant one
    /// has no code at all, so without the wrapper (see `StaticInitializerCoverageWrapper`) its line is
    /// absent from the report: unmeasured, and a mutant there can never be shown `noCoverage`. Wrapped,
    /// the initializer is a closure whose own counter sits on the same line, `0` until a test
    /// evaluates it.
    ///
    /// The rewrite adds no line break, so line numbers are unchanged. The sources are restored when
    /// `body` returns. If the wrapped project does not build with coverage, the sources are restored
    /// and the plain coverage build is tried, exactly as before the wrapper existed. With
    /// `retryUnwrappedWhenBodyYieldsNothing` the same happens when `body` yields nothing on the wrapped
    /// build (a wrapped initializer can change behaviour, e.g. `#column`); only for a body that is one
    /// test run, because for the per-test pass a `nil` arrives after the whole pass and a retry would
    /// repeat it.
    func withCoverageBuild<Result>(
        in workspace: URL,
        retryUnwrappedWhenBodyYieldsNothing: Bool = false,
        _ body: (BuildArtifact) async -> Result?
    ) async -> Result? {
        await Self.wrappedThenPlain(
            instrument: { instrumentStaticInitializers(in: workspace) },
            build: { try? await build(in: workspace, enableCoverage: true) },
            retryWhenBodyYieldsNothing: retryUnwrappedWhenBodyYieldsNothing,
            body: body
        )
    }

    /// The control flow of `withCoverageBuild`, with the build and the wrapping injected.
    static func wrappedThenPlain<Result>(
        instrument: () -> StaticInitializerInstrumentation?,
        build: () async -> BuildArtifact?,
        retryWhenBodyYieldsNothing: Bool,
        restoreFailureSink: (String) -> Void = { FileHandle.standardError.write(Data($0.utf8)) },
        body: (BuildArtifact) async -> Result?
    ) async -> Result? {
        if let instrumentation = instrument() {
            let wrappedResult: Result?
            var built = false
            if let artifact = await build() {
                built = true
                wrappedResult = await body(artifact)
            } else {
                wrappedResult = nil
            }
            // A sandbox that stayed wrapped cannot give a plain build, so there is nothing to retry.
            let restored = instrumentation.restoreReportingFailures(emit: restoreFailureSink)
            if let wrappedResult { return wrappedResult }
            // A cancelled run must not start a second build.
            if Task.isCancelled || !restored { return nil }
            if built, !retryWhenBodyYieldsNothing { return nil }
        }
        guard let artifact = await build() else { return nil }
        return await body(artifact)
    }

    func instrumentStaticInitializers(in workspace: URL) -> StaticInitializerInstrumentation? {
        guard let discovery = try? SourceFileWalker(root: workspace, settings: configuration.sources).discover()
        else { return nil }
        // A gap only means fewer files are wrapped: their lines stay unmeasured, which is the conservative side.
        let root = workspace.standardizedFileURL
        return StaticInitializerInstrumentation.rewrite(discovery.files.map { root.appendingPathComponent($0) })
    }
}
