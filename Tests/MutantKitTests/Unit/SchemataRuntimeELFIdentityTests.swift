@testable import AppleBuildAdapters
import Foundation
import MutantKitSchemataRuntimeC
import Testing

/// The runtime's ELF identity rule (`mutantkit_v3_uuid_from_gnu_notes`) against the same vectors the Swift side
/// (`SchemataImageIdentity`) is tested with: both must cut the same 16 bytes from the same build-id note, or the
/// receipt and the transcript name different images and the activation proof can never match.
@Suite("The runtime and the receipt cut the same image identity from a GNU build-id note")
struct SchemataRuntimeELFIdentityTests {
    private func identity(ofNotes notes: [UInt8]) -> String? {
        var out = [UInt8](repeating: 0, count: 16)
        let found = notes.withUnsafeBufferPointer { buffer in
            mutantkit_v3_uuid_from_gnu_notes(buffer.baseAddress, buffer.count, &out)
        }
        return found ? out.map { String(format: "%02x", $0) }.joined() : nil
    }

    @Test("A 20-byte and an exactly-16-byte build-id give the shared vectors' identities")
    func sharedVectors() {
        let sha1 = MinimalELF.buildIDNote(SchemataImageIdentityVectors.sha1BuildID)
        let exact = MinimalELF.buildIDNote(SchemataImageIdentityVectors.exactBuildID)
        #expect(identity(ofNotes: sha1) == SchemataImageIdentityVectors.sha1Identity)
        #expect(identity(ofNotes: exact) == SchemataImageIdentityVectors.exactIdentity)
    }

    @Test("A short build-id, a second build-id, no build-id and a malformed table are all refused")
    func failsClosed() {
        #expect(identity(ofNotes: MinimalELF.buildIDNote(Array(1 ... 15))) == nil)
        #expect(identity(ofNotes: MinimalELF.buildIDNote(Array(0 ..< 20)) + MinimalELF.buildIDNote(Array(1 ... 20))) == nil)
        #expect(identity(ofNotes: []) == nil)
        #expect(identity(ofNotes: MinimalELF.buildIDNote(Array(0 ..< 20), owner: "XYZ\0")) == nil)
        #expect(identity(ofNotes: MinimalELF.buildIDNote(Array(0 ..< 20), type: 1)) == nil)
        // A descriptor size that runs past the segment.
        var truncated = MinimalELF.buildIDNote(Array(0 ..< 20))
        truncated.removeLast(8)
        #expect(identity(ofNotes: truncated) == nil)
    }

    @Test("Other notes around the build-id are skipped, and trailing padding does not matter")
    func skipsUnrelatedNotes() {
        let other = MinimalELF.buildIDNote([1, 2, 3, 4, 5, 6, 7, 8], owner: "GNU\0", type: 5)
        let notes = other + MinimalELF.buildIDNote(SchemataImageIdentityVectors.sha1BuildID) + [0, 0, 0, 0]
        #expect(identity(ofNotes: notes) == SchemataImageIdentityVectors.sha1Identity)
    }
}
