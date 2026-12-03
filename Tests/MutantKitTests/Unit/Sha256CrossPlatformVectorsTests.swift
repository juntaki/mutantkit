import Foundation
import MutationModel
import Testing

/// SHA-256 is the root of every recorded hash, ID and artifact digest, and it
/// comes from swift-crypto on every platform (macOS used to use CryptoKit). These
/// FIPS 180-4 / NIST vectors are the digests CryptoKit produced, so the same
/// expectations must hold on macOS and Linux through the helpers the product
/// actually calls: any drift would silently re-key plans, evidence and reports.
@Suite("SHA-256 vectors are identical on every platform")
struct Sha256CrossPlatformVectorsTests {
    private struct Vector {
        let label: String
        let input: Data
        let hex: String
    }

    private static let vectors: [Vector] = [
        Vector(
            label: "empty",
            input: Data(),
            hex: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        ),
        Vector(
            label: "abc",
            input: Data("abc".utf8),
            hex: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        ),
        Vector(
            label: "two-block message",
            input: Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8),
            hex: "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
        ),
        Vector(
            label: "one million a",
            input: Data(repeating: UInt8(ascii: "a"), count: 1_000_000),
            hex: "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"
        ),
        Vector(
            label: "non-ASCII UTF-8",
            input: Data("ミュータント".utf8),
            hex: "f7be9ccb98570d178f7ec7b40bf8f34c504e34b4a8a729f473eecd809bccdf91"
        )
    ]

    @Test("ContentHash.of(Data) matches the fixed vectors, with its sha256: prefix")
    func contentHashData() {
        for vector in Self.vectors {
            #expect(ContentHash.of(vector.input) == "sha256:" + vector.hex, "\(vector.label)")
        }
    }

    @Test("ContentHash.of(String) hashes the UTF-8 bytes")
    func contentHashString() {
        #expect(ContentHash.of("abc") == "sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test("ContentHash.shortDigest is the lowercase-hex prefix of the full digest")
    func shortDigest() {
        #expect(ContentHash.shortDigest(of: "abc") == "ba7816bf8f01cfea")
        #expect(ContentHash.shortDigest(of: "abc", length: 8) == "ba7816bf")
    }

    @Test("SHA256Digest.of matches the fixed vectors, without a prefix")
    func proofIdentityDigest() {
        for vector in Self.vectors {
            #expect(SHA256Digest.of(vector.input).rawValue == vector.hex, "\(vector.label)")
        }
        #expect(SHA256Digest.of("abc").rawValue == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test("File hashing agrees with in-memory hashing")
    func fileHashing() throws {
        let url = TestTemp.root
            .appendingPathComponent("sha256-vector-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("abc".utf8).write(to: url)

        #expect(try ContentHash.ofFile(at: url) == ContentHash.of("abc"))
        #expect(try SHA256Digest.ofFile(at: url) == SHA256Digest.of("abc"))
    }
}
