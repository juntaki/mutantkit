import Foundation
import MutationExecution

/// The simulator devices one scheme can actually build and test on: the
/// *Available destinations* of `xcodebuild -showdestinations -scheme <scheme>`.
///
/// A device that exists in the simulator catalog is not thereby a destination
/// of the scheme (platform, SDK or deployment-target mismatch). Destination
/// resolution takes this set so it picks only among devices the scheme
/// supports and fails explicitly when there are none, instead of handing
/// `xcodebuild` a UDID it will refuse.
public struct SchemeDestinations: Sendable, Equatable {
    public let scheme: String
    /// Uppercased device identifiers of every available destination.
    public let identifiers: Set<String>

    public init(scheme: String, identifiers: some Sequence<String>) {
        self.scheme = scheme
        self.identifiers = Set(identifiers.map { $0.uppercased() })
    }

    public func supports(udid: String) -> Bool {
        identifiers.contains(udid.uppercased())
    }

    /// Parses `-showdestinations` output. Only lines in the *Available*
    /// section count: the *Ineligible* section lists devices the scheme
    /// refuses (with an `error:` field), and a placeholder entry carries no
    /// device identifier a catalog could match.
    /// `nil` when no *Available destinations* header is present: unrecognised
    /// output is "unknown", not "the scheme supports nothing".
    public static func parse(scheme: String, output: String) -> SchemeDestinations? {
        var sawAvailable = false
        var inAvailable = false
        var identifiers: [String] = []
        for rawLine in output.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Available destinations") {
                inAvailable = true
                sawAvailable = true
            } else if line.hasPrefix("Ineligible destinations") {
                inAvailable = false
            } else if inAvailable, line.hasPrefix("{"), let id = field("id", inLine: line) {
                identifiers.append(id)
            }
        }
        return sawAvailable ? SchemeDestinations(scheme: scheme, identifiers: identifiers) : nil
    }

    private static func field(_ key: String, inLine line: String) -> String? {
        let body = line.trimmingCharacters(in: CharacterSet(charactersIn: "{} "))
        for component in body.split(separator: ",") {
            let trimmed = component.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix(key + ":") {
                return String(trimmed.dropFirst(key.count + 1)).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    /// The probe's own budget. `-showdestinations` is a metadata query (it
    /// returns in a few seconds), so a hang is a broken toolchain, not slow
    /// work: it is bounded well below the scheme-listing budget and reported
    /// as `DestinationResolutionError.schemeProbeTimedOut`.
    static let probeTimeoutSeconds: Double = 60

    /// Asks `xcodebuild` for the available destinations of the scheme the run
    /// will build: the configured one, or else the project's only scheme.
    ///
    /// `nil` ("unknown", not "the scheme supports nothing") when no single
    /// scheme can be named here — scheme resolution itself reports zero or
    /// several — or when the listing fails or is unrecognised. A timeout is
    /// different: it is thrown, never folded into "unknown".
    ///
    /// `extraArguments` are the run's configured extra `xcodebuild` arguments
    /// (`tests.extraArguments`, e.g. `-sdk`/`-configuration`), passed through
    /// because they change which destinations a scheme lists.
    static func probe(
        configuredScheme: String?,
        shape: XcodeInvocationShape,
        extraArguments: [String],
        in directory: URL,
        processRunner: @escaping ProcessRunner = defaultProcessRunner
    ) async throws -> SchemeDestinations? {
        let scheme: String
        if let configuredScheme {
            scheme = configuredScheme
        } else {
            let discovery = await XcodeSchemeResolver(
                configuredScheme: nil, shape: shape, processRunner: processRunner
            ).discoverWithDiagnostics(in: directory, logPath: nil)
            try Task.checkCancellation()
            if discovery.lastResult?.timedOut == true {
                throw DestinationResolutionError.schemeProbeTimedOut(
                    scheme: "(scheme discovery: xcodebuild -list)", seconds: XcodeSchemeResolver.schemeListTimeoutSeconds
                )
            }
            guard discovery.schemes.count == 1 else { return nil }
            scheme = discovery.schemes[0]
        }
        let result: ProcessResult?
        do {
            result = try await processRunner(
                ToolPaths.xcodebuild,
                shape.projectArguments(in: directory) + ["-showdestinations", "-scheme", scheme] + extraArguments,
                directory,
                probeTimeoutSeconds
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let aborted as RunAbortedError {
            throw aborted
        } catch {
            result = nil // the process could not be launched: unknown
        }
        if let result, result.timedOut {
            throw DestinationResolutionError.schemeProbeTimedOut(scheme: scheme, seconds: probeTimeoutSeconds)
        }
        guard let result, result.succeeded else { return nil }
        return parse(scheme: scheme, output: String(decoding: result.standardOutput, as: UTF8.self))
    }
}
