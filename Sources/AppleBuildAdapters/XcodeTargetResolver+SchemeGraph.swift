import Foundation
#if canImport(FoundationXML)
    import FoundationXML
#endif

extension XcodeTargetResolver {
    /// A buildable a scheme names, with the container it was written against (`container:Foo.xcodeproj`
    /// relative to the directory holding the scheme's own bundle, or `absolute:`).
    struct SchemeBuildable: Equatable {
        let name: String
        let container: String?
    }

    /// What `xcodebuild build-for-testing -scheme` builds directly, as the scheme's XML states it.
    struct SchemeDefinition: Equatable {
        /// `BuildAction@buildImplicitDependencies` (Xcode's default when the attribute is absent is YES).
        var buildsImplicitDependencies = true
        /// Build-action entries flagged `buildForTesting="YES"`, plus every non-skipped testable: the
        /// roots of the build-for-testing closure. Run-, profile-, archive- and analyze-only entries and
        /// macro-expansion references are not roots.
        var testBuildRoots: [SchemeBuildable] = []
    }

    /// Parses one `.xcscheme`. A build-action entry without an explicit `buildForTesting` flag, or a
    /// non-YES/NO flag, is refused (`schemeNotProvable`) rather than guessed.
    static func parseSchemeDefinition(_ data: Data, scheme: String) throws -> SchemeDefinition {
        let collector = SchemeDefinitionCollector()
        let parser = XMLParser(data: data)
        parser.delegate = collector
        guard parser.parse() else {
            throw ResolutionError.schemeNotProvable(scheme: scheme, detail: "\(scheme).xcscheme is not valid XML")
        }
        if let problem = collector.problem {
            throw ResolutionError.schemeNotProvable(scheme: scheme, detail: problem)
        }
        return collector.definition
    }

    private final class SchemeDefinitionCollector: NSObject, XMLParserDelegate {
        var definition = SchemeDefinition()
        var problem: String?
        private var stack: [String] = []
        private var entryBuildsForTesting = false
        private var testableIsSkipped = false

        func parser(
            _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
            qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]
        ) {
            switch elementName {
            case "BuildAction": startBuildAction(attributeDict["buildImplicitDependencies"], parser)
            case "BuildActionEntry": startEntry(attributeDict["buildForTesting"], parser)
            case "TestableReference": startTestable(attributeDict["skipped"], parser)
            case "BuildableReference": startBuildable(attributeDict, parser)
            default: break
            }
            stack.append(elementName)
        }

        private func startBuildAction(_ flag: String?, _ parser: XMLParser) {
            switch flag {
            case nil, "YES": definition.buildsImplicitDependencies = true
            case "NO": definition.buildsImplicitDependencies = false
            case let other?: fail("BuildAction buildImplicitDependencies=\"\(other)\" is neither YES nor NO", parser)
            }
        }

        private func startTestable(_ flag: String?, _ parser: XMLParser) {
            switch flag {
            case nil, "NO": testableIsSkipped = false
            case "YES": testableIsSkipped = true
            default: fail("TestableReference skipped=\(flag ?? "") is neither YES nor NO", parser)
            }
        }

        private func startEntry(_ flag: String?, _ parser: XMLParser) {
            switch flag {
            case "YES": entryBuildsForTesting = true
            case "NO": entryBuildsForTesting = false
            default: fail("BuildActionEntry buildForTesting=\(flag ?? "(absent)") is neither YES nor NO", parser)
            }
        }

        private func startBuildable(_ attributes: [String: String], _ parser: XMLParser) {
            guard let name = attributes["BlueprintName"] else {
                fail("a BuildableReference has no BlueprintName", parser)
                return
            }
            let reference = SchemeBuildable(name: name, container: attributes["ReferencedContainer"])
            if stack.last == "BuildActionEntry", entryBuildsForTesting {
                definition.testBuildRoots.append(reference)
            } else if stack.last == "TestableReference", !testableIsSkipped {
                definition.testBuildRoots.append(reference)
            }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            _ = stack.popLast()
        }

        private func fail(_ detail: String, _ parser: XMLParser) {
            if problem == nil { problem = detail }
        }
    }

    /// Every project the closure has touched, keyed by its resolved identity. A dependency edge may
    /// leave the project it was written in (`PBXContainerItemProxy`), so the closure is computed over
    /// all of them at once and loads a further project on demand.
    struct ProjectGraph {
        struct Project {
            let url: URL
            let memberships: [TargetMembership]
        }

        private(set) var order: [String] = []
        private(set) var projects: [String: Project] = [:]
        private let loader: (URL) throws -> [TargetMembership]

        init(loader: @escaping (URL) throws -> [TargetMembership]) { self.loader = loader }

        static func identity(of url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }

        @discardableResult
        mutating func add(_ url: URL, memberships: [TargetMembership]? = nil) throws -> String {
            let identity = Self.identity(of: url)
            if projects[identity] == nil {
                projects[identity] = Project(url: url, memberships: try memberships ?? loader(url))
                order.append(identity)
            }
            return identity
        }

        /// The targets (by project identity) that building `scheme` for testing builds: the roots named by
        /// its build-for-testing entries and testables, plus their dependency closure -- the declared
        /// (explicit) edges always, the linked-product (implicit) edges only when the scheme builds
        /// implicit dependencies. A scheme that is unnamed, not found, or whose references or edges cannot
        /// be resolved throws `schemeNotProvable`; nothing is assumed built.
        mutating func builtTargets(scheme: String?, schemeContainers: [URL]) throws -> [String: Set<String>] {
            guard let scheme, !scheme.isEmpty else {
                throw ResolutionError.schemeNotProvable(scheme: scheme, detail: "project.scheme is not set")
            }
            let (data, container) = try Self.locateScheme(scheme, in: schemeContainers)
            let definition = try XcodeTargetResolver.parseSchemeDefinition(data, scheme: scheme)
            let base = container.deletingLastPathComponent()
            var built: [String: Set<String>] = [:]
            var pending: [(project: String, name: String)] = []
            for root in definition.testBuildRoots {
                pending.append((try Self.rootProject(of: root, scheme: scheme, container: container, base: base), root.name))
            }
            while let (identity, name) = pending.popLast() {
                guard built[identity, default: []].insert(name).inserted else { continue }
                let project = try ensure(identity: identity, scheme: scheme)
                guard let membership = project.memberships.first(where: { $0.name == name }) else {
                    throw ResolutionError.schemeNotProvable(
                        scheme: scheme, detail: "target '\(name)' is not declared by \(project.url.lastPathComponent)"
                    )
                }
                var unresolved = membership.unresolvedDependencies
                var edges = membership.dependencies
                if definition.buildsImplicitDependencies {
                    edges += membership.linkedDependencies
                    unresolved += membership.unresolvedLinkedDependencies
                }
                if let first = unresolved.first {
                    throw ResolutionError.schemeNotProvable(
                        scheme: scheme, detail: "a dependency of '\(name)' cannot be resolved: \(first)"
                    )
                }
                for edge in edges { pending.append((edge.projectIdentity ?? identity, edge.name)) }
            }
            return built
        }

        private mutating func ensure(identity: String, scheme: String) throws -> Project {
            if let project = projects[identity] { return project }
            do {
                try add(URL(fileURLWithPath: identity, isDirectory: true))
            } catch let error as ResolutionError {
                throw ResolutionError.schemeNotProvable(
                    scheme: scheme, detail: "a referenced project cannot be loaded: \(error)"
                )
            }
            return projects[identity]!
        }

        private static func rootProject(of root: SchemeBuildable, scheme: String, container: URL, base: URL) throws -> String {
            guard let reference = root.container else {
                // A project's own scheme may omit the container; a workspace scheme cannot be attributed.
                guard container.pathExtension == "xcodeproj" else {
                    throw ResolutionError.schemeNotProvable(
                        scheme: scheme, detail: "buildable '\(root.name)' names no container and the scheme is not a project's own"
                    )
                }
                return identity(of: container)
            }
            if reference.hasPrefix("container:") {
                return identity(of: base.appendingPathComponent(String(reference.dropFirst("container:".count))))
            }
            if reference.hasPrefix("absolute:") {
                return identity(of: URL(fileURLWithPath: String(reference.dropFirst("absolute:".count))))
            }
            throw ResolutionError.schemeNotProvable(
                scheme: scheme, detail: "buildable '\(root.name)' has an unsupported container '\(reference)'"
            )
        }

        private static func locateScheme(_ scheme: String, in containers: [URL]) throws -> (Data, URL) {
            let fileName = "\(scheme).xcscheme"
            for container in containers {
                var candidates = [container.appendingPathComponent("xcshareddata/xcschemes/\(fileName)")]
                let users = (try? FileManager.default.contentsOfDirectory(
                    at: container.appendingPathComponent("xcuserdata"), includingPropertiesForKeys: nil
                )) ?? []
                candidates.append(contentsOf: users.map { $0.appendingPathComponent("xcschemes/\(fileName)") })
                if let data = candidates.lazy.compactMap({ try? Data(contentsOf: $0) }).first { return (data, container) }
            }
            throw ResolutionError.schemeNotProvable(scheme: scheme, detail: "no \(fileName) in a shared or user scheme directory")
        }
    }
}
