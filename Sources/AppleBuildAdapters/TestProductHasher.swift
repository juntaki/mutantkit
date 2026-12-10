import Foundation
import MutationExecution
import MutationModel
import SwiftPMToolchain

/// Hashes built test products so a mutant's binary can be proven different
/// from the baseline's.
///
/// Only the executable code inside each test bundle is hashed — not the bundle,
/// and not even the whole binary. `MachOCodeHash` explains why in detail; the
/// short version is that two builds of identical source differ in their UUID,
/// embedded `#file` paths and coverage tables, so any broader hash would report
/// every mutant as activated and prove nothing.
///
/// The hash covers the complete inventory of images or does not exist: a subset
/// that happens to be readable proves neither "identical" nor "changed".
enum TestProductHasher {
    /// Combines the code of every image under `directory` into one fingerprint.
    ///
    /// The inventory is every test, framework, app, extension and XPC bundle executable and every
    /// `.dylib`, however deeply nested, named by its products-relative path. Static archives are not
    /// images (their code is hashed in whatever links them), and a bundle that declares no executable
    /// and holds none is resource-only.
    ///
    /// Returns `nil` when there is no image, or when any part of the inventory cannot be listed,
    /// located or hashed. The caller must treat that as "activation unproven".
    static func hash(
        productsDirectory directory: URL, workspaceRoot: URL, platform: HostPlatform = .current,
        refused: (String) -> Void = ProductRefusalLog.shared.warnOnce
    ) -> ProductFingerprint? {
        if platform == .linux { return linuxHash(productsDirectory: directory, workspaceRoot: workspaceRoot, refused: refused) }
        do {
            let images = try images(in: directory)
            guard !images.isEmpty else { throw Refusal(reason: "no test product image") }
            return try fingerprint(of: images.map { identity, url in
                guard let hash = MachOCodeHash.codeHash(ofBinaryAt: url, workspaceRoot: workspaceRoot) else {
                    throw Refusal(reason: "cannot hash \(identity)")
                }
                return (identity, hash)
            })
        } catch {
            let reason = (error as? Refusal)?.reason ?? "\(error)"
            refused("""
            incomplete build product inventory in \(directory.lastPathComponent) (\(reason)); \
            mutant activation is unproven
            """)
            return nil
        }
    }

    private static func fingerprint(of components: [(String, String)]) -> ProductFingerprint {
        // Sorted by identity so directory enumeration order, which is not stable across machines,
        // cannot change either digest.
        let sorted = components.sorted { $0.0 < $1.0 }
        return ProductFingerprint(
            content: ContentHash.of(sorted.map { "\($0.0):\($0.1)" }.joined(separator: "\n")),
            inventory: ContentHash.of(sorted.map(\.0).joined(separator: "\n"))
        )
    }

    /// Linux: with the native build system (`HostToolchain.buildSystemArguments`) SwiftPM links every test target,
    /// the module under test statically linked in, into one `<Package>PackageTests.xctest` executable directly in
    /// the products directory; a package's dynamic-library products are `<Name>.so` files beside it. Nothing is
    /// nested. Each is hashed by `ELFCodeHash` and combined by file name, exactly as
    /// the macOS bundles are. A product that cannot be read makes the whole hash `nil`: leaving it out
    /// would let a mutation confined to it read as "identical product". Which product was refused, and
    /// why, goes to `refused` (once per product name and reason, since every mutant's build repeats it):
    /// otherwise a run whose every mutant is an infrastructure result would not say which file to look at.
    static func linuxHash(
        productsDirectory directory: URL, workspaceRoot: URL,
        refused: (String) -> Void = ProductRefusalLog.shared.warnOnce
    ) -> ProductFingerprint? {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory.resolvingSymlinksInPath(), includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            refused("cannot list the build products directory \(directory.lastPathComponent); mutant activation is unproven")
            return nil
        }
        let products = entries.filter { entry in
            ["so", "xctest"].contains(entry.pathExtension)
                && (try? entry.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
        guard !products.isEmpty else {
            refused("""
            no .xctest or .so build product in \(directory.lastPathComponent); mutant activation is unproven, \
            so every mutant is an infrastructure result
            """)
            return nil
        }

        var components: [(String, String)] = []
        for product in products {
            do {
                try components.append((product.lastPathComponent, ELFCodeHash.codeHash(ofBinaryAt: product, workspaceRoot: workspaceRoot)))
            } catch {
                refused("""
                cannot hash build product \(product.lastPathComponent) (\(error)); mutant activation \
                is unproven, so every mutant is an infrastructure result
                """)
                return nil
            }
        }
        return fingerprint(of: components)
    }

    private struct Refusal: Error {
        let reason: String
    }

    /// Bundle kinds with an executable of their own.
    ///
    /// `.xctest` alone is not enough: a Swift package statically links the module under test into
    /// the test bundle, but an Xcode project keeps the code in its own framework or app, and the
    /// `.xctest` merely links against it.
    private static let bundleExtensions: Set<String> = [
        "xctest", "framework", "app", "appex", "bundle", "xpc", "plugin", "systemextension", "dext"
    ]

    /// Also picks up Xcode's loose `<Target>.debug.dylib`: with "Debug Dylib" builds (the default
    /// for Debug/simulator) a target's code lives there and its executable is a near-empty stub.
    private static let looseDylibExtension = "dylib"

    /// Every image under `directory`, keyed by canonical products-relative path, so an image
    /// reachable under two names (a versioned framework's top-level symlink) is counted once.
    private static func images(in directory: URL) throws -> [String: URL] {
        // SwiftPM publishes `.build/debug` as a symlink to the real per-architecture directory, and
        // the enumerator will not traverse a symlink handed to it as its root.
        let root = try canonicalPath(directory)
        var unlisted: String?
        guard let enumerator = FileManager.default.enumerator(
            at: URL(fileURLWithPath: root, isDirectory: true),
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey],
            options: [.skipsHiddenFiles],
            errorHandler: { url, _ in
                unlisted = url.lastPathComponent
                return false
            }
        ) else { throw Refusal(reason: "cannot list the products directory") }

        var images: [String: URL] = [:]
        func add(_ url: URL) throws {
            let path = try canonicalPath(url)
            guard path.hasPrefix(root + "/") else {
                throw Refusal(reason: "\(url.lastPathComponent) links outside the products directory")
            }
            let image = URL(fileURLWithPath: path)
            if try !isStaticArchive(image) { images[String(path.dropFirst(root.count + 1))] = image }
        }

        for case let url as URL in enumerator {
            // Debug information, never loaded as code.
            if url.pathExtension == "dSYM" {
                enumerator.skipDescendants()
                continue
            }
            let isDylib = url.pathExtension == looseDylibExtension
            guard isDylib || bundleExtensions.contains(url.pathExtension) else { continue }
            let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            if values.isSymbolicLink == true {
                // Not followed: a target inside the products is enumerated where it really is.
                guard try canonicalPath(url).hasPrefix(root + "/") else {
                    throw Refusal(reason: "\(url.lastPathComponent) links outside the products directory")
                }
                if isDylib { try add(url) }
            } else if isDylib {
                try add(url)
            } else if values.isDirectory == true, let executable = try executable(inBundle: url) {
                try add(executable)
            }
        }
        if let unlisted { throw Refusal(reason: "cannot list \(unlisted)") }
        return images
    }

    private static func canonicalPath(_ url: URL) throws -> String {
        guard let resolved = realpath(url.path, nil) else {
            throw Refusal(reason: "cannot resolve \(url.lastPathComponent)")
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func isStaticArchive(_ url: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let magic = Data("!<arch>\n".utf8)
        let header = try handle.read(upToCount: 24) ?? Data()
        if header.starts(with: magic) { return true }
        // A universal archive: a fat header whose first slice is itself an archive.
        let isFat64 = header.starts(with: [0xCA, 0xFE, 0xBA, 0xBF])
        guard header.count == 24, isFat64 || header.starts(with: [0xCA, 0xFE, 0xBA, 0xBE]) else { return false }
        let offset = header[16 ..< (isFat64 ? 24 : 20)].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        try handle.seek(toOffset: offset)
        return try handle.read(upToCount: magic.count) == magic
    }

    /// The Mach-O inside a bundle, or `nil` for a resource-only bundle.
    ///
    /// macOS bundles nest the binary under `Contents/MacOS`, versioned frameworks under
    /// `Versions/A`, and iOS bundles put it at the top level.
    private static func executable(inBundle bundle: URL) throws -> URL? {
        let manager = FileManager.default
        let plist = ["Contents/Info.plist", "Versions/A/Resources/Info.plist", "Info.plist"]
            .map { bundle.appendingPathComponent($0) }
            .first { manager.fileExists(atPath: $0.path) }
        let info = try plist.map { url -> [String: Any] in
            let parsed = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
            guard let dictionary = parsed as? [String: Any] else {
                throw Refusal(reason: "unreadable Info.plist in \(bundle.lastPathComponent)")
            }
            return dictionary
        }
        let declared = info?["CFBundleExecutable"] as? String
        let name = declared ?? bundle.deletingPathExtension().lastPathComponent
        let found = ["Contents/MacOS/\(name)", "Versions/A/\(name)", name]
            .map { bundle.appendingPathComponent($0) }
            .first { manager.fileExists(atPath: $0.path) }
        if let found { return found }
        // SwiftPM's resource bundles can lack an Info.plist altogether; no other kind may.
        guard declared == nil, info != nil || bundle.pathExtension == "bundle" else {
            throw Refusal(reason: "missing executable in \(bundle.lastPathComponent)")
        }
        return nil
    }
}

/// Writes each product refusal to stderr once per process: the same unhashable product is
/// refused again on every mutant's build, and one line says all there is to say.
final class ProductRefusalLog: @unchecked Sendable {
    static let shared = ProductRefusalLog()
    private let lock = NSLock()
    private var written = Set<String>()
    private let write: @Sendable (String) -> Void

    init(write: @escaping @Sendable (String) -> Void = StderrDiagnostics.warning) {
        self.write = write
    }

    func warnOnce(_ message: String) {
        let isNew = lock.withLock { written.insert(message).inserted }
        if isNew { write(message) }
    }
}
