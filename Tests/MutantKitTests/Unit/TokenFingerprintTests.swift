import SwiftFrontend
import SwiftParser
import SwiftSyntax
import Testing

/// The fingerprint window is part of the anchor contract: exactly
/// `contextTokenCount` tokens on each side of the node. Too small and distinct
/// neighbouring sites collide; too large and an unrelated edit just outside the
/// window reports a healthy anchor as stale.
///
/// Around `target` in `f(a, x1, y1, target, y2, y3, z)` the tokens, nearest
/// first, are: before = `,` `y1` `,` | `x1`; after = `,` `y2` `,` | `y3`.
/// The bar marks the edge of the three-token window.
@Suite("Token fingerprint context window")
struct TokenFingerprintTests {
    private static let base = "f(a, x1, y1, target, y2, y3, z)"

    private func fingerprints(_ source: String) throws -> (prefix: String, suffix: String) {
        let tree = Parser.parse(source: source)
        let token = try #require(tree.tokens(viewMode: .sourceAccurate).first { $0.text == "target" })
        let node = try #require(token.parent?.as(DeclReferenceExprSyntax.self))
        return (TokenFingerprint.prefix(of: node), TokenFingerprint.suffix(of: node))
    }

    @Test("The window is three tokens")
    func windowSize() {
        #expect(TokenFingerprint.contextTokenCount == 3)
    }

    @Test("The fourth token before the node is outside the window")
    func fourthTokenBeforeIsIgnored() throws {
        let edited = try fingerprints("f(a, CHANGED, y1, target, y2, y3, z)")

        #expect(try edited.prefix == fingerprints(Self.base).prefix)
    }

    @Test("The fourth token after the node is outside the window")
    func fourthTokenAfterIsIgnored() throws {
        let edited = try fingerprints("f(a, x1, y1, target, y2, CHANGED, z)")

        #expect(try edited.suffix == fingerprints(Self.base).suffix)
    }

    @Test("The third token before the node is inside the window")
    func thirdTokenBeforeIsCovered() throws {
        // The `,` between `x1` and `y1`.
        let edited = try fingerprints("f(a, x1 + y1, target, y2, y3, z)")

        #expect(try edited.prefix != fingerprints(Self.base).prefix)
    }

    @Test("The third token after the node is inside the window")
    func thirdTokenAfterIsCovered() throws {
        // The `,` between `y2` and `y3`.
        let edited = try fingerprints("f(a, x1, y1, target, y2 + y3, z)")

        #expect(try edited.suffix != fingerprints(Self.base).suffix)
    }

    @Test("The nearest tokens are covered on both sides")
    func nearestTokensAreCovered() throws {
        let before = try fingerprints("f(a, x1, y1 + target, y2, y3, z)")
        let after = try fingerprints("f(a, x1, y1, target + y2, y3, z)")
        let base = try fingerprints(Self.base)

        #expect(before.prefix != base.prefix)
        #expect(after.suffix != base.suffix)
    }
}
