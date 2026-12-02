import Foundation
import MutationExecution
import MutationModel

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
    /// One readable `platform:… OS:… name:…` line per available destination,
    /// in listing order (what `mutantkit doctor` shows).
    public let descriptions: [String]

    public init(scheme: String, identifiers: some Sequence<String>, descriptions: [String] = []) {
        self.scheme = scheme
        self.identifiers = Set(identifiers.map { $0.uppercased() })
        self.descriptions = descriptions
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
        var descriptions: [String] = []
        for rawLine in output.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Available destinations") {
                inAvailable = true
                sawAvailable = true
            } else if line.hasPrefix("Ineligible destinations") {
                inAvailable = false
            } else if inAvailable, line.hasPrefix("{"), let id = field("id", inLine: line) {
                identifiers.append(id)
                descriptions.append(describe(line))
            }
        }
        return sawAvailable
            ? SchemeDestinations(scheme: scheme, identifiers: identifiers, descriptions: descriptions) : nil
    }

    private static func describe(_ line: String) -> String {
        line.trimmingCharacters(in: CharacterSet(charactersIn: "{} "))
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("platform:") || $0.hasPrefix("name:") || $0.hasPrefix("OS:") }
            .joined(separator: " ")
    }

    /// The part of `tests.extraArguments` that can change which destinations a
    /// scheme lists: `-sdk`/`-configuration`/`-arch` with their value, and
    /// `KEY=VALUE` build settings. Test-only options (`-testPlan`,
    /// `-only-testing:`, `-destination`, …) are dropped: `-showdestinations`
    /// rejects some of them, which would turn a good scheme into "unknown".
    static func listingArguments(from extraArguments: [String]) -> [String] {
        let valued: Set = ["-sdk", "-configuration", "-arch", "-xcconfig"]
        var kept: [String] = []
        var index = extraArguments.startIndex
        while index < extraArguments.endIndex {
            let argument = extraArguments[index]
            index = extraArguments.index(after: index)
            if valued.contains(argument) {
                if index < extraArguments.endIndex {
                    kept += [argument, extraArguments[index]]
                    index = extraArguments.index(after: index)
                }
            } else if argument.hasPrefix("-") {
                // A dropped option: its separate value (`-destination id=X`)
                // goes with it, never read as a build setting.
                if index < extraArguments.endIndex, !extraArguments[index].hasPrefix("-") {
                    index = extraArguments.index(after: index)
                }
            } else if let equals = argument.firstIndex(of: "="), equals != argument.startIndex {
                kept.append(argument)
            }
        }
        return kept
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
    static let probeTimeoutSeconds: Double = ToolBudgets.boundedToolSeconds

    /// Asks `xcodebuild` for the available destinations of `scheme`, the
    /// scheme the run will build (resolved once by the caller: see
    /// `XcodeSchemeResolver.uniqueScheme(in:logPath:)`, so this probe never
    /// runs a scheme listing of its own).
    ///
    /// `nil` ("unknown", not "the scheme supports nothing") when no single
    /// scheme could be named (`scheme` is `nil`) or when the listing fails or
    /// is unrecognised. A timeout is different: it is thrown, never folded
    /// into "unknown".
    ///
    /// `extraArguments` are the run's configured extra `xcodebuild` arguments
    /// (`tests.extraArguments`); only the listing-relevant ones are passed
    /// (`listingArguments(from:)`) because they change which destinations a
    /// scheme lists. Output the supervisor did not confirm complete is
    /// "unknown", never a partial supported set.
    static func probe(
        scheme: String?,
        shape: XcodeInvocationShape,
        extraArguments: [String],
        in directory: URL,
        processRunner: @escaping ProcessRunner = defaultProcessRunner
    ) async throws -> SchemeDestinations? {
        guard let scheme else { return nil }
        let result: ProcessResult?
        do {
            result = try await processRunner(
                ToolPaths.xcodebuild,
                shape.projectArguments(in: directory) + ["-showdestinations", "-scheme", scheme] + listingArguments(from: extraArguments),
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
        guard let result, result.succeededWithCompleteOutput else { return nil }
        return parse(scheme: scheme, output: String(decoding: result.standardOutput, as: UTF8.self))
    }
}
