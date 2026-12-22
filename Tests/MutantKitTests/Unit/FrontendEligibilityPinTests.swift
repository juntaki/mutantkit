import MutationModel
import SwiftFrontend
import SwiftParser
import SwiftSyntax
import Testing

@Suite("Declaration identity of subscripts, enum cases and macros")
struct DeclarationIdentityComponentTests {
    private func identity(of source: String, at tokenText: String = "true") throws -> String {
        let tree = Parser.parse(source: source)
        let token = try #require(tree.tokens(viewMode: .sourceAccurate).first { $0.text == tokenText })
        return DeclarationIdentityResolver.identity(for: token).description
    }

    @Test("A subscript contributes its name and argument labels")
    func subscriptComponent() throws {
        #expect(try identity(of: "struct S { subscript(row i: Int, _ j: Int) -> Bool { true } }") == "S.subscript(row:_:)")
    }

    @Test("An enum case contributes its element names, joined for a multi-element declaration")
    func enumCaseComponent() throws {
        #expect(try identity(of: "enum E { case a(flag: Bool = true) }") == "E.a")
        #expect(try identity(of: "enum E { case a(flag: Bool = true), b }") == "E.a,b")
    }

    @Test("A macro declaration contributes its name")
    func macroComponent() throws {
        let source = "macro m(flag: Bool = true) = #externalMacro(module: \"M\", type: \"T\")"
        #expect(try identity(of: source) == "m")
    }
}

@Suite("Static initializer wrapping eligibility")
struct StaticInitializerWrapperEligibilityTests {
    @Test("A value that needs try or await is never wrapped")
    func tryAndAwaitAreNotWrapped() {
        #expect(StaticInitializerCoverageWrapper.rewrite("struct S { static let a = try Foo() }") == nil)
        #expect(StaticInitializerCoverageWrapper.rewrite("struct S { static let a = await Foo() }") == nil)
    }

    @Test("A modifier other than static or class does not make a member type-level")
    func otherModifiersAreNotTypeLevel() {
        #expect(StaticInitializerCoverageWrapper.rewrite("struct S { public let instance = Foo() }") == nil)
        #expect(StaticInitializerCoverageWrapper.rewrite("struct S { private var instance = Foo() }") == nil)
        #expect(StaticInitializerCoverageWrapper.rewrite("struct S { public static let shared = Foo() }") != nil)
    }
}
