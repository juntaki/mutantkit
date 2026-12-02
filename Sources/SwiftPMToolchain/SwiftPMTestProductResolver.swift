import Foundation

/// Resolves the one thing the direct coverage path needs before it can run a SwiftPM
/// package's tests itself: the test binary inside the built products directory.
///
/// Deliberately narrow, and all-or-nothing: an ambiguous or missing product is `nil`,
/// never a guess at which one the caller probably meant, since a silently wrong binary
/// would make every test in it measure the wrong product's coverage.
///
/// The layout is the OS seam. macOS: a `<Name>.xctest` *bundle directory* whose Mach-O
/// is `Contents/MacOS/<Name>`. Linux: SwiftPM links all test targets into one ELF
/// executable called `<Name>.xctest` directly in the products directory.
public enum SwiftPMTestProductResolver {
    /// - Parameter productsDirectory: the package's `.build/debug` (SwiftPM's own relative
    ///   symlink to `.build/<triple>/debug`); not re-derived here, so this stays testable
    ///   against a hand-built directory tree.
    /// - Returns: `nil` when zero or more than one top-level `.xctest` product exists, or
    ///   the resolved product has no binary of the platform's shape.
    public static func resolve(
        productsDirectory: URL, platform: HostPlatform = .current, fileManager: FileManager = .default
    ) -> URL? {
        // `FileManager.contentsOfDirectory(at:)` fails closed with ENOTDIR on SwiftPM's
        // `.build/debug` symlink unless it is resolved first.
        let resolvedDirectory = productsDirectory.resolvingSymlinksInPath()
        guard let entries = try? fileManager.contentsOfDirectory(
            at: resolvedDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return nil }

        let products = entries.filter { $0.pathExtension == "xctest" }
        guard products.count == 1, let product = products.first else { return nil }

        var isDirectory: ObjCBool = false
        switch platform {
        case .macOS:
            let binaryName = product.deletingPathExtension().lastPathComponent
            let binaryPath = product
                .appendingPathComponent("Contents", isDirectory: true)
                .appendingPathComponent("MacOS", isDirectory: true)
                .appendingPathComponent(binaryName, isDirectory: false)
            guard fileManager.fileExists(atPath: binaryPath.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
                return nil
            }
            return binaryPath
        case .linux:
            guard fileManager.fileExists(atPath: product.path, isDirectory: &isDirectory), !isDirectory.boolValue,
                  fileManager.isExecutableFile(atPath: product.path)
            else { return nil }
            return product
        }
    }

    /// The test-bundle binary for `testTarget` in a macOS package whose test targets each build their own
    /// `.xctest` bundle (Xcode 27). Named by the target, never guessed among several: `nil` when no bundle
    /// carries that name or its binary is missing.
    ///
    /// Linux links every test target into the one image `resolve(productsDirectory:)` names, whatever the target.
    public static func resolve(
        productsDirectory: URL, testTarget: String, platform: HostPlatform = .current, fileManager: FileManager = .default
    ) -> URL? {
        if platform == .linux {
            return resolve(productsDirectory: productsDirectory, platform: .linux, fileManager: fileManager)
        }
        let binary = productsDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("\(testTarget).xctest/Contents/MacOS/\(testTarget)", isDirectory: false)
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: binary.path, isDirectory: &isDirectory), !isDirectory.boolValue else { return nil }
        return binary
    }
}
