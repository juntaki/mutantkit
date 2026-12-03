import Foundation

/// Hand-assembled little-endian ELF64 image: header, section contents, a section name
/// table and the section header table (placed last, so every proper prefix of a built
/// file is truncated). Every byte is visible here, so a test can break exactly one
/// field and prove the reader refuses it.
enum MinimalELF {
    struct Section {
        var name: String
        var type: UInt32 = 1
        var flags: UInt64 = 0x2
        var bytes: [UInt8]
    }

    struct Options {
        var fileType: UInt16 = 3 // ET_DYN
        var machine: UInt16 = 62 // x86_64
        var elfClass: UInt8 = 2
        var encoding: UInt8 = 1
        var identVersion: UInt8 = 1
        var entrySize: UInt16 = 64
        /// Positions (in the `sections` argument) of sections a `PT_NOTE` program header also covers.
        var noteSegments: [Int] = []
        /// Leave the section header table out (a stripped image): e_shoff = 0.
        var omitSectionTable = false
    }

    /// An `NT_GNU_BUILD_ID` note section body.
    static func buildIDNote(_ id: [UInt8], owner: String = "GNU\0", type: UInt32 = 3) -> [UInt8] {
        var note = [UInt8]()
        note += le32(UInt32(owner.utf8.count))
        note += le32(UInt32(id.count))
        note += le32(type)
        note += Array(owner.utf8)
        while note.count % 4 != 0 { note.append(0) }
        note += id
        while note.count % 4 != 0 { note.append(0) }
        return note
    }

    static func le16(_ value: UInt16) -> [UInt8] { (0 ..< 2).map { UInt8(truncatingIfNeeded: value >> UInt16(8 * $0)) } }
    static func le32(_ value: UInt32) -> [UInt8] { (0 ..< 4).map { UInt8(truncatingIfNeeded: value >> UInt32(8 * $0)) } }
    static func le64(_ value: UInt64) -> [UInt8] { (0 ..< 8).map { UInt8(truncatingIfNeeded: value >> UInt64(8 * $0)) } }

    /// Offsets of header fields a test may overwrite.
    enum Field {
        static let programTableOffset = 0x20
        static let sectionTableOffset = 0x28
        static let programEntrySize = 0x36
        static let programCount = 0x38
        static let entrySize = 0x3A
        static let sectionCount = 0x3C
        static let nameTableIndex = 0x3E
    }

    struct Built {
        var bytes: [UInt8]
        /// File offset of each user section's contents (index = position in the `sections` argument).
        var contentOffsets: [Int]
        /// File offset of section header `n` (0 is the mandatory null section).
        var headerOffset: (Int) -> Int
        var data: Data { Data(bytes) }
    }

    static func build(_ sections: [Section], options: Options = Options()) -> Built {
        var file = [UInt8](repeating: 0, count: 64)
        file.replaceSubrange(0 ..< 4, with: [0x7F, 0x45, 0x4C, 0x46])
        file[4] = options.elfClass
        file[5] = options.encoding
        file[6] = options.identVersion
        file.replaceSubrange(16 ..< 18, with: le16(options.fileType))
        file.replaceSubrange(18 ..< 20, with: le16(options.machine))
        file.replaceSubrange(0x3A ..< 0x3C, with: le16(options.entrySize))

        // Program headers sit right after the ELF header, so the section table stays last.
        let programTableSize = options.noteSegments.count * 56
        file += [UInt8](repeating: 0, count: programTableSize)

        var contentOffsets = [Int]()
        for section in sections {
            while file.count % 8 != 0 { file.append(0) }
            contentOffsets.append(file.count)
            file += section.bytes
        }

        var nameTable: [UInt8] = [0]
        var nameOffsets = [UInt32]()
        for section in sections {
            nameOffsets.append(UInt32(nameTable.count))
            nameTable += Array(section.name.utf8) + [0]
        }
        let shstrtabName = UInt32(nameTable.count)
        nameTable += Array(".shstrtab".utf8) + [0]
        while file.count % 8 != 0 { file.append(0) }
        let nameTableOffset = file.count
        file += nameTable

        while file.count % 8 != 0 { file.append(0) }
        let tableOffset = file.count
        func header(name: UInt32, type: UInt32, flags: UInt64, offset: Int, size: Int) -> [UInt8] {
            var h = [UInt8]()
            h += le32(name) + le32(type) + le64(flags) + le64(0) // addr
            h += le64(UInt64(offset)) + le64(UInt64(size)) + le32(0) + le32(0) + le64(1) + le64(0)
            return h
        }
        file += header(name: 0, type: 0, flags: 0, offset: 0, size: 0) // SHT_NULL
        for (index, section) in sections.enumerated() {
            file += header(
                name: nameOffsets[index], type: section.type, flags: section.flags,
                offset: contentOffsets[index], size: section.bytes.count
            )
        }
        file += header(name: shstrtabName, type: 3, flags: 0, offset: nameTableOffset, size: nameTable.count)

        if !options.omitSectionTable {
            file.replaceSubrange(0x28 ..< 0x30, with: le64(UInt64(tableOffset)))
            file.replaceSubrange(0x3C ..< 0x3E, with: le16(UInt16(sections.count + 2)))
            file.replaceSubrange(0x3E ..< 0x40, with: le16(UInt16(sections.count + 1)))
        }
        if !options.noteSegments.isEmpty {
            file.replaceSubrange(0x20 ..< 0x28, with: le64(64))
            file.replaceSubrange(0x36 ..< 0x38, with: le16(56))
            file.replaceSubrange(0x38 ..< 0x3A, with: le16(UInt16(options.noteSegments.count)))
            for (slot, index) in options.noteSegments.enumerated() {
                var h = [UInt8]()
                h += le32(4) + le32(4) // PT_NOTE, PF_R
                h += le64(UInt64(contentOffsets[index])) + le64(0) + le64(0) // offset, vaddr, paddr
                h += le64(UInt64(sections[index].bytes.count)) + le64(UInt64(sections[index].bytes.count)) + le64(4)
                file.replaceSubrange(64 + slot * 56 ..< 64 + (slot + 1) * 56, with: h)
            }
        }
        return Built(bytes: file, contentOffsets: contentOffsets, headerOffset: { tableOffset + $0 * 64 })
    }

    /// A linked image with a build-id and two program sections.
    static func linkedImage(
        buildID: [UInt8] = Array(0 ..< 20), text: [UInt8] = [0x90, 0x90, 0xC3], rodata: [UInt8] = Array("hello\0".utf8)
    ) -> Built {
        build([
            Section(name: ".note.gnu.build-id", type: 7, bytes: buildIDNote(buildID)),
            Section(name: ".text", flags: 0x6, bytes: text),
            Section(name: ".rodata", bytes: rodata)
        ])
    }
}
