import Foundation

/// What went wrong reading an ELF file for its build-product identity.
///
/// Every case is a refusal, never a guess: the build-product proof compares a
/// mutant's compiled image with its baseline's, and a reader that accepted a
/// truncated file, took one of two conflicting build-ids, or used "whatever was
/// readable" would hand the verifier a value that looks trustworthy but is not.
public enum ELFInspectionError: Error, CustomStringConvertible, Equatable, Sendable {
    case unreadableFile(String)
    case notELF
    case unsupportedClass(UInt8)
    case unsupportedByteOrder(UInt8)
    case unsupportedVersion(UInt8)
    case truncated(String)
    case malformedSectionTable(String)
    case malformedNote(String)
    case unexpectedFileType(found: ELFFileType, expected: ELFImageKind)
    case missingBuildID
    case duplicateBuildID
    case conflictingBuildID(programHeaders: String, sectionHeaders: String)
    case malformedProgramTable(String)
    case invalidBuildID(byteCount: Int)
    case duplicateSection(String)
    case missingSection(String)
    case compressedSection(String)

    public var description: String {
        switch self {
        case let .unreadableFile(reason):
            "could not read the file: \(reason)"
        case .notELF:
            "not an ELF file"
        case let .unsupportedClass(value):
            "ELF class \(value) is not supported (only 64-bit ELF is read)"
        case let .unsupportedByteOrder(value):
            "ELF data encoding \(value) is not supported (only little-endian ELF is read)"
        case let .unsupportedVersion(value):
            "ELF identification version \(value) is not supported"
        case let .truncated(what):
            "\(what) extends past the end of the file"
        case let .malformedSectionTable(reason):
            "the section header table is malformed: \(reason)"
        case let .malformedNote(reason):
            "an ELF note is malformed: \(reason)"
        case let .unexpectedFileType(found, expected):
            "the file is an ELF \(found), expected a \(expected)"
        case .missingBuildID:
            "no GNU build-id note was found in the image"
        case .duplicateBuildID:
            "more than one GNU build-id note was found in the image"
        case let .conflictingBuildID(programHeaders, sectionHeaders):
            "the program headers say build-id \(programHeaders) but the section headers say \(sectionHeaders)"
        case let .malformedProgramTable(reason):
            "the program header table is malformed: \(reason)"
        case let .invalidBuildID(byteCount):
            "the GNU build-id is \(byteCount) bytes; a build-id must be \(ELFBuildID.byteCountRange) bytes"
        case let .duplicateSection(name):
            "more than one section is named \(name)"
        case let .missingSection(name):
            "no section is named \(name)"
        case let .compressedSection(name):
            "section \(name) is compressed, so its bytes are not the program's own"
        }
    }
}

/// What a caller expects the file to be. A linked image (executable or shared
/// object, the test binary) must carry a build-id; a relocatable object (one
/// compiled module) never does, and is identified by its section digests alone.
public enum ELFImageKind: String, Sendable, Equatable, CustomStringConvertible {
    case linkedImage = "linked image"
    case relocatableObject = "relocatable object"

    public var description: String { rawValue }
}

public enum ELFFileType: Sendable, Equatable, CustomStringConvertible {
    case relocatable
    case executable
    case sharedObject
    case core
    case other(UInt16)

    init(rawValue: UInt16) {
        switch rawValue {
        case 1: self = .relocatable
        case 2: self = .executable
        case 3: self = .sharedObject
        case 4: self = .core
        default: self = .other(rawValue)
        }
    }

    public var description: String {
        switch self {
        case .relocatable: "relocatable object"
        case .executable: "executable"
        case .sharedObject: "shared object"
        case .core: "core file"
        case let .other(value): "file of type 0x\(String(value, radix: 16))"
        }
    }
}

/// The ELF `e_machine`, rendered as the conventional architecture name when recognized.
public struct ELFMachine: Sendable, Equatable, Hashable, CustomStringConvertible {
    public let rawValue: UInt16

    public init(rawValue: UInt16) { self.rawValue = rawValue }

    public var description: String {
        switch rawValue {
        case 62: "x86_64"
        case 183: "aarch64"
        default: "machine_0x\(String(rawValue, radix: 16))"
        }
    }
}

/// A GNU build-id: the linker's identity for one linked image. 8 to 64 bytes,
/// lowercase hex, kept in the shape the linker wrote (never truncated to fit a
/// narrower identity type).
public struct ELFBuildID: Sendable, Equatable, Hashable, CustomStringConvertible {
    public static let byteCountRange: ClosedRange<Int> = 8 ... 64

    public let rawValue: String

    public init?(bytes: [UInt8]) {
        guard Self.byteCountRange.contains(bytes.count) else { return nil }
        rawValue = bytes.map { String(format: "%02x", $0) }.joined()
    }

    public var description: String { rawValue }
}

/// A checked reading of one 64-bit little-endian ELF file, exposing only what the
/// build-product proof needs: the GNU build-id and the raw bytes of a named section.
///
/// Reading happens in `read(at:expecting:)` / `read(data:expecting:)`: the ELF header,
/// the program header table (`PT_NOTE`) and the section header table (`SHT_NOTE`, names,
/// ranges) are validated there, every offset and size against the file's length, and a
/// file that fails any check yields a typed `ELFInspectionError` and no value. Nothing
/// else (symbols, relocations, dynamic tables) is read. The reader assumes a 64-bit host
/// (`Int` is 64 bits wide) and 4-byte note padding, which is what GNU ld and lld write for
/// build-id notes. A build-id found by only one of the two tables is accepted (a stripped
/// image has no section table); two different ones are `conflictingBuildID`.
/// 32-bit and big-endian ELF are
/// refused: no toolchain this tool builds with produces either, and accepting them
/// without a way to test them would be a guess.
public struct ELFImage: Sendable {
    public let machine: ELFMachine
    public let fileType: ELFFileType
    /// Required (never nil) for a linked image; a relocatable object has none.
    public let buildID: ELFBuildID?

    private let data: Data
    private let sections: [SectionRange]

    /// The sections that have bytes in the file, in table order. Empty when the image has no
    /// section header table (a stripped image keeps its build-id in the program headers).
    public var sectionNames: [String] { sections.map(\.name) }

    /// The file's own bytes of the one section called `name`. A missing, duplicated or
    /// compressed section is an error, never a pick or a decompressed stand-in.
    public func sectionBytes(named name: String) throws -> Data {
        let matches = sections.filter { $0.name == name }
        guard let section = matches.first else { throw ELFInspectionError.missingSection(name) }
        guard matches.count == 1 else { throw ELFInspectionError.duplicateSection(name) }
        guard !section.isCompressed else { throw ELFInspectionError.compressedSection(name) }
        // Range was checked against the file length when the image was read.
        let start = data.startIndex + Int(section.offset)
        return Data(data[start ..< start + Int(section.size)])
    }

    public static func read(at url: URL, expecting kind: ELFImageKind) throws -> ELFImage {
        let data: Data
        do {
            // Not mapped: a file truncated by a concurrent relink must not become a SIGBUS later.
            data = try Data(contentsOf: url)
        } catch {
            // `localizedDescription`, not `"\(error)"`: the latter carries the absolute path, and a reason
            // must read the same for the same product in every sandbox.
            throw ELFInspectionError.unreadableFile(error.localizedDescription)
        }
        return try read(data: data, expecting: kind)
    }

    public static func read(data: Data, expecting kind: ELFImageKind) throws -> ELFImage {
        let bytes = Bytes(data: data)
        guard data.count >= 4, try bytes.u8(0, "ELF identification") == 0x7F,
              try bytes.u8(1, "ELF identification") == 0x45, // E
              try bytes.u8(2, "ELF identification") == 0x4C, // L
              try bytes.u8(3, "ELF identification") == 0x46 // F
        else { throw ELFInspectionError.notELF }

        guard data.count >= headerSize else { throw ELFInspectionError.truncated("the ELF header") }
        let elfClass = try bytes.u8(4, "the ELF header")
        guard elfClass == 2 else { throw ELFInspectionError.unsupportedClass(elfClass) }
        let encoding = try bytes.u8(5, "the ELF header")
        guard encoding == 1 else { throw ELFInspectionError.unsupportedByteOrder(encoding) }
        let identVersion = try bytes.u8(6, "the ELF header")
        guard identVersion == 1 else { throw ELFInspectionError.unsupportedVersion(identVersion) }

        let fileType = ELFFileType(rawValue: try bytes.u16(16, "the ELF header"))
        let machine = ELFMachine(rawValue: try bytes.u16(18, "the ELF header"))
        switch (kind, fileType) {
        case (.linkedImage, .executable), (.linkedImage, .sharedObject), (.relocatableObject, .relocatable):
            break
        default:
            throw ELFInspectionError.unexpectedFileType(found: fileType, expected: kind)
        }

        let sections = try readSections(bytes)
        let noteSections = sections.filter { $0.type == shtNote && $0.hasFileBytes }.map { ($0.offset, $0.size) }
        let fromSections = try buildID(inNotes: noteSections, bytes)
        let fromSegments = try buildID(inNotes: try noteSegments(bytes), bytes)
        if let fromSections, let fromSegments, fromSections != fromSegments {
            throw ELFInspectionError.conflictingBuildID(
                programHeaders: fromSegments.description, sectionHeaders: fromSections.description
            )
        }
        let buildID = fromSegments ?? fromSections
        if kind == .linkedImage, buildID == nil { throw ELFInspectionError.missingBuildID }

        return ELFImage(
            machine: machine, fileType: fileType, buildID: buildID, data: data,
            sections: sections.filter(\.hasFileBytes).map {
                SectionRange(name: $0.name, flags: $0.flags, offset: $0.offset, size: $0.size)
            }
        )
    }

    // MARK: - Layout

    private struct SectionRange: Sendable {
        let name: String
        let flags: UInt64
        let offset: UInt64
        let size: UInt64

        /// `SHF_COMPRESSED`: the stored bytes are a compressed form, not the section's own content.
        var isCompressed: Bool { flags & 0x800 != 0 }
    }

    private static let headerSize = 64
    private static let sectionHeaderSize = 64
    private static let programHeaderSize = 56
    /// A table length no real image comes near; bounds the walk of a corrupt header.
    private static let maxEntries = 1 << 20
    private static let shtNull: UInt32 = 0
    private static let shtNote: UInt32 = 7
    private static let shtNoBits: UInt32 = 8
    private static let shnUndef: UInt16 = 0
    private static let shnXIndex: UInt16 = 0xFFFF
    private static let ptNote: UInt32 = 4
    private static let phnXNum: UInt16 = 0xFFFF
    private static let ntGnuBuildID: UInt32 = 3

    private struct RawSection {
        var nameOffset: UInt32
        var name = ""
        var type: UInt32
        var flags: UInt64
        var offset: UInt64
        var size: UInt64
        var link: UInt32

        var hasFileBytes: Bool { type != shtNull && type != shtNoBits }
    }

    /// Empty when the image has no section header table at all; a table that is present must be sound.
    private static func readSections(_ bytes: Bytes) throws -> [RawSection] {
        let tableOffset = try bytes.u64(0x28, "the ELF header")
        let entrySize = try bytes.u16(0x3A, "the ELF header")
        var count = Int(try bytes.u16(0x3C, "the ELF header"))
        var nameTableIndex = Int(try bytes.u16(0x3E, "the ELF header"))

        guard tableOffset != 0 else { return [] }
        guard entrySize == sectionHeaderSize else {
            throw ELFInspectionError.malformedSectionTable("entry size is \(entrySize), expected \(sectionHeaderSize)")
        }

        // Section 0 carries the real count / name-table index when they do not fit the header.
        let first = try rawSection(bytes, tableOffset: tableOffset, index: 0)
        if count == 0 {
            guard first.size >= 1, first.size <= UInt64(maxEntries) else {
                throw ELFInspectionError.malformedSectionTable("the section table is empty")
            }
            count = Int(first.size)
        }
        if nameTableIndex == Int(shnXIndex) { nameTableIndex = Int(first.link) }
        guard count <= maxEntries else {
            throw ELFInspectionError.malformedSectionTable("\(count) sections is more than this reader will walk")
        }
        guard nameTableIndex != Int(shnUndef), nameTableIndex < count else {
            throw ELFInspectionError.malformedSectionTable("the section name table index \(nameTableIndex) is out of range")
        }

        // The whole table must fit in the file before anything is sized from its (untrusted) count.
        try bytes.requireRange(tableOffset, UInt64(count) * UInt64(sectionHeaderSize), "the section header table")
        var sections = [RawSection]()
        sections.reserveCapacity(count)
        for index in 0 ..< count {
            sections.append(try rawSection(bytes, tableOffset: tableOffset, index: index))
        }

        let names = sections[nameTableIndex]
        guard names.hasFileBytes else {
            throw ELFInspectionError.malformedSectionTable("the section name table has no bytes")
        }
        for index in sections.indices {
            sections[index].name = try sectionName(bytes, names: names, offset: sections[index].nameOffset)
        }
        return sections
    }

    private static func rawSection(_ bytes: Bytes, tableOffset: UInt64, index: Int) throws -> RawSection {
        let base = try bytes.offset(tableOffset, plus: UInt64(index) * UInt64(sectionHeaderSize), "section header \(index)")
        guard bytes.has(base, count: sectionHeaderSize) else {
            throw ELFInspectionError.truncated("section header \(index)")
        }
        let section = RawSection(
            nameOffset: try bytes.u32(base, "section header \(index)"),
            type: try bytes.u32(base + 4, "section header \(index)"),
            flags: try bytes.u64(base + 8, "section header \(index)"),
            offset: try bytes.u64(base + 24, "section header \(index)"),
            size: try bytes.u64(base + 32, "section header \(index)"),
            link: try bytes.u32(base + 40, "section header \(index)")
        )
        if section.hasFileBytes {
            try bytes.requireRange(section.offset, section.size, "section \(index)'s bytes")
        }
        return section
    }

    private static func sectionName(_ bytes: Bytes, names: RawSection, offset: UInt32) throws -> String {
        guard UInt64(offset) < names.size else {
            throw ELFInspectionError.malformedSectionTable("a section name offset lies outside the name table")
        }
        let start = Int(names.offset) + Int(offset)
        let end = Int(names.offset) + Int(names.size)
        guard let terminator = bytes.firstZero(from: start, before: end) else {
            throw ELFInspectionError.malformedSectionTable("a section name is not terminated inside the name table")
        }
        return String(decoding: bytes.slice(start ..< terminator), as: UTF8.self)
    }

    /// File ranges of every `PT_NOTE` segment. Empty when the image has no program header table.
    private static func noteSegments(_ bytes: Bytes) throws -> [(UInt64, UInt64)] {
        let tableOffset = try bytes.u64(0x20, "the ELF header")
        let entrySize = try bytes.u16(0x36, "the ELF header")
        let count = try bytes.u16(0x38, "the ELF header")

        guard tableOffset != 0 else { return [] }
        guard entrySize == programHeaderSize else {
            throw ELFInspectionError.malformedProgramTable("entry size is \(entrySize), expected \(programHeaderSize)")
        }
        guard count != phnXNum else {
            throw ELFInspectionError.malformedProgramTable("an extended program header count is not supported")
        }

        var ranges = [(UInt64, UInt64)]()
        for index in 0 ..< Int(count) {
            let base = try bytes.offset(tableOffset, plus: UInt64(index) * UInt64(programHeaderSize), "program header \(index)")
            guard bytes.has(base, count: programHeaderSize) else {
                throw ELFInspectionError.truncated("program header \(index)")
            }
            guard try bytes.u32(base, "program header \(index)") == ptNote else { continue }
            let offset = try bytes.u64(base + 8, "program header \(index)")
            let size = try bytes.u64(base + 32, "program header \(index)")
            try bytes.requireRange(offset, size, "program header \(index)'s segment")
            ranges.append((offset, size))
        }
        return ranges
    }

    // MARK: - Notes

    /// The one GNU build-id among the notes in `ranges` (already checked against the file), or nil.
    private static func buildID(inNotes ranges: [(UInt64, UInt64)], _ bytes: Bytes) throws -> ELFBuildID? {
        var found: [UInt8]?
        for (rangeOffset, rangeSize) in ranges {
            var cursor = Int(rangeOffset)
            let end = Int(rangeOffset + rangeSize)
            while cursor < end {
                guard end - cursor >= 12 else { throw ELFInspectionError.malformedNote("a note header is cut short") }
                let nameSize = Int(try bytes.u32(cursor, "a note header"))
                let descSize = Int(try bytes.u32(cursor + 4, "a note header"))
                let type = try bytes.u32(cursor + 8, "a note header")
                let nameStart = cursor + 12
                let (nameEnd, nameOverflow) = nameStart.addingReportingOverflow(align4(nameSize))
                guard !nameOverflow, nameEnd <= end else { throw ELFInspectionError.malformedNote("a note name runs past its section") }
                let (descEnd, descOverflow) = nameEnd.addingReportingOverflow(align4(descSize))
                guard !descOverflow, descEnd <= end else {
                    throw ELFInspectionError.malformedNote("a note descriptor runs past its section")
                }

                if type == ntGnuBuildID, bytes.slice(nameStart ..< nameStart + nameSize) == Array("GNU\0".utf8) {
                    // The same note is normally reachable through two ranges only across tables
                    // (segment vs section), never inside one table's list: a second one is a conflict.
                    guard found == nil else { throw ELFInspectionError.duplicateBuildID }
                    found = bytes.slice(nameEnd ..< nameEnd + descSize)
                }
                cursor = descEnd
            }
        }
        guard let found else { return nil }
        guard let id = ELFBuildID(bytes: found) else { throw ELFInspectionError.invalidBuildID(byteCount: found.count) }
        return id
    }

    private static func align4(_ value: Int) -> Int { (value + 3) & ~3 }

    // MARK: - Bounds-checked reads

    /// Reads for untrusted binary layout: every accessor throws `truncated` rather than trapping.
    private struct Bytes {
        let data: Data
        var count: Int { data.count }

        func has(_ offset: Int, count length: Int) -> Bool {
            offset >= 0 && length >= 0 && offset <= count && length <= count - offset
        }

        /// `offset + size` must lie inside the file, without overflow.
        func requireRange(_ offset: UInt64, _ size: UInt64, _ what: String) throws {
            let (end, overflow) = offset.addingReportingOverflow(size)
            guard !overflow, end <= UInt64(count) else { throw ELFInspectionError.truncated(what) }
        }

        func offset(_ base: UInt64, plus extra: UInt64, _ what: String) throws -> Int {
            let (sum, overflow) = base.addingReportingOverflow(extra)
            guard !overflow, sum <= UInt64(Int.max), sum <= UInt64(count) else { throw ELFInspectionError.truncated(what) }
            return Int(sum)
        }

        func u8(_ offset: Int, _ what: String) throws -> UInt8 {
            guard has(offset, count: 1) else { throw ELFInspectionError.truncated(what) }
            return data[data.startIndex + offset]
        }

        func u16(_ offset: Int, _ what: String) throws -> UInt16 {
            UInt16(truncatingIfNeeded: try le(offset, 2, what))
        }

        func u32(_ offset: Int, _ what: String) throws -> UInt32 {
            UInt32(truncatingIfNeeded: try le(offset, 4, what))
        }

        func u64(_ offset: Int, _ what: String) throws -> UInt64 {
            try le(offset, 8, what)
        }

        private func le(_ offset: Int, _ width: Int, _ what: String) throws -> UInt64 {
            guard has(offset, count: width) else { throw ELFInspectionError.truncated(what) }
            var value: UInt64 = 0
            for index in 0 ..< width {
                value |= UInt64(data[data.startIndex + offset + index]) << UInt64(8 * index)
            }
            return value
        }

        func slice(_ range: Range<Int>) -> [UInt8] {
            Array(data[data.startIndex + range.lowerBound ..< data.startIndex + range.upperBound])
        }

        func firstZero(from start: Int, before end: Int) -> Int? {
            guard start >= 0, start < end, end <= count else { return nil }
            return (start ..< end).first { data[data.startIndex + $0] == 0 }
        }
    }
}
