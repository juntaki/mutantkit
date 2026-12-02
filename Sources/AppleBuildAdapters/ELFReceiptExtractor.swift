import Foundation
import MutationModel
import SwiftPMToolchain

/// The one place that says how an ELF image's GNU build-id becomes the image identity a schemata
/// build receipt and the runtime transcript compare.
///
/// **Rule: the first 16 bytes of the build-id note's descriptor, as 32 lowercase hex characters.**
/// A build-id shorter than 16 bytes is refused, never padded; a longer one (SHA-1's 20 bytes, a
/// 64-byte `--build-id=sha512`) is cut to its first 16 bytes. The in-process runtime
/// (`MutantKitSchemataRuntimeC`, the ELF branch of its image-identity read) must derive the same 16
/// bytes from the same note; `SchemataImageIdentityVectors` holds the vectors both sides' tests use.
public enum SchemataImageIdentity {
    public static let byteCount = 16

    /// `nil` when `buildID` carries fewer than `byteCount` bytes.
    public static func imageUUID(fromBuildID buildID: ELFBuildID) -> ImageUUID? {
        let hex = buildID.rawValue
        guard hex.count >= byteCount * 2 else { return nil }
        return ImageUUID(rawValue: String(hex.prefix(byteCount * 2)))
    }
}

public enum ELFReceiptError: Error, CustomStringConvertible, Equatable, Sendable {
    case buildIDTooShort(byteCount: Int)
    case unsupportedMachine(UInt16)

    public var description: String {
        switch self {
        case let .buildIDTooShort(byteCount):
            "the image's GNU build-id has \(byteCount) bytes, fewer than the \(SchemataImageIdentity.byteCount) an image identity is cut from"
        case let .unsupportedMachine(value):
            "ELF e_machine \(value) is not an architecture this extractor maps to a receipt identity (x86_64 and aarch64 only)"
        }
    }
}

/// Reads a linked ELF image (a Linux test product, executable or shared library) for its receipt
/// identity: one slice, identified by `SchemataImageIdentity`. Refuses what it cannot identify:
/// no build-id, a short one, two conflicting ones, or an architecture without a receipt mapping.
public struct ELFReceiptExtractor: BuiltImageInspecting {
    public init() {}

    public func inspectImage(at url: URL) throws -> InspectedMachOImage {
        let data: Data
        do {
            // Not mapped: a file truncated by a concurrent relink must not become a SIGBUS later.
            data = try Data(contentsOf: url)
        } catch {
            throw ELFInspectionError.unreadableFile(error.localizedDescription)
        }
        return try Self.inspectImage(data: data)
    }

    static func inspectImage(data: Data) throws -> InspectedMachOImage {
        let image = try ELFImage.read(data: data, expecting: .linkedImage)
        // A linked image always has one (the reader refuses it otherwise).
        guard let buildID = image.buildID else { throw ELFInspectionError.missingBuildID }
        guard let uuid = SchemataImageIdentity.imageUUID(fromBuildID: buildID) else {
            throw ELFReceiptError.buildIDTooShort(byteCount: buildID.rawValue.count / 2)
        }
        let architecture = try Self.architecture(of: image.machine)
        return InspectedMachOImage(
            contentHash: SHA256Digest.of(data), slices: [MachOSliceReceipt(architecture: architecture, imageUUID: uuid)]
        )
    }

    /// Receipt architectures are Mach-O cpu types, so the same machine reads the same on both hosts
    /// (`BuiltArchitectureIdentity.displayName` already names these two).
    private static func architecture(of machine: ELFMachine) throws -> ArchitectureIdentity {
        switch machine.rawValue {
        case 62: ArchitectureIdentity(cpuType: 0x0100_0007, cpuSubtype: 3) // x86_64, CPU_SUBTYPE_X86_64_ALL
        case 183: ArchitectureIdentity(cpuType: 0x0100_000C, cpuSubtype: 0) // arm64, CPU_SUBTYPE_ARM64_ALL
        default: throw ELFReceiptError.unsupportedMachine(machine.rawValue)
        }
    }
}

/// Inspects whatever image a host's build produced, chosen by the file's own magic rather than by
/// the host, so a Mach-O is never read as an ELF or the reverse.
public struct HostImageInspector: BuiltImageInspecting {
    public init() {}

    public func inspectImage(at url: URL) throws -> InspectedMachOImage {
        let head = (try? FileHandle(forReadingFrom: url)).flatMap { handle in
            defer { try? handle.close() }
            return try? handle.read(upToCount: 4)
        }
        if head == Data([0x7F, 0x45, 0x4C, 0x46]) { return try ELFReceiptExtractor().inspectImage(at: url) }
        return try MachOReceiptExtractor().inspectImage(at: url)
    }
}
