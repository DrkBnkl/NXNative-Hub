import Foundation
import zlib

// MARK: - Community prewarm manifest updater (GitHub -> Application Support/nxnative/<titleId>/pso_manifest.tsv.gz)
//
// Mirrors upstream nxnative PrewarmManifestUpdate (commit 5ffc5907):
// Downloads pso_manifest.tsv.gz from raw.githubusercontent.com/seedds/nxnative/main/dm/games/<titleId>/
// with ETag conditional requests, host-pinned redirects, bounded zlib inflation, strict row validation,
// and atomic writes beside pso_user.tsv.

private final class HubPrewarmManifestDelegate: NSObject, URLSessionTaskDelegate {
    let allowedHost: String
    init(allowedHost: String) { self.allowedHost = allowedHost }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard request.httpMethod == "GET",
              let url = request.url,
              url.scheme == "https",
              url.host == allowedHost else {
            completionHandler(nil)
            return
        }
        completionHandler(URLRequest(url: url))
    }
}

enum PrewarmManifestUpdater {
    enum Result: Equatable {
        case updated(pipelines: Int)
        case upToDate(pipelines: Int)
        case notFound
        case failed(String)
    }

    static let maxCompressedBytes = 32 * 1024 * 1024
    static let maxInflatedBytes = 256 * 1024 * 1024
    private static let host = "raw.githubusercontent.com"
    private static let syncQueue = DispatchQueue(label: "nxnative-hub.prewarm-manifest-sync", qos: .utility)
    private static var inFlight: Set<String> = []
    private static var lastCheckedAt: [String: Date] = [:]
    private static let cooldownInterval: TimeInterval = 15 * 60
    private static let session = URLSession(
        configuration: .ephemeral,
        delegate: HubPrewarmManifestDelegate(allowedHost: host),
        delegateQueue: nil
    )

    /// Silently checks and downloads updated community prewarm manifests for all eligible installed games.
    static func syncAllInBackground(games: [InstalledGame], force: Bool = false) {
        let enabled = UserDefaults.standard.object(forKey: "autoUpdatePrewarmLists") as? Bool ?? true
        guard enabled else { return }

        let targets: [(titleId: String, appPath: String)] = games.compactMap { game in
            guard let tid = normalizedTitleID(game.titleId),
                  isAvailable(titleId: tid, appPath: game.path) else { return nil }
            return (tid, game.path)
        }
        guard !targets.isEmpty else { return }

        syncQueue.async {
            let now = Date()
            var seen: Set<String> = []
            for target in targets where seen.insert(target.titleId).inserted {
                if inFlight.contains(target.titleId) { continue }
                if !force, let last = lastCheckedAt[target.titleId], now.timeIntervalSince(last) < cooldownInterval {
                    continue
                }
                inFlight.insert(target.titleId)
                lastCheckedAt[target.titleId] = now
                update(titleId: target.titleId) { _ in
                    syncQueue.async {
                        inFlight.remove(target.titleId)
                    }
                }
            }
        }
    }

    private static func etagKey(for titleId: String) -> String { "prewarm.manifest.\(titleId.uppercased()).etag" }
    private static func rowsKey(for titleId: String) -> String { "prewarm.manifest.\(titleId.uppercased()).rows" }

    static func normalizedTitleID(_ titleId: String) -> String? {
        let upper = titleId.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard upper.wholeMatch(of: #/[0-9A-F]{16}/#) != nil else { return nil }
        return upper
    }

    static func sourceURL(for titleId: String) -> URL? {
        guard let tid = normalizedTitleID(titleId) else { return nil }
        return URL(string: "https://\(host)/seedds/nxnative/main/dm/games/\(tid)/pso_manifest.tsv.gz")
    }

    static func destinationFile(for titleId: String) -> URL? {
        guard let tid = normalizedTitleID(titleId) else { return nil }
        return URL(fileURLWithPath: NXPaths.gameConfigDirectory(titleId: tid))
            .appendingPathComponent("pso_manifest.tsv.gz")
    }

    /// True for single-program NVN apps (matching upstream PrewarmManifestUpdate.available).
    static func isAvailable(titleId: String, appPath: String?) -> Bool {
        guard normalizedTitleID(titleId) != nil, let appPath, !appPath.isEmpty else { return false }
        let fm = FileManager.default
        let res = URL(fileURLWithPath: appPath).appendingPathComponent("Contents/Resources")
        if fm.fileExists(atPath: res.appendingPathComponent("dm/programs.txt").path) { return false }
        if fm.fileExists(atPath: res.appendingPathComponent("dm/c1_full.tsv").path) { return true }

        let mslDirs = [
            res.appendingPathComponent("msl").path,
            URL(fileURLWithPath: appPath)
                .appendingPathComponent("Contents/PlugIns/ShaderLibraries.bundle/Contents/Resources/msl").path
        ]
        for dir in mslDirs {
            if let items = try? fm.contentsOfDirectory(atPath: dir),
               items.contains(where: { $0.hasPrefix("b-") }) {
                return true
            }
        }
        return false
    }

    static func installedSummary(titleId: String, defaults: UserDefaults = .standard) -> String? {
        guard let tid = normalizedTitleID(titleId),
              let file = destinationFile(for: tid),
              FileManager.default.fileExists(atPath: file.path) else { return nil }
        let count = defaults.integer(forKey: rowsKey(for: tid))
        if count > 0 {
            return tr(
                "Heruntergeladene Liste aktiv (\(count.formatted()) Pipelines).",
                "Downloaded list active (\(count.formatted()) pipelines)."
            )
        }
        return tr("Heruntergeladene Prewarm-Liste aktiv.", "Downloaded prewarm list active.")
    }

    /// Inflate a single- or multi-member gzip stream with a strict upper bound on uncompressed bytes.
    static func gunzip(_ data: Data, maxBytes: Int = maxInflatedBytes) -> Data? {
        guard data.count >= 2,
              data[data.startIndex] == 0x1f,
              data[data.index(after: data.startIndex)] == 0x8b,
              data.count <= Int(UInt32.max) else { return nil }
        return data.withUnsafeBytes { raw -> Data? in
            guard let base = raw.bindMemory(to: Bytef.self).baseAddress else { return nil }
            var zs = z_stream()
            guard inflateInit2_(&zs, 15 + 32, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
            defer { inflateEnd(&zs) }
            zs.next_in = UnsafeMutablePointer(mutating: base)
            zs.avail_in = uInt(raw.count)
            var out = Data()
            out.reserveCapacity(min(maxBytes, data.count < (1 << 22) ? data.count * 4 : (1 << 24)))
            var chunk = [UInt8](repeating: 0, count: 65536)
            while true {
                let rc: Int32 = chunk.withUnsafeMutableBytes { dst in
                    zs.next_out = dst.bindMemory(to: Bytef.self).baseAddress
                    zs.avail_out = uInt(dst.count)
                    return inflate(&zs, Z_NO_FLUSH)
                }
                let have = chunk.count - Int(zs.avail_out)
                if have > 0 {
                    if out.count + have > maxBytes { return nil }
                    out.append(contentsOf: chunk[0..<have])
                }
                if rc == Z_STREAM_END {
                    if zs.avail_in == 0 { return out }
                    guard zs.avail_in >= 2, zs.next_in[0] == 0x1f, zs.next_in[1] == 0x8b,
                          inflateReset(&zs) == Z_OK else { return nil }
                    continue
                }
                if rc != Z_OK { return nil }
            }
        }
    }

    private static func isHex(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66)
    }

    private static func isHexRun(_ s: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int) -> Bool {
        guard end > start, ((end - start) & 1) == 0, end - start <= 4096 else { return false }
        for i in start..<end where !isHex(s[i]) { return false }
        return true
    }

    private static func isKey16(_ s: UnsafeBufferPointer<UInt8>, _ start: Int) -> Bool {
        guard start + 16 <= s.count else { return false }
        for i in start..<(start + 16) where !isHex(s[i]) { return false }
        return true
    }

    private static func isLib(_ s: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int, allowSuffix: Bool) -> Bool {
        let len = end - start
        guard len >= 18, isKey16(s, start), s[start + 16] == 0x5f, s[start + 17] == 0x62 else { return false }
        if len == 18 { return true }
        guard allowSuffix, len <= 24 else { return false }
        for i in (start + 18)..<end {
            let b = s[i]
            if !((b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x7a)) { return false }
        }
        return true
    }

    /// Validate a downloaded gzipped manifest without allocating a full-file Swift String.
    static func validate(_ gzData: Data, maxCompressed: Int = maxCompressedBytes, maxInflated: Int = maxInflatedBytes) -> Int? {
        guard (1...maxCompressed).contains(gzData.count), let raw = gunzip(gzData, maxBytes: maxInflated) else { return nil }
        return raw.withUnsafeBytes { buf -> Int? in
            let s = buf.bindMemory(to: UInt8.self)
            var pipelines = 0
            var pos = 0
            while pos < s.count {
                var end = pos
                while end < s.count && s[end] != 0x0a { end += 1 }
                let len = end - pos
                if len > 0 {
                    let b0 = s[pos]
                    if b0 == 0x23 {
                        guard String(bytes: s[pos..<end], encoding: .utf8) != nil else { return nil }
                    } else {
                        guard len >= 3, s[pos + 1] == 0x09 else { return nil }
                        switch b0 {
                        case 0x52: // R<TAB><hex>
                            guard isHexRun(s, pos + 2, end) else { return nil }
                            pipelines += 1
                        case 0x43: // C<TAB><key>_b
                            guard isLib(s, pos + 2, end, allowSuffix: false) else { return nil }
                            pipelines += 1
                        case 0x4d: // M<TAB>(-|<key>_b)<TAB><hex>
                            var tab = pos + 2
                            while tab < end && s[tab] != 0x09 { tab += 1 }
                            guard tab < end else { return nil }
                            let validTask = (tab == pos + 3 && s[pos + 2] == 0x2d) || isLib(s, pos + 2, tab, allowSuffix: false)
                            guard validTask, isHexRun(s, tab + 1, end) else { return nil }
                            pipelines += 1
                        case 0x53: // legacy S<TAB><key>_b[suffix]<TAB>[0-7]
                            guard len >= 5, s[end - 2] == 0x09, s[end - 1] >= 0x30, s[end - 1] <= 0x37,
                                  isLib(s, pos + 2, end - 2, allowSuffix: true) else { return nil }
                        case 0x47: // G<TAB><16hex><TAB><16hex>
                            guard len == 35, s[pos + 18] == 0x09, isKey16(s, pos + 2), isKey16(s, pos + 19) else { return nil }
                        default:
                            return nil
                        }
                    }
                }
                pos = end < s.count ? end + 1 : s.count
            }
            return pipelines
        }
    }

    static func update(titleId: String, defaults: UserDefaults = .standard, completion: @escaping (Result) -> Void) {
        guard let tid = normalizedTitleID(titleId),
              let url = sourceURL(for: tid),
              let destination = destinationFile(for: tid) else {
            DispatchQueue.main.async {
                completion(.failed(tr("Prewarm-Listen-Pfad nicht verfügbar.", "Prewarm list location is unavailable.")))
            }
            return
        }

        let eKey = etagKey(for: tid)
        let rKey = rowsKey(for: tid)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = "GET"
        if FileManager.default.fileExists(atPath: destination.path),
           let etag = defaults.string(forKey: eKey), !etag.isEmpty {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }

        session.dataTask(with: request) { data, response, error in
            let result: Result
            if let error {
                result = .failed(error.localizedDescription)
            } else if let http = response as? HTTPURLResponse {
                switch http.statusCode {
                case 304:
                    result = .upToDate(pipelines: defaults.integer(forKey: rKey))
                case 404:
                    result = .notFound
                case 200:
                    if let data, let count = validate(data) {
                        do {
                            try FileManager.default.createDirectory(
                                at: destination.deletingLastPathComponent(),
                                withIntermediateDirectories: true
                            )
                            try data.write(to: destination, options: .atomic)
                            if let etag = http.value(forHTTPHeaderField: "ETag"), !etag.isEmpty {
                                defaults.set(etag, forKey: eKey)
                            } else {
                                defaults.removeObject(forKey: eKey)
                            }
                            defaults.set(count, forKey: rKey)
                            result = .updated(pipelines: count)
                        } catch {
                            result = .failed(tr("Speichern fehlgeschlagen: \(error.localizedDescription)",
                                                "Could not save prewarm list: \(error.localizedDescription)"))
                        }
                    } else {
                        result = .failed(tr("Heruntergeladene Datei ist keine gültige Prewarm-Liste.",
                                            "Downloaded file is not a valid prewarm list."))
                    }
                default:
                    result = .failed("HTTP \(http.statusCode)")
                }
            } else {
                result = .failed(tr("Unerwartete Server-Antwort.", "Unexpected server response."))
            }
            DispatchQueue.main.async { completion(result) }
        }.resume()
    }
}
