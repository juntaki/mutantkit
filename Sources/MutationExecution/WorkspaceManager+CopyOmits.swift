public extension WorkspaceManager {
    /// True when a sandbox copy of a project root built with `excludes` omits `relativePath` (project-root
    /// relative, `/`-separated): the path itself or any directory above it matches an exclude, by the same
    /// rule `populate` applies while walking. Lets a digest of the source tree subtract exactly what the
    /// copy never carries.
    static func copyOmits(
        relativePath: String, excludes: [String] = WorkspaceManager.defaultExcludes
    ) -> Bool {
        var prefix = ""
        for component in relativePath.split(separator: "/", omittingEmptySubsequences: true) {
            prefix += (prefix.isEmpty ? "" : "/") + component
            if isExcluded(name: String(component), relativePath: prefix, excludes: excludes) { return true }
        }
        return false
    }
}
