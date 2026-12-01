import Foundation
import CryptoKit

// MARK: - Update package inspection (read-only)
//
// Used when an update NSP is dropped onto an external import source. Everything here only reads:
//  - the PFS0 container is parsed and checked for completeness (a partly copied file is shorter
//    than its own table says),
//  - every plain NCA is hashed: Nintendo names an NCA after the first 16 bytes of its SHA-256,
//    so a mismatch means a damaged download or copy,
//  - title ID, content type and version come from the package's content meta via
//    `nx_extract --contents` (never from the file name).

struct PFS0Entry {
    let name: String
    let offset: UInt64   // absolute offset in the file
    let size: UInt64
}

struct PackageContent: Equatable {
    /// "Application", "Patch", "AddOnContent", …
    let type: String
    let titleId: String
    let version: Int
}

enum UpdatePackageInspector {
    enum InspectionError: Error {
        case message(String)
        var text: String {
            switch self { case .message(let s): return s }
        }
    }

    static var nxExtractPath: String { "\(NXPaths.repoPath)/dm/tools/nx_extract_bin/nx_extract" }

    // MARK: PFS0

    /// Reads the PFS0 file table. Throws when the file is no PFS0 container or is shorter than its table says.
    static func readPFS0(_ url: URL) throws -> [PFS0Entry] {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw InspectionError.message(tr("Datei kann nicht gelesen werden", "The file cannot be read"))
        }
        defer { try? handle.close() }

        let header = (try? handle.read(upToCount: 16)) ?? Data()
        guard header.count == 16, header.starts(with: [0x50, 0x46, 0x53, 0x30]) else {
            throw InspectionError.message(tr("Kein NSP-Container (PFS0-Kennung fehlt)", "Not an NSP container (no PFS0 magic)"))
        }
        let count = Int(header.u32(at: 4))
        let stringSize = Int(header.u32(at: 8))
        guard count > 0, count < 4096, stringSize < 1 << 20 else {
            throw InspectionError.message(tr("Ungültige Dateitabelle im NSP", "Invalid file table in the NSP"))
        }
        let table = (try? handle.read(upToCount: count * 24 + stringSize)) ?? Data()
        guard table.count == count * 24 + stringSize else {
            throw InspectionError.message(tr("NSP-Kopf unvollständig", "NSP header incomplete"))
        }
        let dataStart = UInt64(16 + count * 24 + stringSize)
        let strings = table.subdata(in: (count * 24)..<table.count)

        var entries: [PFS0Entry] = []
        for i in 0..<count {
            let base = i * 24
            let offset = table.u64(at: base)
            let size = table.u64(at: base + 8)
            let nameOffset = Int(table.u32(at: base + 16))
            // Garbage in a damaged header must not overflow (which would stop the app).
            let (start, startOverflow) = dataStart.addingReportingOverflow(offset)
            let (_, endOverflow) = start.addingReportingOverflow(size)
            guard !startOverflow, !endOverflow else {
                throw InspectionError.message(tr("Ungültige Dateitabelle im NSP", "Invalid file table in the NSP"))
            }
            guard nameOffset < strings.count else {
                throw InspectionError.message(tr("Ungültiger Dateiname im NSP", "Invalid file name in the NSP"))
            }
            let nameBytes = strings[strings.startIndex + nameOffset..<strings.endIndex].prefix { $0 != 0 }
            entries.append(PFS0Entry(name: String(decoding: nameBytes, as: UTF8.self),
                                     offset: start,
                                     size: size))
        }

        let fileSize = UInt64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) ?? 0)
        let end = entries.map { $0.offset + $0.size }.max() ?? dataStart
        guard fileSize >= end else {
            throw InspectionError.message(tr("Datei unvollständig: \(ByteCountFormatter.string(fromByteCount: Int64(fileSize), countStyle: .file)) von \(ByteCountFormatter.string(fromByteCount: Int64(end), countStyle: .file))",
                                             "File incomplete: \(ByteCountFormatter.string(fromByteCount: Int64(fileSize), countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: Int64(end), countStyle: .file))"))
        }
        return entries
    }

    /// Hashes every plain NCA and compares the hash with its file name.
    /// Returns the number of checked NCAs. NCZ (NSZ-compressed) entries are skipped – their name is the hash
    /// of the uncompressed NCA – and are covered by `nx_extract`, which opens them.
    static func verifyNCAHashes(_ url: URL, entries: [PFS0Entry], progress: (Double) -> Void) throws -> Int {
        let ncas = entries.filter { entry in
            let lower = entry.name.lowercased()
            let stem = lower.replacingOccurrences(of: ".cnmt.nca", with: "").replacingOccurrences(of: ".nca", with: "")
            return lower.hasSuffix(".nca") && stem.count == 32 && stem.allSatisfy(\.isHexDigit)
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw InspectionError.message(tr("Datei kann nicht gelesen werden", "The file cannot be read"))
        }
        defer { try? handle.close() }

        let total = max(1, ncas.reduce(UInt64(0)) { $0 + $1.size })
        var done: UInt64 = 0
        for nca in ncas {
            try handle.seek(toOffset: nca.offset)
            var hasher = SHA256()
            var remaining = nca.size
            while remaining > 0 {
                let chunk = Int(min(remaining, 8 << 20))
                guard let data = try handle.read(upToCount: chunk), data.count == chunk else {
                    throw InspectionError.message(tr("Lesefehler in \(nca.name)", "Read error in \(nca.name)"))
                }
                hasher.update(data: data)
                remaining -= UInt64(chunk)
                done += UInt64(chunk)
                progress(Double(done) / Double(total))
            }
            let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            let expected = String(nca.name.lowercased().prefix(32))
            guard digest.hasPrefix(expected) else {
                throw InspectionError.message(tr("Prüfsumme falsch: \(nca.name) ist beschädigt", "Checksum mismatch: \(nca.name) is damaged"))
            }
        }
        return ncas.count
    }

    // MARK: Content meta via nx_extract

    /// Reads the content metas of each package. Result has one entry per input file, in order;
    /// a package that could not be read gets an empty list.
    static func contents(of packages: [URL], prodKeysPath: String) throws -> [[PackageContent]] {
        guard !packages.isEmpty else { return [] }
        guard FileManager.default.isExecutableFile(atPath: nxExtractPath) else {
            throw InspectionError.message(tr("nx_extract fehlt – bitte die nxnative-Einrichtung prüfen", "nx_extract is missing – please check the nxnative setup"))
        }
        guard ProdKeysFile.validate(path: prodKeysPath) == .valid else {
            throw InspectionError.message(tr("prod.keys fehlen oder sind unvollständig (Einstellungen)", "prod.keys missing or incomplete (Settings)"))
        }
        let result = CommandRunner.run(nxExtractPath, [prodKeysPath, "--contents"] + packages.map(\.path))
        if result.exitCode == 6 {
            throw InspectionError.message(tr("Die prod.keys können dieses Paket nicht öffnen (zu alt?)", "The prod.keys cannot open this package (too old?)"))
        }
        guard result.exitCode == 0 || result.exitCode == 5 else {
            throw InspectionError.message(tr("nx_extract konnte die Pakete nicht lesen (Code \(result.exitCode))",
                                             "nx_extract could not read the packages (code \(result.exitCode))"))
        }

        var lists = Array(repeating: [PackageContent](), count: packages.count)
        var current = -1
        for line in result.output.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ")
            if parts.first == "package", parts.count >= 2, let index = Int(parts[1]) {
                current = index
            } else if parts.first == "content", parts.count == 4,
                      current >= 0, current < lists.count,
                      let tid = SwitchTitleID.normalized(String(parts[2])),
                      let version = Int(parts[3]) {
                lists[current].append(PackageContent(type: String(parts[1]), titleId: tid, version: version))
            }
        }
        return lists
    }
}

private extension Data {
    func u32(at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        for i in 0..<4 { value |= UInt32(self[startIndex + offset + i]) << (8 * i) }
        return value
    }

    func u64(at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 { value |= UInt64(self[startIndex + offset + i]) << (8 * i) }
        return value
    }
}
