import Foundation

/// Server-provided rate limit data
struct RateLimit: Equatable {
    let fiveHourPct: Double?
    let sevenDayPct: Double?
    let fiveHourResetsAt: Date?
    let sevenDayResetsAt: Date?
    let updatedAt: Date  // provider event time, falling back to file modification time

    /// The short window normally leads. When the provider temporarily omits
    /// it, the weekly window becomes the only meaningful headline value.
    var headlinePct: Double? { fiveHourPct ?? sevenDayPct }
    var isWeeklyOnly: Bool { fiveHourPct == nil && sevenDayPct != nil }
    var hasPositiveUsage: Bool { (fiveHourPct ?? 0) > 0 || (sevenDayPct ?? 0) > 0 }
}

enum ClaudeRateStatus: Equatable {
    case available
    case waitingForSessionData
    case rateLimitsUnavailable
}

/// Shared: normalizes Unix timestamps that may be seconds or milliseconds.
func normalizeTimestamp(_ value: Double) -> Date {
    value > 1_000_000_000_000
        ? Date(timeIntervalSince1970: value / 1000)
        : Date(timeIntervalSince1970: value)
}

// MARK: - Claude subscription limits (from Code statusline or Desktop history)

enum ClaudeRateReader {
    private static var defaultFilePath: URL { AppPaths.claudeRateFile }
    private static var defaultCachePath: URL { AppPaths.claudeRateCacheFile() }
    private static var defaultDesktopPath: URL { AppPaths.claudeDesktopUsageHistoryFile }

    static func read() -> RateLimit? {
        inspect().rate
    }

    static func status() -> ClaudeRateStatus {
        inspect().status
    }

    static func inspect(
        filePath: URL = defaultFilePath,
        cachePath: URL = defaultCachePath,
        desktopHistoryPath: URL = defaultDesktopPath,
        now: Date = Date()
    ) -> (rate: RateLimit?, status: ClaudeRateStatus) {
        let code = inspectCode(filePath: filePath, cachePath: cachePath, now: now)
        guard let desktop = ClaudeDesktopRateReader.read(historyPath: desktopHistoryPath, now: now),
              code.rate.map({ desktop.updatedAt > $0.updatedAt }) ?? true else {
            return code
        }
        return (desktop, .available)
    }

    private static func inspectCode(
        filePath: URL,
        cachePath: URL,
        now: Date
    ) -> (rate: RateLimit?, status: ClaudeRateStatus) {
        guard FileManager.default.fileExists(atPath: filePath.path) else {
            return cachedResult(cachePath: cachePath, now: now) ?? (nil, .waitingForSessionData)
        }

        // Check freshness — ignore data older than 6 hours
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: filePath.path),
              let modDate = attrs[.modificationDate] as? Date,
              now.timeIntervalSince(modDate) < 6 * 3600
        else {
            return cachedResult(cachePath: cachePath, now: now) ?? (nil, .waitingForSessionData)
        }

        guard let data = try? Data(contentsOf: filePath),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return cachedResult(cachePath: cachePath, now: now) ?? (nil, .waitingForSessionData)
        }

        let rl = json["rate_limits"] as? [String: Any]
        let fiveHour = rl?["five_hour"] as? [String: Any]
        let sevenDayInfo = rl?["seven_day"] as? [String: Any]
        let pct = validPercentage(fiveHour?["used_percentage"])
        let sevenDay = validPercentage(sevenDayInfo?["used_percentage"])
        guard pct != nil || sevenDay != nil else {
            if let cached = cachedResult(cachePath: cachePath, now: now) {
                return cached
            }
            return (nil, .rateLimitsUnavailable)
        }

        var fiveHourResetsAt: Date? = nil
        if let ts = fiveHour?["resets_at"] as? Double, ts.isFinite {
            fiveHourResetsAt = normalizeTimestamp(ts)
        }
        var sevenDayResetsAt: Date? = nil
        if let ts = sevenDayInfo?["resets_at"] as? Double, ts.isFinite {
            sevenDayResetsAt = normalizeTimestamp(ts)
        }

        let rate = RateLimit(
            fiveHourPct: pct,
            sevenDayPct: sevenDay,
            fiveHourResetsAt: fiveHourResetsAt,
            sevenDayResetsAt: sevenDayResetsAt,
            updatedAt: modDate
        )
        writeCache(rate, to: cachePath)
        guard let active = activeCodeWindows(rate, now: now) else {
            return (nil, .waitingForSessionData)
        }
        return (active, .available)
    }

    private static func cachedResult(cachePath: URL, now: Date) -> (rate: RateLimit, status: ClaudeRateStatus)? {
        guard let cached = readCache(from: cachePath),
              let active = activeCodeWindows(cached, now: now) else {
            return nil
        }
        return (active, .available)
    }

    private static func activeCodeWindows(_ rate: RateLimit, now: Date) -> RateLimit? {
        let age = now.timeIntervalSince(rate.updatedAt)
        guard age >= 0, age < 6 * 3600 else { return nil }
        let fiveHourActive = rate.fiveHourResetsAt.map { now < $0 } ?? (age < 5 * 3600)
        let sevenDayActive = rate.sevenDayResetsAt.map { now < $0 } ?? true
        let fiveHour = rate.fiveHourPct.flatMap { pct in
            fiveHourActive ? pct : nil
        }
        let sevenDay = rate.sevenDayPct.flatMap { pct in
            sevenDayActive ? pct : nil
        }
        guard fiveHour != nil || sevenDay != nil else { return nil }
        return RateLimit(
            fiveHourPct: fiveHour,
            sevenDayPct: sevenDay,
            fiveHourResetsAt: fiveHour == nil ? nil : rate.fiveHourResetsAt,
            sevenDayResetsAt: sevenDay == nil ? nil : rate.sevenDayResetsAt,
            updatedAt: rate.updatedAt
        )
    }

    private static func validPercentage(_ raw: Any?) -> Double? {
        guard let pct = raw as? Double, pct.isFinite, (0...100).contains(pct) else { return nil }
        return pct
    }

    private static func readCache(from path: URL) -> RateLimit? {
        guard let data = try? Data(contentsOf: path),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let updatedAtRaw = json["updatedAt"] as? Double
        else { return nil }

        let fiveHourPct = validPercentage(json["fiveHourPct"])
        let sevenDayPct = validPercentage(json["sevenDayPct"])
        guard fiveHourPct != nil || sevenDayPct != nil else { return nil }
        let fiveHourResetsAtRaw = json["fiveHourResetsAt"] as? Double
        let sevenDayResetsAtRaw = json["sevenDayResetsAt"] as? Double

        return RateLimit(
            fiveHourPct: fiveHourPct,
            sevenDayPct: sevenDayPct,
            fiveHourResetsAt: fiveHourResetsAtRaw.map(normalizeTimestamp),
            sevenDayResetsAt: sevenDayResetsAtRaw.map(normalizeTimestamp),
            updatedAt: normalizeTimestamp(updatedAtRaw)
        )
    }

    private static func writeCache(_ rate: RateLimit, to path: URL) {
        var json: [String: Any] = ["updatedAt": rate.updatedAt.timeIntervalSince1970]
        if let fiveHourPct = rate.fiveHourPct {
            json["fiveHourPct"] = fiveHourPct
        }
        if let sevenDayPct = rate.sevenDayPct {
            json["sevenDayPct"] = sevenDayPct
        }
        if let resetsAt = rate.fiveHourResetsAt?.timeIntervalSince1970 {
            json["fiveHourResetsAt"] = resetsAt
        }
        if let resetsAt = rate.sevenDayResetsAt?.timeIntervalSince1970 {
            json["sevenDayResetsAt"] = resetsAt
        }
        guard let data = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]) else { return }
        try? FileManager.default.createDirectory(
            at: path.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: nil
        )
        try? data.write(to: path, options: .atomic)
    }
}

enum ClaudeDesktopRateReader {
    /// Desktop records server usage snapshots without reset times or token counts.
    /// The sample timestamp, rather than the file mtime, determines freshness.
    private static let maxSnapshotAge: TimeInterval = 30 * 60

    static func read(historyPath: URL, now: Date = Date()) -> RateLimit? {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: historyPath.path))?[.size] as? NSNumber,
              size.intValue <= 8 * 1024 * 1024,
              let data = try? Data(contentsOf: historyPath),
              let history = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              history["version"] as? Int == 2,
              let samples = history["samples"] as? [[String: Any]] else { return nil }

        var latest: RateLimit?
        for sample in samples {
            guard let milliseconds = sample["t"] as? Double, milliseconds.isFinite,
                  milliseconds > 0,
                  let usage = sample["u"] as? [String: Any] else { continue }
            let timestamp = Date(timeIntervalSince1970: milliseconds / 1000)
            let age = now.timeIntervalSince(timestamp)
            guard age >= 0, age < maxSnapshotAge else { continue }
            func percentage(_ key: String) -> Double? {
                guard let value = usage[key] as? Double,
                      value.isFinite, (0...100).contains(value) else { return nil }
                return value
            }
            let fiveHour = percentage("fh")
            let sevenDay = percentage("sd")
            guard fiveHour != nil || sevenDay != nil else { continue }
            let rate = RateLimit(
                fiveHourPct: fiveHour,
                sevenDayPct: sevenDay,
                fiveHourResetsAt: nil,
                sevenDayResetsAt: nil,
                updatedAt: timestamp
            )
            if latest.map({ timestamp > $0.updatedAt }) ?? true { latest = rate }
        }
        return latest
    }
}

// MARK: - Codex rate limits (from session JSONL)

enum CodexRateReader {
    private struct CachedFile {
        let mod: Date
        let size: UInt64
        let fileID: UInt64?
        let rate: RateLimit?
    }

    private static let cacheLock = NSLock()
    private static var cachedSessionsDir: String?
    private static var candidates: [URL] = []
    private static var fileCache: [String: CachedFile] = [:]
    private static var lastFullScanAt: Date?
    private static let fullScanInterval: TimeInterval = 60
    private static let maxCandidates = 16
    private static let maxScanBytes: UInt64 = 64 * 1024 * 1024
    // `resets_at` is authoritative when present. These ages are only fallbacks
    // for older payloads that omit a reset timestamp.
    private static let fiveHourFallbackMaxAge: TimeInterval = 6 * 3600
    private static let sevenDayFallbackMaxAge: TimeInterval = 7 * 86400
    private static let isoFull: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoBasic = ISO8601DateFormatter()

    static func read() -> RateLimit? {
        read(sessionsDir: AppPaths.codexSessionsDir)
    }

    static func read(sessionsDir: URL, now: Date = Date()) -> RateLimit? {
        // Rate polling runs on a background queue; serialize the small cache so
        // changing roots cannot mix snapshots from different installations.
        cacheLock.lock()
        defer { cacheLock.unlock() }
        let key = sessionsDir.standardizedFileURL.path
        if key != cachedSessionsDir {
            cachedSessionsDir = key
            candidates = []
            fileCache = [:]
            lastFullScanAt = nil
        }
        guard FileManager.default.fileExists(atPath: sessionsDir.path) else {
            candidates = []
            fileCache = [:]
            lastFullScanAt = nil
            return nil
        }
        if lastFullScanAt.map({ now.timeIntervalSince($0) >= fullScanInterval || now < $0 }) ?? true {
            candidates = recentRollouts(in: sessionsDir)
            let paths = Set(candidates.map(\.path))
            fileCache = fileCache.filter { paths.contains($0.key) }
            lastFullScanAt = now
        }

        var best: RateLimit?
        for url in candidates {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let mod = attrs[.modificationDate] as? Date,
                  let size = attrs[.size] as? NSNumber else { continue }
            let fileID = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value
            let cached = fileCache[url.path]
            let rate: RateLimit?
            if let cached, cached.mod == mod, cached.size == size.uint64Value, cached.fileID == fileID {
                rate = cached.rate
            } else {
                rate = readLatestRate(from: url, size: size.uint64Value, fallbackDate: mod)
                fileCache[url.path] = CachedFile(mod: mod, size: size.uint64Value, fileID: fileID, rate: rate)
            }
            guard let cachedRate = rate,
                  let rate = activeWindows(from: cachedRate, at: now) else { continue }
            if best == nil || rate.updatedAt > best!.updatedAt { best = rate }
        }
        return best
    }

    /// Keep each server window until its own reset. Previously the complete
    /// snapshot was discarded six hours after the event, which also erased a
    /// still-valid seven-day window after a Mac slept overnight.
    private static func activeWindows(from rate: RateLimit, at now: Date) -> RateLimit? {
        let age = now.timeIntervalSince(rate.updatedAt)
        guard age >= 0 else { return nil }

        func isActive(_ percentage: Double?, resetsAt: Date?, fallbackMaxAge: TimeInterval) -> Bool {
            guard percentage != nil else { return false }
            if let resetsAt { return now < resetsAt }
            return age < fallbackMaxAge
        }

        let keepFiveHour = isActive(
            rate.fiveHourPct,
            resetsAt: rate.fiveHourResetsAt,
            fallbackMaxAge: fiveHourFallbackMaxAge
        )
        let keepSevenDay = isActive(
            rate.sevenDayPct,
            resetsAt: rate.sevenDayResetsAt,
            fallbackMaxAge: sevenDayFallbackMaxAge
        )
        guard keepFiveHour || keepSevenDay else { return nil }

        return RateLimit(
            fiveHourPct: keepFiveHour ? rate.fiveHourPct : nil,
            sevenDayPct: keepSevenDay ? rate.sevenDayPct : nil,
            fiveHourResetsAt: keepFiveHour ? rate.fiveHourResetsAt : nil,
            sevenDayResetsAt: keepSevenDay ? rate.sevenDayResetsAt : nil,
            updatedAt: rate.updatedAt
        )
    }

    private static func readLatestRate(from url: URL, size: UInt64, fallbackDate: Date) -> RateLimit? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        // Scan backwards in bounded chunks: a large tool response can push the
        // last rate event well beyond the old 100KB tail. Keep split UTF-8/JSON
        // bytes until the complete line is available.
        var offset = size
        let lowerBound = size > maxScanBytes ? size - maxScanBytes : 0
        var pending = Data()
        while offset > lowerBound {
            let count = Int(min(64 * 1024, offset - lowerBound))
            offset -= UInt64(count)
            do {
                try handle.seek(toOffset: offset)
                guard let chunk = try handle.read(upToCount: count), chunk.count == count else { return nil }
                pending.insert(contentsOf: chunk, at: pending.startIndex)
            } catch { return nil }
            while let newline = pending.lastIndex(of: 0x0A) {
                let line = pending[pending.index(after: newline)...]
                if let rate = parseRateLine(Data(line), fallbackDate: fallbackDate) { return rate }
                pending.removeSubrange(newline...)
            }
        }
        return lowerBound == 0 ? parseRateLine(pending, fallbackDate: fallbackDate) : nil
    }

    private static func parseRateLine(_ data: Data, fallbackDate: Date) -> RateLimit? {
        guard let text = String(data: data, encoding: .utf8),
              text.contains("rate_limits"), text.contains("used_percent"),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let payload = json["payload"] as? [String: Any]
        guard let rl = (json["rate_limits"] ?? payload?["rate_limits"]) as? [String: Any],
              (rl["limit_id"] as? String ?? "codex") == "codex" else { return nil }

        var fiveHour: (Double, Date?)?
        var sevenDay: (Double, Date?)?
        for (name, defaultMinutes) in [("primary", 300), ("secondary", 10_080)] {
            guard let raw = rl[name] as? [String: Any],
                  let pct = raw["used_percent"] as? Double,
                  pct.isFinite, (0...100).contains(pct) else { continue }
            let minutes = (raw["window_minutes"] as? NSNumber)?.intValue ?? defaultMinutes
            let reset = (raw["resets_at"] as? Double).flatMap { $0.isFinite ? normalizeTimestamp($0) : nil }
            if minutes == 300 { fiveHour = (pct, reset) }
            if minutes == 10_080 { sevenDay = (pct, reset) }
        }
        guard fiveHour != nil || sevenDay != nil else { return nil }
        let timestamp = (json["timestamp"] as? String).flatMap { isoFull.date(from: $0) ?? isoBasic.date(from: $0) }
        return RateLimit(fiveHourPct: fiveHour?.0, sevenDayPct: sevenDay?.0,
                         fiveHourResetsAt: fiveHour?.1, sevenDayResetsAt: sevenDay?.1,
                         updatedAt: timestamp ?? fallbackDate)
    }

    private static func recentRollouts(in dir: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var files: [(URL, Date)] = []
        while let url = enumerator.nextObject() as? URL {
            guard url.lastPathComponent.hasPrefix("rollout-"), url.pathExtension == "jsonl",
                  let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            else { continue }
            files.append((url, mod))
        }
        return files.sorted {
            $0.1 == $1.1 ? $0.0.path < $1.0.path : $0.1 > $1.1
        }.prefix(maxCandidates).map { $0.0 }
    }
}
