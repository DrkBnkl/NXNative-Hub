import Foundation
import CryptoKit

// MARK: - Dropping an update NSP onto an external import source
//
// The external source (USB drive) is otherwise strictly read-only. This is the one place that writes to it,
// and only after the user confirms a plan that passed every check:
//   1. the file is a complete PFS0 container whose NCAs match their hashes,
//   2. its content meta (read by nx_extract) is exactly one update (Patch),
//   3. the base game (Application) of that update is in exactly one folder on the drive,
//   4. the update is newer than any update already in that folder.
// Installing copies (or, from the same drive, moves) the file into the game's folder under the folder's
// naming scheme "<Game> [<update ID>][v<version>].nsp", verifies the copy, and moves the replaced
// updates (and macOS "._" companion files) to the Trash.

final class UpdateDropManager: ObservableObject {
    struct Check: Identifiable {
        let id = UUID()
        let title: String
        let detail: String
        let passed: Bool
    }

    struct Plan {
        let source: URL
        let gameName: String
        let gameFolder: URL
        let target: URL
        let updateTitleId: String
        let newVersion: Int
        /// Older updates of the same title ID in the game folder (file, version).
        let replacedUpdates: [(url: URL, version: Int)]
        /// The source lies on the same volume as the game folder: it can be moved instead of copied.
        let sourceOnSameVolume: Bool
        let sourceSize: Int64
    }

    enum Phase: Equatable {
        case idle
        case analyzing
        case review
        case installing
        case finished
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var fileName = ""
    @Published private(set) var stepText = ""
    @Published private(set) var progress: Double = 0
    @Published private(set) var checks: [Check] = []
    @Published private(set) var plan: Plan?
    /// Why the update cannot be installed (set when a check failed).
    @Published private(set) var blockReason: String?
    @Published private(set) var resultText = ""
    @Published private(set) var resultIsError = false
    /// Files still waiting to be analyzed after the current one.
    @Published private(set) var queuedCount = 0

    var isPresented: Bool { phase != .idle }

    /// A dropped file together with the source it was dropped onto.
    private struct QueuedFile {
        let url: URL
        let root: URL
        let prodKeysPath: String
    }

    private var queue: [QueuedFile] = []
    private let work = DispatchQueue(label: "org.nxnative.updateDrop", qos: .userInitiated)

    static func isCandidate(_ url: URL) -> Bool {
        ["nsp", "nsz"].contains(url.pathExtension.lowercased())
    }

    /// Queues dropped files; non-package files are ignored.
    func handleDrop(_ urls: [URL], root: URL, prodKeysPath: String) {
        let files = urls.filter(Self.isCandidate)
        guard !files.isEmpty else { return }
        queue.append(contentsOf: files.map { QueuedFile(url: $0, root: root, prodKeysPath: prodKeysPath) })
        if phase == .idle {
            analyzeNext()
        } else {
            // The file on screen has already left the queue: everything in it is still waiting.
            queuedCount = queue.count
        }
    }

    /// Closes the current result and moves on to the next queued file.
    func dismissCurrent() {
        guard phase != .analyzing, phase != .installing else { return }
        analyzeNext()
    }

    func cancelAll() {
        guard phase != .analyzing, phase != .installing else { return }
        queue.removeAll()
        analyzeNext()
    }

    // MARK: Analysis

    private func analyzeNext() {
        checks = []
        plan = nil
        blockReason = nil
        resultText = ""
        resultIsError = false
        progress = 0
        guard !queue.isEmpty else {
            phase = .idle
            queuedCount = 0
            return
        }
        let next = queue.removeFirst()
        let file = next.url
        let root = next.root
        let keys = next.prodKeysPath
        queuedCount = queue.count
        fileName = file.lastPathComponent
        stepText = tr("Datei wird geprüft …", "Checking file…")
        phase = .analyzing

        work.async { [weak self] in
            guard let self = self else { return }
            var found: [Check] = []
            let report: (Check) -> Void = { check in
                found.append(check)
                let snapshot = found
                DispatchQueue.main.async { self.checks = snapshot }
            }
            let outcome = Self.analyze(file: file, root: root, prodKeysPath: keys, report: report) { text, value in
                DispatchQueue.main.async {
                    self.stepText = text
                    self.progress = value
                }
            }
            DispatchQueue.main.async {
                switch outcome {
                case .success(let plan): self.plan = plan
                case .failure(let error): self.blockReason = error.text
                }
                self.phase = .review
            }
        }
    }

    static func analyze(file: URL,
                                root: URL,
                                prodKeysPath: String,
                                report: (Check) -> Void,
                                step: (String, Double) -> Void) -> Result<Plan, UpdatePackageInspector.InspectionError> {
        typealias Failure = UpdatePackageInspector.InspectionError
        let fm = FileManager.default

        // 1. Container
        let entries: [PFS0Entry]
        do {
            entries = try UpdatePackageInspector.readPFS0(file)
        } catch let error as Failure {
            report(Check(title: tr("Container", "Container"), detail: error.text, passed: false))
            return .failure(error)
        } catch {
            return .failure(.message(error.localizedDescription))
        }
        report(Check(title: tr("Container vollständig", "Container complete"),
                     detail: tr("\(entries.count) Dateien im NSP", "\(entries.count) files in the NSP"), passed: true))

        // 2. Hashes
        do {
            step(tr("Prüfsummen werden berechnet …", "Computing checksums…"), 0)
            let count = try UpdatePackageInspector.verifyNCAHashes(file, entries: entries) { value in
                step(tr("Prüfsummen werden berechnet …", "Computing checksums…"), value)
            }
            report(Check(title: tr("Prüfsummen korrekt", "Checksums correct"),
                         detail: count > 0
                            ? tr("\(count) NCA-Dateien unbeschädigt", "\(count) NCA files intact")
                            : tr("NSZ: wird beim Auslesen der Metadaten geprüft", "NSZ: checked when the metadata is read"),
                         passed: true))
        } catch let error as Failure {
            report(Check(title: tr("Prüfsummen", "Checksums"), detail: error.text, passed: false))
            return .failure(error)
        } catch {
            return .failure(.message(error.localizedDescription))
        }

        // 3. Content meta: exactly one update
        step(tr("Metadaten werden gelesen …", "Reading metadata…"), 1)
        let contents: [PackageContent]
        do {
            contents = try UpdatePackageInspector.contents(of: [file], prodKeysPath: prodKeysPath).first ?? []
        } catch let error as Failure {
            report(Check(title: tr("Metadaten", "Metadata"), detail: error.text, passed: false))
            return .failure(error)
        } catch {
            return .failure(.message(error.localizedDescription))
        }
        guard contents.count == 1, let update = contents.first else {
            let error = Failure.message(contents.isEmpty
                ? tr("Keine lesbaren Metadaten im Paket", "No readable metadata in the package")
                : tr("Das Paket enthält mehrere Titel – nur einzelne Updates werden übernommen", "The package holds several titles – only single updates are accepted"))
            report(Check(title: tr("Metadaten", "Metadata"), detail: error.text, passed: false))
            return .failure(error)
        }
        guard update.type == "Patch",
              let value = UInt64(update.titleId, radix: 16), value & 0x1FFF == 0x800,
              let baseId = SwitchTitleID.baseID(of: update.titleId) else {
            let kind: String
            switch update.type {
            case "Application": kind = tr("ein Basisspiel", "a base game")
            case "AddOnContent": kind = tr("ein DLC", "a DLC")
            default: kind = update.type
            }
            let error = Failure.message(tr("Das Paket ist \(kind), kein Update", "The package is \(kind), not an update"))
            report(Check(title: tr("Update", "Update"), detail: error.text, passed: false))
            return .failure(error)
        }
        report(Check(title: tr("Ist ein Update", "Is an update"),
                     detail: "\(update.titleId) · \(versionText(update.version))", passed: true))

        // 4. Base game on the drive
        step(tr("Basisspiel wird gesucht …", "Looking for the base game…"), 1)
        let candidates = packageFiles(belongingTo: baseId, under: root, excluding: file)
        let folders = Dictionary(grouping: candidates, by: { $0.url.deletingLastPathComponent().standardizedFileURL })
        var baseFolders: [BaseFolder] = []
        for (folder, group) in folders {
            let files = group.map(\.url)
            let lists: [[PackageContent]]
            do {
                lists = try UpdatePackageInspector.contents(of: files, prodKeysPath: prodKeysPath)
            } catch let error as Failure {
                report(Check(title: tr("Basisspiel", "Base game"), detail: error.text, passed: false))
                return .failure(error)
            } catch {
                return .failure(.message(error.localizedDescription))
            }
            // A package of this game that cannot be read could be a newer update: never decide without it.
            if let bad = group.indices.first(where: { group[$0].knownTitle && lists[$0].isEmpty }) {
                let error = Failure.message(tr("„\(files[bad].lastPathComponent)“ in „\(folder.lastPathComponent)“ kann nicht gelesen werden – bitte zuerst prüfen",
                                               "“\(files[bad].lastPathComponent)” in “\(folder.lastPathComponent)” cannot be read – please check it first"))
                report(Check(title: tr("Basisspiel", "Base game"), detail: error.text, passed: false))
                return .failure(error)
            }
            var baseFile: URL?
            var patches: [(url: URL, version: Int)] = []
            var newest: Int?
            for (index, list) in lists.enumerated() {
                let own = list.filter { SwitchTitleID.baseID(of: $0.titleId) == baseId }
                if own.contains(where: { $0.type == "Application" && $0.titleId == baseId }), baseFile == nil {
                    baseFile = files[index]
                }
                // Every package counts for the newest version, also one holding base game and update together …
                for content in own where content.type == "Patch" && content.titleId == update.titleId {
                    newest = max(newest ?? content.version, content.version)
                }
                // … but only packages holding nothing but this update are replaced.
                if list.count == 1, let only = list.first, only.type == "Patch", only.titleId == update.titleId {
                    patches.append((files[index], only.version))
                }
            }
            guard let baseFile = baseFile else { continue }
            baseFolders.append(BaseFolder(folder: folder,
                                          baseFile: baseFile,
                                          patches: patches,
                                          newestPatch: newest,
                                          isShared: folder == root.standardizedFileURL || folderHoldsOtherTitles(folder, baseId: baseId)))
        }
        guard baseFolders.count == 1, let base = baseFolders.first else {
            let error = Failure.message(baseFolders.isEmpty
                ? tr("Basisspiel \(baseId) ist nicht auf dem Laufwerk", "Base game \(baseId) is not on the drive")
                : tr("Basisspiel \(baseId) liegt in mehreren Ordnern – bitte zuerst aufräumen", "Base game \(baseId) is in several folders – please tidy up first"))
            report(Check(title: tr("Basisspiel", "Base game"), detail: error.text, passed: false))
            return .failure(error)
        }
        // A folder of its own is named after the game; in a folder shared by several games
        // (or the drive's top level) the name comes from the base game's file instead.
        let gameName = base.isShared ? gameName(fromFile: base.baseFile) : base.folder.lastPathComponent
        report(Check(title: tr("Basisspiel vorhanden", "Base game present"), detail: gameName, passed: true))
        if file.deletingLastPathComponent().standardizedFileURL == base.folder {
            let error = Failure.message(tr("Die Datei liegt bereits im Spielordner", "The file is already in the game folder"))
            report(Check(title: tr("Ziel", "Target"), detail: error.text, passed: false))
            return .failure(error)
        }

        // 5. Newer than the updates already there
        let newest = base.newestPatch
        if let newest = newest, update.version <= newest {
            let error = Failure.message(update.version == newest
                ? tr("Dieses Update (\(versionText(newest))) ist bereits vorhanden", "This update (\(versionText(newest))) is already there")
                : tr("Vorhandenes Update \(versionText(newest)) ist neuer als \(versionText(update.version))",
                     "Existing update \(versionText(newest)) is newer than \(versionText(update.version))"))
            report(Check(title: tr("Version", "Version"), detail: error.text, passed: false))
            return .failure(error)
        }
        report(Check(title: tr("Neuer als vorhanden", "Newer than existing"),
                     detail: newest.map { tr("ersetzt \(versionText($0))", "replaces \(versionText($0))") }
                        ?? tr("bisher kein Update vorhanden", "no update yet"),
                     passed: true))

        let ext = file.pathExtension.lowercased()
        let target = base.folder.appendingPathComponent("\(gameName) [\(update.titleId)][v\(update.version)].\(ext)")
        if fm.fileExists(atPath: target.path) {
            let error = Failure.message(tr("Zieldatei existiert bereits: \(target.lastPathComponent)", "Target file already exists: \(target.lastPathComponent)"))
            report(Check(title: tr("Ziel", "Target"), detail: error.text, passed: false))
            return .failure(error)
        }

        let size = Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        return .success(Plan(source: file,
                             gameName: gameName,
                             gameFolder: base.folder,
                             target: target,
                             updateTitleId: update.titleId,
                             newVersion: update.version,
                             replacedUpdates: base.patches.sorted { $0.version < $1.version },
                             sourceOnSameVolume: sameVolume(file, base.folder),
                             sourceSize: size))
    }

    private struct BaseFolder {
        let folder: URL
        /// The package holding the base game (Application).
        let baseFile: URL
        /// Packages holding only this update (replaced on install).
        let patches: [(url: URL, version: Int)]
        /// Newest version of this update in any package of the folder.
        let newestPatch: Int?
        /// The folder also holds other games, or is the drive's top level.
        let isShared: Bool
    }

    /// Package files under `root` (up to 5 folder levels) that may belong to `baseId`: those whose title ID
    /// (file name or ticket) belongs to it (`knownTitle`), and those whose title ID cannot be told without
    /// reading the content meta (e.g. an XCI or NSZ named without its ID).
    private static func packageFiles(belongingTo baseId: String, under root: URL, excluding excluded: URL) -> [(url: URL, knownTitle: Bool)] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: root,
                                             includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                                             options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var result: [(url: URL, knownTitle: Bool)] = []
        let skip = excluded.standardizedFileURL
        for case let url as URL in enumerator {
            if enumerator.level > 5 { enumerator.skipDescendants(); continue }
            let name = url.lastPathComponent
            if name.hasPrefix("._") || url.pathExtension.lowercased() == "app" || name.hasSuffix("_build") {
                enumerator.skipDescendants()
                continue
            }
            guard NXPaths.isPackageFile(url), url.standardizedFileURL != skip,
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true, (values.fileSize ?? 0) > 0 else { continue }
            if let tid = GameMetaDetector.detectTitleId(ofPackageFile: url) {
                if SwitchTitleID.baseID(of: tid) == baseId { result.append((url, true)) }
            } else {
                result.append((url, false))
            }
        }
        return result
    }

    /// True if the folder directly holds packages of another game (by file name or ticket).
    private static func folderHoldsOtherTitles(_ folder: URL, baseId: String) -> Bool {
        let entries = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                                    options: [.skipsHiddenFiles])) ?? []
        return entries.contains { url in
            guard NXPaths.isPackageFile(url), !url.lastPathComponent.hasPrefix("._"),
                  let tid = GameMetaDetector.detectTitleId(ofPackageFile: url) else { return false }
            return SwitchTitleID.baseID(of: tid) != baseId
        }
    }

    /// "Game Name [0100…][v0].nsp" → "Game Name"; a name without tags is used as it is.
    private static func gameName(fromFile url: URL) -> String {
        let stem = url.deletingPathExtension().lastPathComponent
        let name = stem.components(separatedBy: " [").first?.trimmingCharacters(in: .whitespaces) ?? ""
        return name.isEmpty ? stem : name
    }

    private static func sameVolume(_ a: URL, _ b: URL) -> Bool {
        let key = URLResourceKey.volumeIdentifierKey
        guard let va = try? a.resourceValues(forKeys: [key]).volumeIdentifier as? NSObject,
              let vb = try? b.resourceValues(forKeys: [key]).volumeIdentifier as? NSObject else { return false }
        return va.isEqual(vb)
    }

    static func versionText(_ version: Int) -> String {
        "v\(version) (#\(version >> 16))"
    }

    // MARK: Install

    /// Copies (or moves) the update into the game folder and cleans up. `removeSource` moves the dropped
    /// file itself to the Trash afterwards (from the same drive: the file is simply moved and renamed).
    /// `buildIsRunning` is checked right before anything is written: a running build may read the files being replaced.
    func install(removeSource: Bool, buildIsRunning: Bool, onFinished: @escaping () -> Void) {
        guard phase == .review, let plan = plan else { return }
        guard !buildIsRunning else {
            resultText = tr("Während ein Build läuft, wird nichts auf dem Laufwerk verändert. Bitte danach erneut versuchen.",
                            "Nothing on the drive is changed while a build is running. Please try again afterwards.")
            resultIsError = true
            phase = .finished
            return
        }
        phase = .installing
        progress = 0
        stepText = tr("Update wird kopiert …", "Copying update…")

        work.async { [weak self] in
            guard let self = self else { return }
            let result = Self.perform(plan, removeSource: removeSource) { text, value in
                DispatchQueue.main.async {
                    self.stepText = text
                    self.progress = value
                }
            }
            DispatchQueue.main.async {
                switch result {
                case .success(let summary):
                    self.resultText = summary
                    self.resultIsError = false
                case .failure(let error):
                    self.resultText = error.text
                    self.resultIsError = true
                }
                self.phase = .finished
                onFinished()
            }
        }
    }

    private static func perform(_ plan: Plan,
                                removeSource: Bool,
                                step: (String, Double) -> Void) -> Result<String, UpdatePackageInspector.InspectionError> {
        let fm = FileManager.default
        var notes: [String] = []

        if removeSource && plan.sourceOnSameVolume {
            // Same drive: a rename, no copy needed.
            do {
                try fm.moveItem(at: plan.source, to: plan.target)
            } catch {
                return .failure(.message(tr("Verschieben fehlgeschlagen: \(error.localizedDescription)", "Move failed: \(error.localizedDescription)")))
            }
            trashCompanion(of: plan.source)
        } else {
            let free = (try? plan.gameFolder.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity) ?? nil
            if let free = free, Int64(free) < plan.sourceSize + (64 << 20) {
                return .failure(.message(tr("Zu wenig freier Speicher auf dem Laufwerk", "Not enough free space on the drive")))
            }
            let partial = plan.gameFolder.appendingPathComponent(".nxhub-\(UUID().uuidString).partial")
            do {
                let sourceHash = try copy(plan.source, to: partial, total: plan.sourceSize) { value in
                    step(tr("Update wird kopiert …", "Copying update…"), value * 0.8)
                }
                step(tr("Kopie wird überprüft …", "Verifying copy…"), 0.8)
                let copyHash = try hash(partial, total: plan.sourceSize) { value in
                    step(tr("Kopie wird überprüft …", "Verifying copy…"), 0.8 + value * 0.2)
                }
                guard copyHash == sourceHash else {
                    try? fm.removeItem(at: partial)
                    return .failure(.message(tr("Die Kopie weicht vom Original ab – nichts wurde ersetzt", "The copy differs from the original – nothing was replaced")))
                }
                try fm.moveItem(at: partial, to: plan.target)
            } catch let error as UpdatePackageInspector.InspectionError {
                try? fm.removeItem(at: partial)
                return .failure(error)
            } catch {
                try? fm.removeItem(at: partial)
                return .failure(.message(tr("Kopieren fehlgeschlagen: \(error.localizedDescription)", "Copy failed: \(error.localizedDescription)")))
            }
            if removeSource {
                if (try? fm.trashItem(at: plan.source, resultingItemURL: nil)) != nil {
                    trashCompanion(of: plan.source)
                } else {
                    notes.append(tr("Quelldatei konnte nicht in den Papierkorb gelegt werden.", "The source file could not be moved to the Trash."))
                }
            }
        }

        step(tr("Alte Updates werden entfernt …", "Removing old updates…"), 1)
        var trashed = 0
        for old in plan.replacedUpdates {
            if (try? fm.trashItem(at: old.url, resultingItemURL: nil)) != nil {
                trashed += 1
                trashCompanion(of: old.url)
            } else {
                notes.append(tr("\(old.url.lastPathComponent) konnte nicht in den Papierkorb gelegt werden.",
                                "\(old.url.lastPathComponent) could not be moved to the Trash."))
            }
        }

        var summary = tr("\(plan.target.lastPathComponent) liegt jetzt in „\(plan.gameName)“.",
                         "\(plan.target.lastPathComponent) is now in “\(plan.gameName)”.")
        if trashed > 0 {
            summary += " " + tr("\(trashed) ältere Updates in den Papierkorb gelegt.", "\(trashed) older updates moved to the Trash.")
        }
        if !notes.isEmpty { summary += "\n" + notes.joined(separator: "\n") }
        return .success(summary)
    }

    /// Moves the macOS "._name" companion (resource fork on exFAT/FAT drives) of a file to the Trash.
    private static func trashCompanion(of url: URL) {
        let companion = url.deletingLastPathComponent().appendingPathComponent("._" + url.lastPathComponent)
        if FileManager.default.fileExists(atPath: companion.path) {
            try? FileManager.default.trashItem(at: companion, resultingItemURL: nil)
        }
    }

    /// Copies only the file's data (no extended attributes, so no "._" file on exFAT) and returns its SHA-256.
    private static func copy(_ source: URL, to destination: URL, total: Int64, progress: (Double) -> Void) throws -> SHA256.Digest {
        guard FileManager.default.createFile(atPath: destination.path, contents: nil),
              let output = try? FileHandle(forWritingTo: destination),
              let input = try? FileHandle(forReadingFrom: source) else {
            throw UpdatePackageInspector.InspectionError.message(tr("Zieldatei kann nicht angelegt werden", "Cannot create the target file"))
        }
        defer {
            try? input.close()
            try? output.close()
        }
        var hasher = SHA256()
        var done: Int64 = 0
        while let data = try input.read(upToCount: 8 << 20), !data.isEmpty {
            hasher.update(data: data)
            try output.write(contentsOf: data)
            done += Int64(data.count)
            progress(Double(done) / Double(max(total, 1)))
        }
        try output.synchronize()
        guard done == total else {
            throw UpdatePackageInspector.InspectionError.message(tr("Quelldatei unvollständig gelesen", "Source file read incompletely"))
        }
        return hasher.finalize()
    }

    /// SHA-256 of a file, read past the cache so the data really comes from the drive.
    private static func hash(_ url: URL, total: Int64, progress: (Double) -> Void) throws -> SHA256.Digest {
        guard let input = try? FileHandle(forReadingFrom: url) else {
            throw UpdatePackageInspector.InspectionError.message(tr("Kopie kann nicht gelesen werden", "Cannot read the copy"))
        }
        defer { try? input.close() }
        _ = fcntl(input.fileDescriptor, F_NOCACHE, 1)
        var hasher = SHA256()
        var done: Int64 = 0
        while let data = try input.read(upToCount: 8 << 20), !data.isEmpty {
            hasher.update(data: data)
            done += Int64(data.count)
            progress(Double(done) / Double(max(total, 1)))
        }
        return hasher.finalize()
    }
}
