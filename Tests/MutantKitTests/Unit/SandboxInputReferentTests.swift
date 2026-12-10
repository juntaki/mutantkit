@testable import CLI
import Foundation
import MutationExecution
import Testing

/// A symbolic link is copied as a link, so what a sandbox reads through one
/// that leaves the copied trees is part of the run's inputs too.
@Suite("Sandbox input identity: symbolic link referents")
struct SandboxInputReferentTests {
    private let base: URL
    private let root: URL
    private let outside: URL

    init() throws {
        let temporary = TestTemp.root.appendingPathComponent("SandboxInputReferent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        base = URL(fileURLWithPath: try #require(CanonicalPath.resolve(temporary.path)))
        root = base.appendingPathComponent("project")
        outside = base.appendingPathComponent("outside")
        for directory in [root, outside] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    private func write(_ text: String, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func link(_ name: String, to target: String) throws {
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent(name).path, withDestinationPath: target)
    }

    private func digest() throws -> String {
        try SandboxInputClosure.capture(layout: .projectOnly(canonicalProjectRoot: root.path))
            .digest(excludingProjectRelativePaths: [])
    }

    @Test("Changing a file an absolute link points at changes the digest")
    func externalFileReferent() throws {
        let file = outside.appendingPathComponent("Shared.swift")
        try write("let shared = 1\n", file)
        try link("Shared.swift", to: file.path)

        let before = try digest()
        try write("let shared = 2\n", file)
        #expect(try digest() != before)
    }

    @Test("A referent appearing behind a dangling absolute link changes the digest")
    func danglingReferent() throws {
        let file = outside.appendingPathComponent("Later.swift")
        try link("Later.swift", to: file.path)
        let before = try digest()
        try write("let later = 1\n", file)
        #expect(try digest() != before)
    }

    /// The link is recreated verbatim, so it resolves from the sandbox's own
    /// location, which is not where the source's target is.
    @Test("A relative link out of the sandbox cannot be proven", arguments: [
        "../outside/Shared.swift", "../../../.build/gen.swift", "..", "Here/../escaped.swift", "HERE/../escaped.swift"
    ])
    func relativeEscape(target: String) throws {
        try link("Here", to: ".")
        try link("Escape", to: target)
        #expect(throws: SandboxInputClosureError.self) { try digest() }
    }

    @Test("A link to an absolute path into excluded build output reads that output")
    func absoluteLinkIntoExcludedOutput() throws {
        let output = root.appendingPathComponent(".build/gen.swift")
        try write("let gen = 1\n", output)
        try link("Gen.swift", to: output.path)

        let before = try digest()
        try write("let gen = 2\n", output)
        #expect(try digest() != before)
    }

    @Test("A relative link inside the project adds nothing beyond the copied entries")
    func internalLink() throws {
        try write("let a = 1\n", root.appendingPathComponent("Sources/A.swift"))
        try link("Alias", to: "Sources")
        try link("Sources/Up", to: "../Sources/A.swift")
        try link("Output", to: ".build/out")
        try link("LoopA", to: "LoopB")
        try link("LoopB", to: "LoopA")

        let before = try digest()
        try write("output\n", root.appendingPathComponent(".build/out"))
        #expect(try digest() == before)
    }

    @Test("An absolute link to a directory cannot be proven")
    func directoryReferent() throws {
        try link("Vendor", to: outside.path)
        #expect(throws: SandboxInputClosureError.self) { try digest() }
    }

    @Test("A referent that cannot be read is not the same as a missing one")
    func unreadableReferent() throws {
        let locked = outside.appendingPathComponent("locked")
        try write("let hidden = 1\n", locked.appendingPathComponent("Hidden.swift"))
        try link("Hidden.swift", to: locked.appendingPathComponent("Hidden.swift").path)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }

        #expect(throws: SandboxInputClosureError.self) { try digest() }
    }

    @Test("A path whose metadata cannot be read is not reported absent")
    func unreadableMetadata() throws {
        let locked = root.appendingPathComponent("locked")
        try write("x\n", locked.appendingPathComponent("file"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }

        #expect(throws: RunContextProbeError.self) {
            try RunContextProbe.contentIdentity(of: locked.appendingPathComponent("file"), path: "locked/file")
        }
        #expect(try RunContextProbe.contentIdentity(of: root.appendingPathComponent("gone"), path: "gone") == "absent")
    }
}
