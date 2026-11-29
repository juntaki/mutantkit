@testable import AppleBuildAdapters
import Foundation
import Testing

/// Single-project seam (`schemeBuiltTargets`): the scheme's own action flags decide what a test run builds.
@Suite("Xcode scheme action flags")
struct XcodeSchemeSeamTests {
    private func scheme(entries: String, implicit: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("seam-\(UUID().uuidString).xcodeproj")
        let dir = root.appendingPathComponent("xcshareddata/xcschemes")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let xml = "<Scheme><BuildAction buildImplicitDependencies = \"\(implicit)\"><BuildActionEntries>\(entries)</BuildActionEntries></BuildAction></Scheme>"
        try Data(xml.utf8).write(to: dir.appendingPathComponent("S.xcscheme"))
        return root
    }

    private func entry(_ name: String, forTesting: String) -> String {
        "<BuildActionEntry buildForTesting = \"\(forTesting)\" buildForRunning = \"YES\"><BuildableReference BlueprintName = \"\(name)\"></BuildableReference></BuildActionEntry>"
    }

    private let pbxproj = """
    // !$*UTF8*$!
    { archiveVersion = 1; classes = {}; objectVersion = 77; objects = {
    PROJ = { isa = PBXProject; mainGroup = MAIN; targets = (APP, FW, TOOL); };
    MAIN = { isa = PBXGroup; children = (); sourceTree = "<group>"; };
    FWPRODUCT = { isa = PBXFileReference; path = Lib.framework; sourceTree = BUILT_PRODUCTS_DIR; };
    LINK = { isa = PBXBuildFile; fileRef = FWPRODUCT; };
    LINKPHASE = { isa = PBXFrameworksBuildPhase; files = (LINK); };
    APP = { isa = PBXNativeTarget; name = App; buildPhases = (LINKPHASE); dependencies = (); };
    FW = { isa = PBXNativeTarget; name = Lib; buildPhases = (); dependencies = (); productReference = FWPRODUCT; };
    TOOL = { isa = PBXNativeTarget; name = Tool; buildPhases = (); dependencies = (); };
    }; rootObject = PROJ; }
    """

    private func built(_ url: URL) throws -> Set<String> {
        let memberships = try XcodeTargetResolver.parseTargetMemberships(
            pbxprojData: Data(pbxproj.utf8), pbxprojPath: "P.xcodeproj/project.pbxproj"
        )
        return try XcodeTargetResolver.schemeBuiltTargets(scheme: "S", schemeContainers: [url], memberships: memberships)
    }

    @Test("a run-only entry (buildForTesting NO) is not built for testing")
    func runOnlyEntry() throws {
        let url = try scheme(entries: entry("App", forTesting: "YES") + entry("Tool", forTesting: "NO"), implicit: "YES")
        #expect(try built(url) == ["App", "Lib"])
    }

    @Test("buildImplicitDependencies NO does not follow a linked product")
    func implicitOff() throws {
        let url = try scheme(entries: entry("App", forTesting: "YES"), implicit: "NO")
        #expect(try built(url) == ["App"])
    }
}
