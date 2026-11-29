@testable import AppleBuildAdapters
import Foundation
import Testing

/// The scheme graph honors what the scheme says it builds for testing (entry flags, testables,
/// implicit-dependency switch) and follows dependency edges across projects; anything it cannot
/// resolve is refused instead of being assumed in or out of scope.
@Suite("Xcode scheme graph")
struct XcodeSchemeGraphTests {
    private func tempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("graph-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    struct Spec {
        let name: String
        var deps: [String] = []
        var links: [String] = []
        init(_ name: String, deps: [String] = [], links: [String] = []) {
            self.name = name
            self.deps = deps
            self.links = links
        }
    }

    struct CrossProject {
        let app: URL
        let lib: URL?
    }

    static let own = "container:P.xcodeproj"

    private func yes(_ name: String, in container: String = Self.own) -> Entry {
        Entry(name: name, forTesting: "YES", container: container)
    }

    private func buildable(_ name: String) -> String {
        "<BuildableReference BlueprintName = \"\(name)\" ReferencedContainer = \"\(Self.own)\"></BuildableReference>"
    }

    struct Entry {
        let name: String
        let forTesting: String
        let container: String
    }

    /// A project with `targets` (declared dependency and linked-product target names), written under `dir`.
    private func project(
        _ dir: URL, _ name: String, extraObjects: String = "", mainChildren: String = "", targets: [Spec]
    ) throws -> URL {
        var objects = ""
        for (index, target) in targets.enumerated() {
            let deps = target.deps.map { "DEP_\(index)_\($0)" }
            let links = target.links.map { "LINK_\(index)_\($0)" }
            for dep in target.deps {
                let targetIndex = targets.firstIndex { $0.name == dep }!
                objects += "DEP_\(index)_\(dep) = { isa = PBXTargetDependency; target = T\(targetIndex); };\n"
            }
            for link in target.links {
                let targetIndex = targets.firstIndex { $0.name == link }!
                objects += "LINK_\(index)_\(link) = { isa = PBXBuildFile; fileRef = P\(targetIndex); };\n"
            }
            objects += "P\(index) = { isa = PBXFileReference; path = \(target.name).framework; sourceTree = BUILT_PRODUCTS_DIR; };\n"
            objects += "PHASE\(index) = { isa = PBXFrameworksBuildPhase; files = (\(links.joined(separator: ","))); };\n"
            objects += "T\(index) = { isa = PBXNativeTarget; name = \(target.name); buildPhases = (PHASE\(index)); "
                + "dependencies = (\(deps.joined(separator: ","))); productReference = P\(index); };\n"
        }
        let ids = targets.indices.map { "T\($0)" }.joined(separator: ",")
        let pbxproj = """
        // !$*UTF8*$!
        { archiveVersion = 1; classes = {}; objectVersion = 77; objects = {
        PROJ = { isa = PBXProject; mainGroup = MAIN; targets = (\(ids)); };
        MAIN = { isa = PBXGroup; children = (\(mainChildren)); sourceTree = "<group>"; };
        \(objects)\(extraObjects)
        }; rootObject = PROJ; }
        """
        let xcodeproj = dir.appendingPathComponent("\(name).xcodeproj")
        try FileManager.default.createDirectory(at: xcodeproj, withIntermediateDirectories: true)
        try Data(pbxproj.utf8).write(to: xcodeproj.appendingPathComponent("project.pbxproj"))
        return xcodeproj
    }

    private func writeScheme(
        in container: URL, _ name: String, entries: [Entry] = [], testables: String = "", implicit: String = "YES"
    ) throws {
        let dir = container.appendingPathComponent("xcshareddata/xcschemes")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let body = entries.map { entry in
            """
            <BuildActionEntry buildForTesting = "\(entry.forTesting)" buildForRunning = "YES">
            <BuildableReference BlueprintName = "\(entry.name)" ReferencedContainer = "\(entry.container)"></BuildableReference>
            </BuildActionEntry>
            """
        }.joined()
        let xml = """
        <Scheme><BuildAction buildImplicitDependencies = "\(implicit)"><BuildActionEntries>\(body)</BuildActionEntries></BuildAction>
        <TestAction><Testables>\(testables)</Testables></TestAction></Scheme>
        """
        try Data(xml.utf8).write(to: dir.appendingPathComponent("\(name).xcscheme"))
    }

    private func built(_ scheme: String, containers: [URL], projects: [URL]) throws -> [String: Set<String>] {
        var graph = XcodeTargetResolver.ProjectGraph(loader: XcodeTargetResolver.loadMemberships)
        for url in projects { try graph.add(url) }
        return try graph.builtTargets(scheme: scheme, schemeContainers: containers)
    }

    private func names(_ result: [String: Set<String>], _ project: URL) -> Set<String> {
        result[XcodeTargetResolver.ProjectGraph.identity(of: project)] ?? []
    }

    @Test("a run-only buildable (buildForTesting NO) is not claimed as built for testing; a testable is")
    func runOnlyEntryIsNotBuiltForTesting() throws {
        let dir = try tempDirectory()
        let proj = try project(dir, "P", targets: [Spec("App"), Spec("Tool"), Spec("AppTests")])
        try writeScheme(
            in: proj, "S", entries: [yes("App"), Entry(name: "Tool", forTesting: "NO", container: Self.own)],
            testables: """
            <TestableReference skipped = "NO">\(buildable("AppTests"))</TestableReference>
            """
        )
        #expect(names(try built("S", containers: [proj], projects: [proj]), proj) == ["App", "AppTests"])
    }

    @Test("a Swift package product dependency (build-tool plugin) is outside the graph, not an unresolved edge")
    func packageProductDependencyIsIgnored() throws {
        let dir = try tempDirectory()
        let extra = "PLUGDEP = { isa = PBXTargetDependency; productRef = PLUGREF; };\nPLUGREF = { isa = XCSwiftPackageProductDependency; };"
        let proj = try project(dir, "P", extraObjects: extra, targets: [Spec("App")])
        let pbx = proj.appendingPathComponent("project.pbxproj")
        let original = try String(contentsOf: pbx, encoding: .utf8)
        let text = original.replacingOccurrences(of: "dependencies = ();", with: "dependencies = (PLUGDEP);")
        try Data(text.utf8).write(to: pbx)
        try writeScheme(in: proj, "S", entries: [yes("App")])
        #expect(names(try built("S", containers: [proj], projects: [proj]), proj) == ["App"])
    }

    @Test("a skipped testable is not built")
    func skippedTestableIsNotBuilt() throws {
        let dir = try tempDirectory()
        let proj = try project(dir, "P", targets: [Spec("App"), Spec("AppTests")])
        try writeScheme(
            in: proj, "S", entries: [yes("App")],
            testables: """
            <TestableReference skipped = "YES">\(buildable("AppTests"))</TestableReference>
            """
        )
        #expect(names(try built("S", containers: [proj], projects: [proj]), proj) == ["App"])
    }

    @Test("buildImplicitDependencies NO drops linked-product edges but keeps declared dependencies")
    func implicitDependenciesSwitch() throws {
        let dir = try tempDirectory()
        let proj = try project(dir, "P", targets: [Spec("Tests", deps: ["Declared"], links: ["Linked"]), Spec("Declared"), Spec("Linked")])
        try writeScheme(in: proj, "Off", entries: [yes("Tests")], implicit: "NO")
        try writeScheme(in: proj, "On", entries: [yes("Tests")], implicit: "YES")
        #expect(names(try built("Off", containers: [proj], projects: [proj]), proj) == ["Tests", "Declared"])
        #expect(names(try built("On", containers: [proj], projects: [proj]), proj) == ["Tests", "Declared", "Linked"])
    }

    @Test("a build-action entry without an explicit buildForTesting flag is refused")
    func missingFlagIsRefused() throws {
        let dir = try tempDirectory()
        let proj = try project(dir, "P", targets: [Spec("App")])
        let schemes = proj.appendingPathComponent("xcshareddata/xcschemes")
        try FileManager.default.createDirectory(at: schemes, withIntermediateDirectories: true)
        let xml = """
        <Scheme><BuildAction><BuildActionEntries><BuildActionEntry>
        <BuildableReference BlueprintName = "App"></BuildableReference>
        </BuildActionEntry></BuildActionEntries></BuildAction></Scheme>
        """
        try Data(xml.utf8).write(to: schemes.appendingPathComponent("S.xcscheme"))
        #expect(throws: XcodeTargetResolver.ResolutionError.self) { _ = try built("S", containers: [proj], projects: [proj]) }
    }

    /// App (in `dir/App`) depends on `LibT` of `dir/Libs/Lib.xcodeproj` through a container item proxy.
    private func crossProjectFixture(libraryExists: Bool = true) throws -> CrossProject {
        let dir = try tempDirectory()
        let appDir = dir.appendingPathComponent("App")
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        var lib: URL?
        if libraryExists {
            let libDir = dir.appendingPathComponent("Libs")
            try FileManager.default.createDirectory(at: libDir, withIntermediateDirectories: true)
            lib = try project(libDir, "Lib", targets: [Spec("LibT"), Spec("LibUnused")])
        }
        let extra = """
        LIBREF = { isa = PBXFileReference; path = "../Libs/Lib.xcodeproj"; sourceTree = "<group>"; };
        PROXY = { isa = PBXContainerItemProxy; containerPortal = LIBREF; proxyType = 1; remoteInfo = LibT; };
        XDEP = { isa = PBXTargetDependency; targetProxy = PROXY; };
        """
        let app = try project(appDir, "App", extraObjects: extra, mainChildren: "LIBREF", targets: [Spec("App")])
        // Splice the proxy dependency into App.
        let pbx = app.appendingPathComponent("project.pbxproj")
        let original = try String(contentsOf: pbx, encoding: .utf8)
        let text = original.replacingOccurrences(of: "dependencies = ();", with: "dependencies = (XDEP);")
        try Data(text.utf8).write(to: pbx)
        try writeScheme(in: app, "S", entries: [yes("App", in: "container:App.xcodeproj")])
        return CrossProject(app: app, lib: lib)
    }

    @Test("a declared dependency on a target of another project is followed into that project")
    func crossProjectDependencyIsFollowed() throws {
        let fixture = try crossProjectFixture()
        let lib = try #require(fixture.lib)
        let result = try built("S", containers: [fixture.app], projects: [fixture.app])
        #expect(names(result, fixture.app) == ["App"])
        #expect(names(result, lib) == ["LibT"], "\(result)")
    }

    @Test("a proxy to a project that is not on disk makes the scheme unprovable")
    func missingProjectIsRefused() throws {
        let fixture = try crossProjectFixture(libraryExists: false)
        #expect(throws: XcodeTargetResolver.ResolutionError.self) {
            _ = try built("S", containers: [fixture.app], projects: [fixture.app])
        }
    }

    @Test("same-named targets of different projects stay apart: the container picks the project")
    func sameNameProjects() throws {
        let dir = try tempDirectory()
        let one = try project(dir.appendingPathComponent("A", isDirectory: true).createdDirectory(), "App", targets: [Spec("App")])
        let two = try project(dir.appendingPathComponent("B", isDirectory: true).createdDirectory(), "App", targets: [Spec("App")])
        let workspace = dir.appendingPathComponent("W.xcworkspace")
        try writeScheme(in: workspace, "S", entries: [yes("App", in: "container:B/App.xcodeproj")])
        let result = try built("S", containers: [workspace], projects: [one, two])
        #expect(names(result, one).isEmpty)
        #expect(names(result, two) == ["App"])
    }

    @Test("a workspace scheme whose buildable names no container cannot be attributed")
    func workspaceSchemeWithoutContainerIsRefused() throws {
        let dir = try tempDirectory()
        let proj = try project(dir, "P", targets: [Spec("App")])
        let workspace = dir.appendingPathComponent("W.xcworkspace")
        let xml = """
        <Scheme><BuildAction><BuildActionEntries><BuildActionEntry buildForTesting = "YES">
        <BuildableReference BlueprintName = "App"></BuildableReference>
        </BuildActionEntry></BuildActionEntries></BuildAction></Scheme>
        """
        let schemes = workspace.appendingPathComponent("xcshareddata/xcschemes")
        try FileManager.default.createDirectory(at: schemes, withIntermediateDirectories: true)
        try Data(xml.utf8).write(to: schemes.appendingPathComponent("S.xcscheme"))
        #expect(throws: XcodeTargetResolver.ResolutionError.self) { _ = try built("S", containers: [workspace], projects: [proj]) }
    }

    @Test("the real SchemeScope fixture's scheme builds App, Core and AppTests, not Experimental")
    func realFixtureScheme() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let proj = root.appendingPathComponent("Fixtures/XcodeSchemeScope/SchemeScope.xcodeproj")
        let result = try built("App", containers: [proj], projects: [proj])
        #expect(names(result, proj) == ["App", "AppTests", "Core"], "\(result)")
    }

    // MARK: - workspace locations

    private func members(_ xml: String) throws -> [String] {
        try XcodeTargetResolver.parseWorkspaceMemberProjects(
            workspaceData: Data(xml.utf8), workspaceContainer: URL(fileURLWithPath: "/work/W"), workspacePath: "contents.xcworkspacedata"
        ).map(\.path)
    }

    @Test("a Group with a container: or absolute: location resolves its children, not to nothing")
    func nonGroupRelativeGroupLocations() throws {
        let xml = """
        <Workspace version = "1.0">
           <Group location = "container:Apps">
              <FileRef location = "group:One/One.xcodeproj"></FileRef>
           </Group>
           <Group location = "absolute:/elsewhere">
              <FileRef location = "group:Two.xcodeproj"></FileRef>
           </Group>
        </Workspace>
        """
        #expect(try members(xml) == ["/work/W/Apps/One/One.xcodeproj", "/elsewhere/Two.xcodeproj"])
    }

    @Test("an unsupported group form or a nested workspace is refused, not skipped")
    func unsupportedLocationsAreRefused() {
        let forms = [
            "<Workspace><Group location = \"developer:Apps\"><FileRef location = \"group:A.xcodeproj\"></FileRef></Group></Workspace>",
            "<Workspace><FileRef location = \"group:Nested/Other.xcworkspace\"></FileRef></Workspace>",
            "<Workspace><FileRef location = \"developer:A.xcodeproj\"></FileRef></Workspace>"
        ]
        for xml in forms {
            #expect(throws: XcodeTargetResolver.ResolutionError.self) { _ = try members(xml) }
        }
    }
}

private extension URL {
    func createdDirectory() throws -> URL {
        try FileManager.default.createDirectory(at: self, withIntermediateDirectories: true)
        return self
    }
}
