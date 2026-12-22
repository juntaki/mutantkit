import Foundation

/// The named parts a checkpoint's fingerprint was made from, stored beside the
/// checkpoint file. The fingerprint alone says only that something differs; a
/// later run that finds an earlier checkpoint it may not reuse compares these
/// parts to say what changed. The record is never consulted to decide whether
/// a checkpoint may be reused: that stays the file name's fingerprint.
struct CheckpointInputsRecord: Codable, Equatable {
    /// `RunContextProbe.checkpointComponents`: one `name=value` entry each.
    let components: [String]

    private static let worktreeKey = "worktreeContentState"
    private static let fileSeparator: Character = "\u{1F}"

    /// Where the record for `checkpointURL` lives.
    static func url(forCheckpoint checkpointURL: URL) -> URL {
        checkpointURL.deletingPathExtension().appendingPathExtension("inputs.json")
    }

    func write(forCheckpoint checkpointURL: URL) throws {
        let url = Self.url(forCheckpoint: checkpointURL)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }

    static func read(forCheckpoint checkpointURL: URL) -> CheckpointInputsRecord? {
        guard let data = try? Data(contentsOf: url(forCheckpoint: checkpointURL)) else { return nil }
        return try? JSONDecoder().decode(CheckpointInputsRecord.self, from: data)
    }

    /// What differs between this (earlier) record and `current`, as phrases
    /// for a sentence; empty when no named part differs.
    func changes(to current: CheckpointInputsRecord) -> [String] {
        let before = Self.parts(components), after = Self.parts(current.components)
        var phrases: [String] = []
        if let old = before[Self.worktreeKey], let new = after[Self.worktreeKey], old != new {
            phrases.append(Self.fileChanges(from: old, to: new))
        }
        var seen = Set<String>()
        for name in (Set(before.keys).union(after.keys)).sorted() where name != Self.worktreeKey && before[name] != after[name] {
            let phrase = Self.description(ofComponent: name)
            if seen.insert(phrase).inserted { phrases.append(phrase) }
        }
        return phrases
    }

    private static func parts(_ components: [String]) -> [String: String] {
        var result: [String: String] = [:]
        for component in components {
            guard let equals = component.firstIndex(of: "=") else { continue }
            result[String(component[..<equals])] = String(component[component.index(after: equals)...])
        }
        return result
    }

    private static func fileChanges(from old: String, to new: String) -> String {
        func identities(_ state: String) -> [String: String] {
            var result: [String: String] = [:]
            for entry in state.split(separator: fileSeparator) {
                guard let equals = entry.lastIndex(of: "=") else { continue }
                result[String(entry[..<equals])] = String(entry[entry.index(after: equals)...])
            }
            return result
        }
        let before = identities(old), after = identities(new)
        let changed = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }.sorted()
        guard !changed.isEmpty else { return "project files changed" }
        let shown = changed.prefix(3).joined(separator: ", ")
        let more = changed.count > 3 ? ", and \(changed.count - 3) more" : ""
        return "\(changed.count) project file\(changed.count == 1 ? "" : "s") changed, added or removed (\(shown)\(more))"
    }

    private static func description(ofComponent name: String) -> String {
        switch name {
        case "configurationHash": "the mutantkit configuration"
        case "swiftVersion", "swiftSyntaxVersion", "xcodeVersion", "buildSDKIdentity", "destinationRuntimeIdentity":
            "the toolchain (\(name))"
        case "toolVersion", "toolCommitSHA", "executionImplementationVersion": "the mutantkit build"
        case "sandboxInputDigest": "files the sandboxes copy from outside the git-listed project files (local packages or generated files)"
        default: "the run inputs (\(name))"
        }
    }
}

extension CheckpointInputsRecord {
    /// The notice for a run that found no checkpoint it may resume although an
    /// earlier one exists for the same plan: which one, and what changed.
    static func notResumingNotice(
        staleCheckpoint: URL, recorded: Int, savedAt: Date, changes: [String]
    ) -> String {
        let when = savedAt.formatted(date: .abbreviated, time: .shortened)
        let what = changes.isEmpty
            ? "the run inputs changed in a way this version did not record"
            : "since then: " + changes.joined(separator: "; ")
        return "Not resuming: a checkpoint for this plan from \(when) holds \(recorded) mutant\(recorded == 1 ? "" : "s"), "
            + "but its inputs no longer match (\(what)). Results are only reused for byte-identical inputs, so all mutants run again. "
            + (changes.contains { $0.contains("project file") }
                ? "Write run output (such as a redirected log) outside the project to keep a run resumable. " : "")
            + "The old checkpoint \(staleCheckpoint.lastPathComponent) is left in place and can be deleted."
    }
}
