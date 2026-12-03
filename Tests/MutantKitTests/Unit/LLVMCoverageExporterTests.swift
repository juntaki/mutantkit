import Foundation
@testable import SwiftPMToolchain
import Testing

@Suite("LLVM coverage exporter")
struct LLVMCoverageExporterTests {
    private let linux = HostToolchain(
        platform: .linux, swift: ToolCommand(executable: "/tc/bin/swift"),
        llvmProfdata: ToolCommand(executable: "/tc/bin/llvm-profdata"), llvmCov: ToolCommand(executable: "/tc/bin/llvm-cov")
    )

    private func recordedExport() throws -> Data {
        let resources = try #require(Bundle.module.resourceURL)
        return try Data(contentsOf: resources.appendingPathComponent("Fixtures/LinuxToolchain/llvm-cov-export.json"))
    }

    private func scratch() throws -> (root: URL, profile: URL) {
        let root = TestTemp.root.appendingPathComponent("mutantkit-llvm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let profile = root.appendingPathComponent("run.profraw")
        try Data("raw".utf8).write(to: profile)
        return (root, profile)
    }

    @Test("Linux runs the toolchain's llvm-profdata then llvm-cov directly, and returns the recorded export untouched")
    func linuxInvocations() async throws {
        let (root, profile) = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let recorded = try recordedExport()
        let log = ToolCallLog()
        let binary = URL(fileURLWithPath: "/work/.build/debug/PkgPackageTests.xctest")

        let result = await LLVMCoverageExporter.export(
            profile: profile, binaries: [binary], scratchDirectory: root.appendingPathComponent("s/c"), toolchain: linux,
            run: { executable, arguments, _, _ in
                log.append("\(executable) \(arguments.joined(separator: " "))")
                let isCov = executable.hasSuffix("llvm-cov")
                return ToolOutput(succeeded: true, outputComplete: true, standardOutput: isCov ? recorded : Data())
            }
        )

        #expect(result == .exported(recorded))
        let lines = log.lines
        #expect(lines.count == 2)
        #expect(lines[0].hasPrefix("/tc/bin/llvm-profdata merge -sparse \(profile.path) -o "))
        #expect(lines[0].hasSuffix(".profdata"))
        let profdata = String(lines[0].split(separator: " ").last ?? "")
        #expect(lines[1] == "/tc/bin/llvm-cov export -skip-functions -instr-profile=\(profdata) \(binary.path)")
    }

    @Test("The recorded Linux export is the llvm.coverage.json.export document the coverage reader consumes")
    func recordedShape() throws {
        let data = try recordedExport()
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(root["type"] as? String == "llvm.coverage.json.export")
        let files = try #require(((root["data"] as? [[String: Any]])?.first)?["files"] as? [[String: Any]])
        #expect(files.first?["filename"] as? String == "/pkg/Sources/main.swift")
        let segments = try #require(files.first?["segments"] as? [[Any]])
        #expect(segments.first?.count == 6)
    }

    @Test("macOS keeps the xcrun spelling; several binaries become -object arguments")
    func argumentShapes() {
        let mac = HostToolchain.xcrun()
        let merge = LLVMCoverageExporter.mergeArguments(
            profile: URL(fileURLWithPath: "/a.profraw"), output: URL(fileURLWithPath: "/a.profdata")
        )
        #expect(mac.llvmProfdata.arguments(merge) == ["llvm-profdata", "merge", "-sparse", "/a.profraw", "-o", "/a.profdata"])
        let args = LLVMCoverageExporter.exportArguments(
            profileData: URL(fileURLWithPath: "/p.profdata"),
            binaries: [URL(fileURLWithPath: "/one"), URL(fileURLWithPath: "/two"), URL(fileURLWithPath: "/three")], textFormat: true
        )
        #expect(args == [
            "export", "-skip-functions", "-format=text", "-instr-profile=/p.profdata", "/one", "-object", "/two", "-object", "/three"
        ])
        #expect(LLVMCoverageExporter.exportArguments(profileData: URL(fileURLWithPath: "/p"), binaries: []) == [])
    }

    @Test("Anything that cannot be proven is unavailable, never a partial export")
    func failClosed() async throws {
        let (root, profile) = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = [URL(fileURLWithPath: "/bin")]
        func run(_ merge: ToolOutput?, _ export: ToolOutput?) async -> LLVMCoverageExporter.ExportResult {
            await LLVMCoverageExporter.export(
                profile: profile, binaries: binary, scratchDirectory: root, toolchain: linux,
                run: { executable, _, _, _ in
                    struct Unlaunchable: Error {}
                    guard let out = executable.hasSuffix("llvm-profdata") ? merge : export else { throw Unlaunchable() }
                    return out
                }
            )
        }
        let good = ToolOutput(succeeded: true, outputComplete: true, standardOutput: Data("{}".utf8))
        let failed = ToolOutput(succeeded: false, outputComplete: true, standardOutput: Data("{}".utf8))
        let truncated = ToolOutput(succeeded: true, outputComplete: false, standardOutput: Data("{".utf8))

        #expect(await run(good, good) == .exported(Data("{}".utf8)))
        #expect(await run(failed, good) == .unavailable(reason: "llvm-profdata merge failed or produced incomplete output"))
        #expect(await run(truncated, good) == .unavailable(reason: "llvm-profdata merge failed or produced incomplete output"))
        #expect(await run(good, failed) == .unavailable(reason: "llvm-cov export failed or produced incomplete output"))
        #expect(await run(good, truncated) == .unavailable(reason: "llvm-cov export failed or produced incomplete output"))
        guard case let .unavailable(reason) = await run(nil, good), reason.hasPrefix("could not launch llvm-profdata") else {
            Issue.record("expected a launch failure"); return
        }
        guard case let .unavailable(reason) = await run(good, nil), reason.hasPrefix("could not launch llvm-cov") else {
            Issue.record("expected a launch failure"); return
        }
    }

    @Test("A missing profile or no binary runs nothing")
    func preconditions() async throws {
        let log = ToolCallLog()
        let run: ToolRunner = { executable, _, _, _ in
            log.append(executable)
            return ToolOutput(succeeded: true, outputComplete: true, standardOutput: Data())
        }
        let missing = await LLVMCoverageExporter.export(
            profile: URL(fileURLWithPath: "/nonexistent/run.profraw"), binaries: [URL(fileURLWithPath: "/b")],
            scratchDirectory: TestTemp.root, toolchain: linux, run: run
        )
        #expect(missing == .unavailable(reason: "no profile at /nonexistent/run.profraw"))

        let (root, profile) = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let none = await LLVMCoverageExporter.export(profile: profile, binaries: [], scratchDirectory: root, toolchain: linux, run: run)
        #expect(none == .unavailable(reason: "no binary to export coverage against"))
        #expect(log.lines.isEmpty)
    }
}
