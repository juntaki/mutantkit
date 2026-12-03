#if os(Linux)
    @testable import AppleBuildAdapters
    import Foundation
    import Testing

    /// The real compiled runtime on Linux: a C harness linked against `libMutantKitSchemataRuntime.a` registers a
    /// compilation unit and prints the image identity the runtime found for its own call site. It must equal what
    /// `ELFReceiptExtractor` reads from the same harness binary, which is the match the activation proof relies on.
    @Suite("Schemata runtime on Linux: the image identity is the receipt's", .subprocessExclusive)
    struct SchemataRuntimeELFHarnessTests {
        private static let source = """
        #include "mutantkit_protocol_v3.h"
        #include <stdio.h>
        int main(void) {
            const mutantkit_unit_descriptor_v3_t *d = mutantkit_register_unit_v3(
                "abababababababababababababababababababababababababababababababab",
                "cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd");
            if (d == NULL) { printf("REGISTER_FAILED\\n"); return 2; }
            return 0;
        }
        """

        private func run(
            _ executable: String, _ arguments: [String], environment: [String: String]? = nil
        ) throws -> (status: Int32, output: String) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.environment = environment
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }

        @Test("The identity the runtime reports for its own image is the receipt extractor's")
        func runtimeMatchesExtractor() throws {
            let root = TestTemp.root.appendingPathComponent("mutantkit-elf-harness-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let sourceURL = root.appendingPathComponent("harness.c")
            try Data(Self.source.utf8).write(to: sourceURL)
            let binary = root.appendingPathComponent("harness")
            let includeDir = Acceptance.packageRoot.appendingPathComponent("Sources/MutantKitSchemataRuntimeC/include")
            let library = Acceptance.packageRoot.appendingPathComponent(".build/debug/libMutantKitSchemataRuntime.a")

            // The default id style of the linker is not relied on: the runtime refuses an id under 16 bytes.
            let compile = try run("/usr/bin/env", [
                "clang", "-I", includeDir.path, sourceURL.path, library.path, "-ldl", "-lpthread", "-Wl,--build-id=sha1", "-o", binary.path
            ])
            try #require(compile.status == 0, "harness compile failed: \(compile.output)")

            // Registering with a requested token writes a STARTUP record carrying the image identity; it is
            // the 16 bytes at offset 116 of the 136-byte record, before the 4-byte runtime ABI (see mutantkit_protocol_v3.h).
            let transcript = root.appendingPathComponent("transcript.bin")
            let ran = try run(binary.path, [], environment: [
                "MUTANTKIT_SCHEMATA_TOKEN": "1:1",
                "MUTANTKIT_SCHEMATA_RUN_ID": String(repeating: "11", count: 16),
                "MUTANTKIT_SCHEMATA_TRANSCRIPT_PATH": transcript.path
            ])
            #expect(ran.status == 0)
            let record = try Data(contentsOf: transcript)
            try #require(record.count == 136, "expected exactly one 136-byte record, got \(record.count) bytes")
            let reported = record[116 ..< 132].map { String(format: "%02x", $0) }.joined()
            let expected = try ELFReceiptExtractor().inspectImage(at: binary).slices.map(\.imageUUID.rawValue)
            #expect([reported] == expected)
        }
    }
#endif
