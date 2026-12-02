import Foundation
#if canImport(FoundationXML)
    import FoundationXML
#endif

extension XcodeTargetResolver {
    /// The `.xcodeproj` files a workspace references, in document order. A location is `group:`
    /// (relative to the enclosing `Group`'s own resolved location), `container:` (relative to the
    /// workspace's directory) or `absolute:`; a `Group` may itself use any of the three. `self:` and
    /// non-project files are skipped. A project or workspace named through any other form, or a nested
    /// `.xcworkspace`, throws `unsupportedWorkspaceLocation` instead of being dropped. Exposed for unit testing.
    static func parseWorkspaceMemberProjects(
        workspaceData: Data, workspaceContainer: URL, workspacePath: String
    ) throws -> [URL] {
        let collector = WorkspaceDataCollector(container: workspaceContainer)
        let parser = XMLParser(data: workspaceData)
        parser.delegate = collector
        let parsed = parser.parse()
        if let failure = collector.failure {
            throw ResolutionError.unsupportedWorkspaceLocation(path: workspacePath, detail: failure)
        }
        guard parsed else {
            throw ResolutionError.workspaceUnreadable(
                path: workspacePath, underlying: parser.parserError.map { "\($0)" } ?? "not valid XML"
            )
        }
        var seen: Set<String> = []
        return collector.projects.filter { seen.insert($0.path).inserted }
    }

    private final class WorkspaceDataCollector: NSObject, XMLParserDelegate {
        let container: URL
        var projects: [URL] = []
        var failure: String?
        /// Resolved directory of each enclosing `Group`; empty at the workspace's top level.
        private var groupStack: [URL] = []

        init(container: URL) { self.container = container }

        private var currentBase: URL { groupStack.last ?? container }

        private enum Resolved {
            case url(URL)
            case selfReference
            case unsupported
        }

        private func resolve(_ location: String) -> Resolved {
            guard let colon = location.firstIndex(of: ":") else { return .unsupported }
            let path = String(location[location.index(after: colon)...])
            switch location[..<colon] {
            case "group": return .url(currentBase.appendingPathComponent(path))
            case "container": return .url(container.appendingPathComponent(path))
            case "absolute": return .url(URL(fileURLWithPath: path))
            case "self": return .selfReference
            default: return .unsupported
            }
        }

        func parser(
            _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            switch elementName {
            case "Group": startGroup(attributeDict["location"], parser)
            case "FileRef": startFileRef(attributeDict["location"], parser)
            default: break
            }
        }

        private func startGroup(_ location: String?, _ parser: XMLParser) {
            // A group without a location of its own does not move its children.
            guard let location, !location.isEmpty else {
                groupStack.append(currentBase)
                return
            }
            switch resolve(location) {
            case let .url(url): groupStack.append(url)
            case .selfReference: groupStack.append(currentBase)
            case .unsupported:
                fail("Group location '\(location)'", parser)
                groupStack.append(currentBase)
            }
        }

        private func startFileRef(_ location: String?, _ parser: XMLParser) {
            guard let location else { return }
            let named = location.split(separator: ".").last.map(String.init) ?? ""
            switch resolve(location) {
            case let .url(url):
                if url.pathExtension == "xcodeproj" {
                    projects.append(url.standardizedFileURL)
                } else if url.pathExtension == "xcworkspace" {
                    fail("nested workspace reference '\(location)'", parser)
                }
            case .selfReference:
                break
            case .unsupported:
                if named == "xcodeproj" || named == "xcworkspace" { fail("project or workspace location '\(location)'", parser) }
            }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            if elementName == "Group" { _ = groupStack.popLast() }
        }

        private func fail(_ detail: String, _ parser: XMLParser) {
            if failure == nil { failure = detail }
            parser.abortParsing()
        }
    }
}
