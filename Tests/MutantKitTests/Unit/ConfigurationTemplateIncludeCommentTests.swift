@testable import CLI
import MutationModel
import Testing

/// The generated `mutantkit.yml` explains the "**" include only when "**" is
/// what it wrote; a named source directory gets no such explanation.
@Suite("ConfigurationLoader.template include comment")
struct ConfigurationTemplateIncludeCommentTests {
    private static let marker = "SwiftPM's own build graph"

    @Test("The explanatory comment appears for the \"**\" include and for nothing else")
    func commentIsTiedToTheDoubleStarInclude() {
        let wildcard = ConfigurationLoader.template(
            for: .swiftPackageMacOS, scheme: nil, destination: nil, testTargets: [], sourcesInclude: ["**"]
        )
        let named = ConfigurationLoader.template(
            for: .swiftPackageMacOS, scheme: nil, destination: nil, testTargets: [], sourcesInclude: ["Sources"]
        )
        let several = ConfigurationLoader.template(
            for: .swiftPackageMacOS, scheme: nil, destination: nil, testTargets: [], sourcesInclude: ["**", "Extra"]
        )

        #expect(wildcard.contains(Self.marker))
        #expect(!named.contains(Self.marker))
        #expect(!several.contains(Self.marker))
    }
}
