import Foundation
@testable import SwiftPMToolchain
import Testing

private func refusal(_ bytes: [UInt8], as kind: ELFImageKind = .linkedImage) -> ELFInspectionError? {
    do {
        _ = try ELFImage.read(data: Data(bytes), expecting: kind)
        return nil
    } catch let error as ELFInspectionError {
        return error
    } catch {
        Issue.record("untyped error \(error)")
        return nil
    }
}

/// The recorded Linux executable, kept as base64 text so the leak scan can read every shipped file.
private func recordedExecutable() throws -> Data {
    let text = try String(contentsOf: fixture("hello-nosh.elf.base64.txt"), encoding: .utf8)
    return try #require(Data(base64Encoded: text, options: .ignoreUnknownCharacters))
}

private func fixture(_ name: String) throws -> URL {
    let url = try #require(Bundle.module.resourceURL).appendingPathComponent("Fixtures/LinuxToolchain/\(name)")
    try #require(FileManager.default.fileExists(atPath: url.path), "missing fixture \(name)")
    return url
}

@Suite("ELF image reader")
struct ELFImageTests {
    private func read(_ built: MinimalELF.Built, as kind: ELFImageKind = .linkedImage) throws -> ELFImage {
        try ELFImage.read(data: built.data, expecting: kind)
    }

    private static let buildID20: [UInt8] = Array(0 ..< 20)

    private func note(_ id: [UInt8] = buildID20) -> MinimalELF.Section {
        MinimalELF.Section(name: ".note.gnu.build-id", type: 7, bytes: MinimalELF.buildIDNote(id))
    }

    @Test("Reads the GNU build-id, machine and the raw bytes of a named section")
    func readsIdentity() throws {
        let built = MinimalELF.linkedImage(buildID: [0xDE, 0xAD, 0xBE, 0xEF, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16])
        let image = try read(built)

        #expect(image.buildID?.rawValue == "deadbeef0102030405060708090a0b0c0d0e0f10")
        #expect(image.machine.description == "x86_64")
        #expect(image.fileType == .sharedObject)
        #expect(image.sectionNames == [".note.gnu.build-id", ".text", ".rodata", ".shstrtab"])
        #expect(try image.sectionBytes(named: ".text") == Data([0x90, 0x90, 0xC3]))
        #expect(try image.sectionBytes(named: ".rodata") == Data("hello\0".utf8))
    }

    @Test("A relocatable object needs no build-id; a linked image without one is refused")
    func buildIDPolicy() throws {
        let object = MinimalELF.build(
            [MinimalELF.Section(name: ".text", flags: 0x6, bytes: [0xC3])], options: .init(fileType: 1)
        )
        let image = try read(object, as: .relocatableObject)
        #expect(image.buildID == nil)
        #expect(image.fileType == .relocatable)

        let noID = MinimalELF.build([MinimalELF.Section(name: ".text", bytes: [0xC3])])
        #expect(refusal(noID.bytes) == .missingBuildID)
    }

    @Test("A file of the wrong kind is refused, not read as the other kind")
    func wrongKind() {
        let linked = MinimalELF.linkedImage()
        #expect(refusal(linked.bytes, as: .relocatableObject) == .unexpectedFileType(found: .sharedObject, expected: .relocatableObject))
        let object = MinimalELF.build([], options: .init(fileType: 1))
        #expect(refusal(object.bytes) == .unexpectedFileType(found: .relocatable, expected: .linkedImage))
    }

    @Test("Two build-id notes in one table, or a build-id of an impossible length, are refused")
    func buildIDConflicts() {
        let twice = MinimalELF.build([
            MinimalELF.Section(name: ".note.a", type: 7, bytes: MinimalELF.buildIDNote(Array(0 ..< 20))),
            MinimalELF.Section(name: ".note.b", type: 7, bytes: MinimalELF.buildIDNote(Array(1 ..< 21)))
        ])
        #expect(refusal(twice.bytes) == .duplicateBuildID)

        #expect(refusal(MinimalELF.build([note([1, 2, 3])]).bytes) == .invalidBuildID(byteCount: 3))
        #expect(refusal(MinimalELF.build([note(Array(repeating: 7, count: 65))]).bytes) == .invalidBuildID(byteCount: 65))
    }

    @Test("Notes that are not the GNU build-id are ignored; a malformed note is refused")
    func notes() throws {
        let other = MinimalELF.build([
            MinimalELF.Section(name: ".note.ABI-tag", type: 7, bytes: MinimalELF.buildIDNote([1, 2, 3, 4], owner: "GNU\0", type: 1)),
            note(Array(0 ..< 8))
        ])
        #expect(try read(other).buildID?.rawValue == "0001020304050607")

        // Another owner using the same type number is not a GNU build-id.
        let foreign = MinimalELF.build([
            MinimalELF.Section(name: ".note.x", type: 7, bytes: MinimalELF.buildIDNote(Array(0 ..< 20), owner: "ABC\0"))
        ])
        #expect(refusal(foreign.bytes) == .missingBuildID)

        // A descriptor size that runs past the section.
        var bytes = MinimalELF.buildIDNote(Array(0 ..< 20))
        bytes.replaceSubrange(4 ..< 8, with: MinimalELF.le32(4000))
        let overrun = MinimalELF.build([MinimalELF.Section(name: ".note.gnu.build-id", type: 7, bytes: bytes)])
        #expect(refusal(overrun.bytes) == .malformedNote("a note descriptor runs past its section"))

        // A header cut short.
        let cut = MinimalELF.build([MinimalELF.Section(name: ".note.gnu.build-id", type: 7, bytes: [1, 2, 3, 4, 5, 6, 7, 8])])
        #expect(refusal(cut.bytes) == .malformedNote("a note header is cut short"))
    }

    // MARK: - PT_NOTE and SHT_NOTE

    @Test("PT_NOTE and SHT_NOTE that carry the same build-id agree")
    func segmentAndSectionAgree() throws {
        let built = MinimalELF.build([note(), MinimalELF.Section(name: ".text", bytes: [0xC3])], options: .init(noteSegments: [0]))
        #expect(try read(built).buildID?.rawValue == "000102030405060708090a0b0c0d0e0f10111213")
    }

    @Test("A stripped image (no section table) is identified by its PT_NOTE alone")
    func segmentOnly() throws {
        let built = MinimalELF.build([note()], options: .init(noteSegments: [0], omitSectionTable: true))
        let image = try read(built)
        #expect(image.buildID?.rawValue == "000102030405060708090a0b0c0d0e0f10111213")
        #expect(image.sectionNames.isEmpty)
        #expect(throws: ELFInspectionError.missingSection(".text")) { try image.sectionBytes(named: ".text") }
    }

    @Test("An image with only section headers is identified by its SHT_NOTE")
    func sectionOnly() throws {
        #expect(try read(MinimalELF.build([note()])).buildID?.rawValue == "000102030405060708090a0b0c0d0e0f10111213")
        // No program header table and no section table: nothing identifies the image.
        #expect(refusal(MinimalELF.build([note()], options: .init(omitSectionTable: true)).bytes) == .missingBuildID)
    }

    @Test("A PT_NOTE and an SHT_NOTE that disagree are refused, not reconciled")
    func segmentSectionConflict() {
        // Two notes in the file; the program header covers the second, the section table lists the first as a note.
        let built = MinimalELF.build(
            [note(Array(0 ..< 20)), MinimalELF.Section(name: ".other", type: 1, bytes: MinimalELF.buildIDNote(Array(1 ..< 21)))],
            options: .init(noteSegments: [1])
        )
        #expect(refusal(built.bytes) == .conflictingBuildID(
            programHeaders: "0102030405060708090a0b0c0d0e0f1011121314",
            sectionHeaders: "000102030405060708090a0b0c0d0e0f10111213"
        ))
    }

    @Test("A section table whose count lives in section 0 (e_shnum = 0) is read; one too big for the file is refused")
    func extendedSectionCount() throws {
        let built = MinimalELF.linkedImage()
        var bytes = built.bytes
        let count = bytes[MinimalELF.Field.sectionCount] // 5 headers: null, 3 user sections, .shstrtab
        bytes.replaceSubrange(MinimalELF.Field.sectionCount ..< MinimalELF.Field.sectionCount + 2, with: MinimalELF.le16(0))
        bytes.replaceSubrange(built.headerOffset(0) + 32 ..< built.headerOffset(0) + 40, with: MinimalELF.le64(UInt64(count)))
        #expect(refusal(bytes) == nil)
        #expect(try ELFImage.read(data: Data(bytes), expecting: .linkedImage).sectionNames.count == 4)

        bytes.replaceSubrange(built.headerOffset(0) + 32 ..< built.headerOffset(0) + 40, with: MinimalELF.le64(1 << 19))
        #expect(refusal(bytes) == .truncated("the section header table"))
    }

    @Test("A build-id in the program headers is accepted when the section table has none, and vice versa")
    func oneTableSuffices() throws {
        let segmentOnly = MinimalELF.build(
            [MinimalELF.Section(name: ".other", type: 1, bytes: MinimalELF.buildIDNote(Array(0 ..< 20)))],
            options: .init(noteSegments: [0])
        )
        #expect(try read(segmentOnly).buildID?.rawValue == "000102030405060708090a0b0c0d0e0f10111213")
    }

    @Test("Reading from a Data slice whose startIndex is not zero gives the same answer")
    func dataSlice() throws {
        let built = MinimalELF.linkedImage()
        let padded = Data(repeating: 0xAA, count: 17) + built.data
        let image = try ELFImage.read(data: padded.dropFirst(17), expecting: .linkedImage)
        #expect(image.buildID == (try read(built)).buildID)
        #expect(try image.sectionBytes(named: ".text") == Data([0x90, 0x90, 0xC3]))
    }

    @Test("Program header faults are refused with a reason, never read past")
    func programTableFaults() {
        let base = MinimalELF.build([note()], options: .init(noteSegments: [0]))

        var badEntry = base.bytes
        badEntry.replaceSubrange(MinimalELF.Field.programEntrySize ..< MinimalELF.Field.programEntrySize + 2, with: MinimalELF.le16(32))
        #expect(refusal(badEntry) == .malformedProgramTable("entry size is 32, expected 56"))

        var extended = base.bytes
        extended.replaceSubrange(MinimalELF.Field.programCount ..< MinimalELF.Field.programCount + 2, with: MinimalELF.le16(0xFFFF))
        #expect(refusal(extended) == .malformedProgramTable("an extended program header count is not supported"))

        var tooMany = base.bytes
        tooMany.replaceSubrange(MinimalELF.Field.programCount ..< MinimalELF.Field.programCount + 2, with: MinimalELF.le16(5000))
        // Entries past the real ones read file bytes until the table runs off the end.
        guard case let .truncated(what)? = refusal(tooMany) else { Issue.record("expected truncated"); return }
        #expect(what.hasPrefix("program header "))

        var hugeOffset = base.bytes
        let programTable = MinimalELF.Field.programTableOffset
        hugeOffset.replaceSubrange(programTable ..< programTable + 8, with: MinimalELF.le64(.max - 3))
        #expect(refusal(hugeOffset) == .truncated("program header 0"))

        // The segment's file size runs past the end of the file (p_filesz at +32).
        var pastEnd = base.bytes
        pastEnd.replaceSubrange(64 + 32 ..< 64 + 40, with: MinimalELF.le64(1 << 40))
        #expect(refusal(pastEnd) == .truncated("program header 0's segment"))
        var overflow = base.bytes
        overflow.replaceSubrange(64 + 8 ..< 64 + 16, with: MinimalELF.le64(.max))
        #expect(refusal(overflow) == .truncated("program header 0's segment"))
    }

    // MARK: - Identification and tables

    @Test("Not-ELF, 32-bit, big-endian and a bad identification version are named refusals")
    func identification() {
        #expect(refusal([]) == .notELF)
        #expect(refusal(Array("MZ".utf8)) == .notELF)
        #expect(refusal(Array("not an elf file at all".utf8)) == .notELF)
        #expect(refusal([0x7F, 0x45, 0x4C, 0x46, 2, 1, 1]) == .truncated("the ELF header"))
        #expect(refusal(MinimalELF.build([], options: .init(elfClass: 1)).bytes) == .unsupportedClass(1))
        #expect(refusal(MinimalELF.build([], options: .init(encoding: 2)).bytes) == .unsupportedByteOrder(2))
        #expect(refusal(MinimalELF.build([], options: .init(identVersion: 0)).bytes) == .unsupportedVersion(0))
    }

    @Test("Section table faults are refused with a reason, never read past")
    func sectionTableFaults() {
        let base = MinimalELF.linkedImage()

        var noTable = base.bytes
        noTable.replaceSubrange(MinimalELF.Field.sectionTableOffset ..< MinimalELF.Field.sectionTableOffset + 8, with: MinimalELF.le64(0))
        #expect(refusal(noTable) == .missingBuildID) // the only build-id was in a section

        var hugeOffset = base.bytes
        let sectionTable = MinimalELF.Field.sectionTableOffset
        hugeOffset.replaceSubrange(sectionTable ..< sectionTable + 8, with: MinimalELF.le64(.max - 3))
        #expect(refusal(hugeOffset) == .truncated("section header 0"))

        var badEntry = base.bytes
        badEntry.replaceSubrange(MinimalELF.Field.entrySize ..< MinimalELF.Field.entrySize + 2, with: MinimalELF.le16(32))
        #expect(refusal(badEntry) == .malformedSectionTable("entry size is 32, expected 64"))

        var tooMany = base.bytes
        tooMany.replaceSubrange(MinimalELF.Field.sectionCount ..< MinimalELF.Field.sectionCount + 2, with: MinimalELF.le16(5000))
        #expect(refusal(tooMany) == .truncated("the section header table"))

        var badNames = base.bytes
        badNames.replaceSubrange(MinimalELF.Field.nameTableIndex ..< MinimalELF.Field.nameTableIndex + 2, with: MinimalELF.le16(0))
        #expect(refusal(badNames) == .malformedSectionTable("the section name table index 0 is out of range"))
        badNames.replaceSubrange(MinimalELF.Field.nameTableIndex ..< MinimalELF.Field.nameTableIndex + 2, with: MinimalELF.le16(40))
        #expect(refusal(badNames) == .malformedSectionTable("the section name table index 40 is out of range"))
    }

    @Test("A section whose bytes extend past the end of the file is refused")
    func sectionPastEnd() {
        let built = MinimalELF.linkedImage()
        var bytes = built.bytes
        // Section 2 (.text): size field is at header + 32.
        let size = built.headerOffset(2) + 32
        bytes.replaceSubrange(size ..< size + 8, with: MinimalELF.le64(1 << 40))
        #expect(refusal(bytes) == .truncated("section 2's bytes"))

        var overflow = built.bytes
        let offset = built.headerOffset(2) + 24
        overflow.replaceSubrange(offset ..< offset + 8, with: MinimalELF.le64(.max))
        #expect(refusal(overflow) == .truncated("section 2's bytes"))
    }

    @Test("A section name offset outside the name table, or never terminated, is refused")
    func sectionNames() {
        let built = MinimalELF.linkedImage()
        var outside = built.bytes
        outside.replaceSubrange(built.headerOffset(2) ..< built.headerOffset(2) + 4, with: MinimalELF.le32(9999))
        #expect(refusal(outside) == .malformedSectionTable("a section name offset lies outside the name table"))

        // Overwrite the last byte of the name table (a terminator).
        let nameTable = built.headerOffset(4)
        var unterminated = built.bytes
        let tableStart = Int(Self.le64(unterminated, nameTable + 24))
        let tableSize = Int(Self.le64(unterminated, nameTable + 32))
        unterminated[tableStart + tableSize - 1] = 0x41
        #expect(refusal(unterminated) == .malformedSectionTable("a section name is not terminated inside the name table"))
    }

    private static func le64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        bytes[offset ..< offset + 8].enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << UInt64(8 * $1.offset) }
    }

    @Test("Duplicate and missing section names are never guessed at")
    func sectionLookup() throws {
        let twice = MinimalELF.build([
            MinimalELF.Section(name: ".text", bytes: [1]),
            MinimalELF.Section(name: ".text", bytes: [2]),
            note()
        ])
        let image = try read(twice)
        #expect(throws: ELFInspectionError.duplicateSection(".text")) { try image.sectionBytes(named: ".text") }
        #expect(throws: ELFInspectionError.missingSection(".data")) { try image.sectionBytes(named: ".data") }
    }

    @Test("A compressed section is not offered as the program's own bytes")
    func compressed() throws {
        let image = try read(MinimalELF.build([note(), MinimalELF.Section(name: ".text", flags: 0x2 | 0x800, bytes: [1, 2, 3])]))
        #expect(throws: ELFInspectionError.compressedSection(".text")) { try image.sectionBytes(named: ".text") }
    }

    @Test("SHT_NOBITS sections have no file bytes and are not offered")
    func noBits() throws {
        let image = try read(MinimalELF.build([note(), MinimalELF.Section(name: ".bss", type: 8, flags: 0x3, bytes: [])]))
        #expect(image.sectionNames == [".note.gnu.build-id", ".shstrtab"])
        #expect(throws: ELFInspectionError.missingSection(".bss")) { try image.sectionBytes(named: ".bss") }
    }
}

@Suite("ELF image reader under corruption")
struct ELFImageCorruptionTests {
    // MARK: - Corruption

    private static var variants: [(String, MinimalELF.Built)] { [
        ("sections", MinimalELF.linkedImage()),
        ("segment+sections", MinimalELF.build(
            [MinimalELF.Section(name: ".note.gnu.build-id", type: 7, bytes: MinimalELF.buildIDNote(Array(0 ..< 20))),
             MinimalELF.Section(name: ".text", flags: 0x6, bytes: [0x90, 0xC3])],
            options: .init(noteSegments: [0])
        ))
    ] }

    @Test("Every proper prefix of a valid image is refused with a typed error, never a trap")
    func everyPrefixIsRefused() {
        for (label, built) in Self.variants {
            for length in 0 ..< built.bytes.count {
                #expect(refusal(Array(built.bytes[0 ..< length])) != nil, "\(label): prefix of \(length) bytes was accepted")
            }
            #expect(refusal(built.bytes) == nil, "\(label)")
        }
    }

    @Test("Flipping any single byte never traps and never silently changes the build-id")
    func singleByteCorruption() throws {
        for (label, original) in Self.variants {
            let identity = try #require(try ELFImage.read(data: original.data, expecting: .linkedImage).buildID)
            let noteRange = original.contentOffsets[0] ..< original.contentOffsets[0] + MinimalELF.buildIDNote(Array(0 ..< 20)).count
            for offset in 0 ..< original.bytes.count {
                var bytes = original.bytes
                bytes[offset] ^= 0xFF
                let image: ELFImage
                do {
                    image = try ELFImage.read(data: Data(bytes), expecting: .linkedImage)
                } catch is ELFInspectionError {
                    continue
                }
                if !noteRange.contains(offset) {
                    #expect(image.buildID == identity, "\(label): flipping byte \(offset) changed the build-id")
                }
            }
        }
    }

    @Test("The recorded Linux executable (no section table): build-id from PT_NOTE")
    func recordedStripped() throws {
        let image = try ELFImage.read(data: recordedExecutable(), expecting: .linkedImage)
        #expect(image.buildID?.rawValue == "e1d4e542c0d8800b7fe488b3265635de4d4a0e1a")
        #expect(image.machine.description == "x86_64")
        #expect(image.fileType == .sharedObject) // a PIE
        #expect(image.sectionNames.isEmpty)
        #expect(throws: ELFInspectionError.self) { try ELFImage.read(data: recordedExecutable(), expecting: .relocatableObject) }
    }

    /// 400 deterministic mutations (header flips, scattered flips, truncations, huge words) of a real
    /// linked executable and of a synthetic image with both tables. None may trap; every outcome is an
    /// image or a typed `ELFInspectionError`. (The same kinds of mutation trapped a third-party ELF
    /// library in the spike that led to writing this reader.)
    @Test("400 seeded mutations of real and synthetic images never trap and never throw an untyped error")
    func fuzz() throws {
        let real = try [UInt8](recordedExecutable())
        let synthetic = Self.variants[1].1.bytes
        var rng = SplitMix64(seed: 7)
        var refused = 0
        var accepted = 0
        for index in 0 ..< 400 {
            var bytes = index.isMultiple(of: 2) ? real : synthetic
            switch rng.next() % 4 {
            case 0:
                for _ in 0 ..< Int(1 + rng.next() % 4) {
                    bytes[Int(rng.next() % UInt64(min(bytes.count, 0x80)))] = UInt8(truncatingIfNeeded: rng.next())
                }
            case 1:
                for _ in 0 ..< Int(1 + rng.next() % 6) {
                    bytes[Int(rng.next() % UInt64(bytes.count))] = UInt8(truncatingIfNeeded: rng.next())
                }
            case 2:
                bytes = Array(bytes[0 ..< Int(rng.next() % UInt64(bytes.count))])
            default:
                let word = Int(rng.next() % UInt64(min(bytes.count - 8, 4096))) & ~7
                let values: [UInt64] = [.max, UInt64(Int.max), 1 << 40, 0xFFFF_FFF0, UInt64(bytes.count + 1)]
                bytes.replaceSubrange(word ..< word + 8, with: MinimalELF.le64(values[Int(rng.next() % 5)]))
            }
            do {
                _ = try ELFImage.read(data: Data(bytes), expecting: .linkedImage)
                accepted += 1
            } catch is ELFInspectionError {
                refused += 1
            }
        }
        #expect(refused > 100, "the mutations should mostly be refused (refused \(refused), accepted \(accepted))")
        #expect(refused + accepted == 400)
    }

    @Test("An unreadable path is a typed error")
    func unreadable() {
        let url = TestTemp.root.appendingPathComponent("no-such-elf-\(UUID().uuidString)")
        do {
            _ = try ELFImage.read(at: url, expecting: .linkedImage)
            Issue.record("expected a refusal")
        } catch let error as ELFInspectionError {
            guard case .unreadableFile = error else { Issue.record("wrong case \(error)"); return }
        } catch {
            Issue.record("untyped error \(error)")
        }
    }
}

/// Deterministic generator so a failing mutation reproduces.
private struct SplitMix64 {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
