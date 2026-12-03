import Foundation
import MutationExecution
import MutationModel

/// Exports coverage against every test bundle, not just the one SwiftPM picks.
///
/// SwiftPM writes `codecov/<package>.json` by exporting the merged profile against a single test
/// bundle. On Xcode 27 each test target is its own bundle and links its own code, so a package with
/// several test targets whose bundles link different modules loses the coverage of every module
/// that is not in the chosen bundle: lines its tests do execute come out unexecuted. A map built
/// from that file would name no covering test for them, and a mutant there could be scored without
/// any test that reaches it.
///
/// The export written here uses the same profile with every bundle as an object. It goes next to
/// SwiftPM's file, and `SourceCoverageReader` merges every JSON file in the directory.
enum SwiftPMTestBundleCoverageExport {
    static let outputFileName = "mutantkit-all-test-bundles.json"
    private static let profileFileName = "default.profdata"
    private static let timeoutSeconds: Double = ToolBudgets.coverageExportSeconds

    /// Every `*.xctest` bundle directly under `productsDirectory`, sorted by path, in three kinds:
    /// bundles whose executable was found; `emptyBundles`, which have no executable at all (no
    /// `Contents/MacOS` directory, or an empty one: a leftover that cannot load, so it ran no test);
    /// and `unreadableBundles`, where an executable may exist but was not identified (a listing
    /// error, or files under another name). An export that leaves out a bundle that may have run
    /// tests names no covering test for the lines only it links, so those are kept apart and make
    /// the export incomplete. `nil` when the directory itself cannot be listed.
    struct BundleInventory: Equatable {
        var executables: [URL]
        var emptyBundles: [URL]
        var unreadableBundles: [URL]
    }

    static func testBundleInventory(in productsDirectory: URL, fileManager: FileManager = .default) -> BundleInventory? {
        guard let entries = try? fileManager.contentsOfDirectory(at: productsDirectory, includingPropertiesForKeys: nil) else {
            return nil
        }
        var inventory = BundleInventory(executables: [], emptyBundles: [], unreadableBundles: [])
        for bundle in entries.filter({ $0.pathExtension == "xctest" }).sorted(by: { $0.path < $1.path }) {
            let macOSDirectory = bundle.appendingPathComponent("Contents/MacOS", isDirectory: true)
            let name = bundle.deletingPathExtension().lastPathComponent
            let files: [URL]
            do {
                files = try fileManager.contentsOfDirectory(at: macOSDirectory, includingPropertiesForKeys: nil)
            } catch {
                // Only a directory known not to exist is a bundle with nothing to run; any other
                // failure (permissions, I/O) leaves it unknown whether an executable is there.
                if isNoSuchFile(error) { inventory.emptyBundles.append(bundle) } else { inventory.unreadableBundles.append(bundle) }
                continue
            }
            if let executable = files.first(where: { $0.lastPathComponent == name }) {
                inventory.executables.append(executable)
            } else if files.isEmpty {
                inventory.emptyBundles.append(bundle)
            } else {
                inventory.unreadableBundles.append(bundle)
            }
        }
        return inventory
    }

    private static func isNoSuchFile(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain {
            return nsError.code == NSFileReadNoSuchFileError || nsError.code == NSFileNoSuchFileError
        }
        if nsError.domain == NSPOSIXErrorDomain { return nsError.code == Int(ENOENT) }
        return false
    }

    /// `xcrun llvm-cov export` arguments with the first bundle as the positional binary and every other as `-object`.
    /// `sources`, when given, are the only files the export reports on: llvm-cov takes them as trailing positionals.
    /// `-skip-functions`: the reader uses `files[].segments` only (see `LLVMCoverageExporter.exportArguments`).
    static func exportArguments(profileData: URL, executables: [URL], sources: [URL]? = nil) -> [String] {
        guard let first = executables.first else { return [] }
        var arguments = ["llvm-cov", "export", "-skip-functions", "-format=text", "-instr-profile=\(profileData.path)", first.path]
        for executable in executables.dropFirst() {
            arguments += ["-object", executable.path]
        }
        return arguments + (sources ?? []).map(\.path)
    }

    /// Whether `export` names at least one file. A path filter that matches nothing yields a complete,
    /// well-formed export with no files at all, indistinguishable from "nothing was executed", so
    /// it is never accepted as evidence.
    static func namesAFile(_ export: Data) -> Bool {
        namesAFile(document: try? JSONSerialization.jsonObject(with: export))
    }

    /// `namesAFile(_:)` on an export that is already deserialized, so a caller that also reads it parses it once.
    static func namesAFile(document: Any?) -> Bool {
        guard let root = document as? [String: Any],
              let data = root["data"] as? [[String: Any]] else { return false }
        return data.contains { !(($0["files"] as? [Any]) ?? []).isEmpty }
    }

    /// What `refresh` established about the all-bundles export.
    enum Outcome: Equatable {
        /// Fewer than two runnable bundles: SwiftPM's own file covers the only one.
        /// `skippedBundles` are `.xctest` directories with no executable, left out.
        case notNeeded(skippedBundles: [String])
        /// A fresh export of every runnable bundle was written next to SwiftPM's file.
        /// `skippedBundles` are `.xctest` directories with no executable, left out.
        case exported(skippedBundles: [String])
        /// The export could not be produced completely. SwiftPM's file alone covers only the bundle it
        /// chose, so the coverage directory must not be read as evidence of what the suite executes.
        case incomplete(reason: String)
    }

    /// Runs the `llvm-cov export` and returns its result, or `nil` when it could not be run.
    typealias ExportRunner = @Sendable (_ arguments: [String], _ workingDirectory: URL) async -> ProcessResult?

    static let defaultExportRunner: ExportRunner = { arguments, workingDirectory in
        try? await ProcessSupervisor.run(
            executable: ToolPaths.xcrun,
            arguments: arguments,
            workingDirectory: workingDirectory,
            timeoutSeconds: timeoutSeconds
        )
    }

    /// Replaces the all-bundles export in `codecovDirectory`. A previous export is removed first, and a
    /// removal that fails is `.incomplete`: an older run's coverage must never be merged in. Every
    /// runnable bundle must be exported, successfully and with complete output, and the result
    /// written; any shortfall is `.incomplete` with its reason, never a best-effort partial file.
    ///
    /// A `.xctest` directory with no executable at all (a leftover of an earlier build) cannot load, so it
    /// ran no test and its code is linked into nothing that ran: leaving it out loses no coverage.
    /// It is reported in the outcome rather than disabling coverage for the whole run.
    ///
    /// `sources` restricts the export to those files (the ones a run mutates: nothing else is asked
    /// about), which spares exporting and reading every other file of the package. An export that
    /// names none of them is repeated without the restriction: it cannot tell "no bundle links them" from
    /// "the paths did not match", and the unrestricted export is complete in both cases.
    static func refresh(
        productsDirectory: URL, codecovDirectory: URL, sources: [URL]? = nil, fileManager: FileManager = .default,
        run: ExportRunner = defaultExportRunner
    ) async -> Outcome {
        let output = codecovDirectory.appendingPathComponent(outputFileName)
        if fileManager.fileExists(atPath: output.path) {
            do { try fileManager.removeItem(at: output) } catch {
                return .incomplete(reason: "the previous all-bundles export could not be removed: \(error)")
            }
        }

        guard let inventory = testBundleInventory(in: productsDirectory, fileManager: fileManager) else {
            return .incomplete(reason: "the products directory could not be listed")
        }
        guard inventory.unreadableBundles.isEmpty else {
            let names = inventory.unreadableBundles.map(\.lastPathComponent).joined(separator: ", ")
            return .incomplete(reason: "test bundle executable not identified for: \(names)")
        }
        let skipped = inventory.emptyBundles.map(\.lastPathComponent)
        guard inventory.executables.count > 1 else { return .notNeeded(skippedBundles: skipped) }

        let profile = codecovDirectory.appendingPathComponent(profileFileName)
        guard fileManager.fileExists(atPath: profile.path) else {
            return .incomplete(reason: "\(profileFileName) is missing for a \(inventory.executables.count)-bundle export")
        }

        guard let result = await run(
            exportArguments(profileData: profile, executables: inventory.executables, sources: sources), productsDirectory
        ) else { return .incomplete(reason: "llvm-cov export could not be run") }
        guard result.succeededWithCompleteOutput, !result.standardOutput.isEmpty else {
            return .incomplete(reason: "llvm-cov export failed or its output was incomplete")
        }
        if sources != nil, !namesAFile(result.standardOutput) {
            // No file of the restriction is in any bundle, or the paths did not match: the two look alike, and
            // an export that names nothing proves neither. The whole export is complete either way.
            return await refresh(
                productsDirectory: productsDirectory, codecovDirectory: codecovDirectory, sources: nil,
                fileManager: fileManager, run: run
            )
        }
        do { try result.standardOutput.write(to: output) } catch {
            return .incomplete(reason: "the all-bundles export could not be written: \(error)")
        }
        return .exported(skippedBundles: skipped)
    }
}
