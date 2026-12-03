import Darwin
import Foundation
import Testing

/// A suite run must leave nothing behind in `TMPDIR`: every test directory
/// lives under `TestTemp.root`, which is removed when the process exits.
@Suite("TestTemp: a test run leaves nothing in TMPDIR")
struct TestTempGuardTests {
    @Test("No test reaches the system temp directory except through TestTemp")
    func testsUseTestTempOnly() throws {
        let testsRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
        let support = testsRoot.appendingPathComponent("Support/TestTemp.swift").standardizedFileURL.path
        let walker = try #require(FileManager.default.enumerator(at: testsRoot, includingPropertiesForKeys: nil))
        var offenders: [String] = []
        var scanned = 0
        for case let url as URL in walker where url.pathExtension == "swift" && url.standardizedFileURL.path != support {
            scanned += 1
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() {
                let code = line.trimmingCharacters(in: .whitespaces)
                guard !code.hasPrefix("//") else { continue }
                if code.contains("." + "temporaryDirectory") || code.contains("NSTemporary" + "Directory") {
                    offenders.append("\(url.lastPathComponent):\(index + 1)")
                }
            }
        }
        #expect(scanned > 100, "the guard found only \(scanned) test files; its search root is wrong")
        #expect(offenders.isEmpty, "use TestTemp.root instead of the system temp directory: \(offenders)")
    }

    @Test("The per-process root is named per process and removeTree deletes a tree with unreadable subdirectories")
    func removeTreeDeletesEverything() throws {
        #expect(TestTemp.root.lastPathComponent.hasPrefix("mutantkit-tests-"))
        let tree = TestTemp.root.appendingPathComponent("guard-\(UUID().uuidString)")
        let locked = tree.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: locked.appendingPathComponent("file"))
        chmod(locked.path, 0o000)

        TestTemp.removeTree(atPath: tree.path)
        #expect(!FileManager.default.fileExists(atPath: tree.path))
    }
}
