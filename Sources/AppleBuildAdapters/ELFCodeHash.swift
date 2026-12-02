import Foundation
import MutationModel
import SwiftPMToolchain

/// Hashes the executable code and linkage semantics inside a linked ELF image: the Linux
/// counterpart of `MachOCodeHash`, answering the same question for the same reason (did this
/// mutant's build product change, apart from where it was built?).
///
/// Whole-file bytes would report every mutant as changed: the GNU build-id, `.swift_modhash`,
/// `.swift_ast` and every `.debug_*` section differ between two builds of identical source at
/// two paths. So this hashes an allow-list of sections only, and no identity or debug section.
///
/// Measured, not assumed (identical sources built at two equal-length paths, a SwiftPM test
/// `.so` on Linux x86_64, Swift 6.4): `.text`, `.data`, `.data.rel.ro`, `.rela.*`, `.dynsym`,
/// `.plt`, `.got*`, `.init_array`/`.fini_array` come out byte-identical; `.rodata` (string
/// literals, `#file`) and `.dynstr` (the link's `RUNPATH`) carry the build directory and are
/// hashed only after `WorkspacePathNormalizer` has rewritten that directory, and nothing else,
/// to same-length sentinel bytes. The same equal-length-path guarantee `WorkspaceManager`
/// gives is what makes this comparable.
///
/// Linkage is hashed because a mutant can change only which symbol a call is bound to while
/// the call instruction bytes stay put: `.dynsym` + `.dynstr` name the symbols, `.rela.plt` and
/// `.rela.dyn` say which slot binds which.
///
/// Anything it cannot account for is a thrown refusal, never a partial or whole-file hash: an
/// unreadable or malformed image, a missing `.text`, a duplicated or compressed allow-listed section.
enum ELFCodeHash {
    /// This hash's own format version, folded into every preimage so it can never compare equal
    /// to a Mach-O hash or to an ELF hash of a different recipe.
    private static let formatVersion = "elf-v1"

    /// Sections whose bytes carry the program's meaning. `required` ones must exist.
    private struct Entry {
        let name: String
        let required: Bool
        let normalizesWorkspaceRoot: Bool
    }

    private static let hashedSections: [Entry] = [
        Entry(name: ".text", required: true, normalizesWorkspaceRoot: false), // compiled instructions
        Entry(name: ".rodata", required: false, normalizesWorkspaceRoot: true), // constants, string literals
        Entry(name: ".data", required: false, normalizesWorkspaceRoot: false), // initial values of mutable globals
        Entry(name: ".data.rel.ro", required: false, normalizesWorkspaceRoot: false), // constants needing relocation
        Entry(name: ".init_array", required: false, normalizesWorkspaceRoot: false),
        Entry(name: ".fini_array", required: false, normalizesWorkspaceRoot: false),
        Entry(name: ".plt", required: false, normalizesWorkspaceRoot: false), // call stubs
        Entry(name: ".dynsym", required: false, normalizesWorkspaceRoot: false), // linkage: symbols ...
        Entry(name: ".dynstr", required: false, normalizesWorkspaceRoot: true), // ... their names (and RUNPATH) ...
        Entry(name: ".rela.dyn", required: false, normalizesWorkspaceRoot: false), // ... and what binds to them
        Entry(name: ".rela.plt", required: false, normalizesWorkspaceRoot: false)
    ]

    /// Throws the reason a product cannot be hashed: `ELFCodeHashRefusal` for an unusable
    /// workspace root, otherwise the `ELFInspectionError` the image or a section was refused with.
    static func codeHash(ofBinaryAt url: URL, workspaceRoot: URL) throws -> String {
        guard let normalizer = WorkspacePathNormalizer(workspaceRoot: workspaceRoot) else {
            throw ELFCodeHashRefusal.unusableWorkspaceRoot(workspaceRoot.path)
        }
        return try codeHash(of: ELFImage.read(at: url, expecting: .linkedImage), normalizer: normalizer)
    }

    static func codeHash(of image: ELFImage, normalizer: WorkspacePathNormalizer) throws -> String {
        let present = Set(image.sectionNames)
        var records: [String] = []
        for entry in hashedSections {
            guard present.contains(entry.name) else {
                if entry.required { throw ELFInspectionError.missingSection(entry.name) }
                // Recorded as absent rather than skipped: an image that lost a section must not
                // hash like one that never had it.
                records.append("\(entry.name)=absent")
                continue
            }
            let bytes = try image.sectionBytes(named: entry.name)
            records.append("\(entry.name)=\(ContentHash.of(entry.normalizesWorkspaceRoot ? normalizer.normalize(bytes) : bytes))")
        }
        return "\(formatVersion):\(ContentHash.of("\(image.machine)\n" + records.joined(separator: "\n")))"
    }
}

/// Why `ELFCodeHash` hashed nothing, when the image itself was not the problem.
enum ELFCodeHashRefusal: Error, CustomStringConvertible, Equatable {
    case unusableWorkspaceRoot(String)

    var description: String {
        switch self {
        case let .unusableWorkspaceRoot(path):
            "the workspace root \"\(path)\" is empty, / or relative, so there is nothing sound to normalize against"
        }
    }
}
