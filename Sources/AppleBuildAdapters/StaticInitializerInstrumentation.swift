import Foundation
import MutationModel
import SwiftFrontend

/// The source files a coverage build had rewritten, with what they held before.
///
/// Shared by the SwiftPM and the Xcode coverage builds: a static or global initializer has no
/// coverage counter of its own (for a constant such as `= true` the compiler emits no code and no
/// coverage region at all), so each coverage build wraps it in a closure first (see
/// `StaticInitializerCoverageWrapper`).
struct StaticInitializerInstrumentation {
    let originals: [(url: URL, data: Data)]

    /// Rewrites every file in `urls` that has an eligible initializer. `nil`, with every source
    /// untouched, when there is nothing to wrap.
    static func rewrite(_ urls: [URL]) -> StaticInitializerInstrumentation? {
        var originals: [(url: URL, data: Data)] = []
        for url in urls {
            guard let data = try? Data(contentsOf: url),
                  let rewritten = StaticInitializerCoverageWrapper.rewrite(
                      String(decoding: data, as: UTF8.self), isMainFile: url.lastPathComponent == "main.swift"
                  ),
                  (try? Data(rewritten.utf8).write(to: url, options: .atomic)) != nil
            else { continue }
            originals.append((url, data))
        }
        return originals.isEmpty ? nil : StaticInitializerInstrumentation(originals: originals)
    }

    /// Puts the original sources back. The sandbox is the one the baseline ran in, and in isolated mode
    /// mutants are applied to it afterwards. Returns the files that could not be written back (each
    /// is tried twice): those are still wrapped, so later mutants in them would be refused by their
    /// anchor checks. An empty list means the sandbox is whole again.
    @discardableResult
    func restore() -> [URL] {
        originals.compactMap { url, data in
            for _ in 0 ..< 2 where (try? data.write(to: url, options: .atomic)) != nil { return nil }
            return url
        }
    }

    /// `restore()`, with a failure made loud: an operational failure, never a silent one.
    @discardableResult
    func restoreReportingFailures(
        emit: (String) -> Void = { StderrDiagnostics.write($0) }
    ) -> Bool {
        let failed = restore()
        guard !failed.isEmpty else { return true }
        let names = failed.map(\.lastPathComponent).sorted().joined(separator: ", ")
        emit(
            "error: could not restore the coverage-instrumented sources (\(names)); they stay wrapped in the " +
                "sandbox, so mutants in them will fail their anchor checks. Re-run to rebuild the sandbox.\n"
        )
        return false
    }
}
