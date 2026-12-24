import CryptoKit
import Foundation

/// Ported from CodexBar's CostUsageScanner+CacheHelpers, trimmed to the Claude
/// per-file cache (codex cost-cache builders, fingerprints, truncated-prefix
/// and trace helpers were dropped with the Codex trim).
extension CostUsageScanner {
    static func tailDigest(fileURL: URL, endOffset: Int64) -> UInt64? {
        let length = Int(min(endOffset, 4096))
        guard length > 0, let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: UInt64(endOffset) - UInt64(length))) != nil,
              let tail = try? handle.read(upToCount: length), tail.count == length
        else { return nil }
        return SHA256.hash(data: tail).prefix(8).reduce(0) { $0 << 8 | UInt64($1) }
    }

    // MARK: - Cache window helpers

    static func pruneDays(cache: inout CostUsageCache, sinceKey: String, untilKey: String) {
        for key in cache.days.keys where !CostUsageDayRange.isInRange(dayKey: key, since: sinceKey, until: untilKey) {
            cache.days.removeValue(forKey: key)
        }
    }

    enum CacheWindow {
        case unchanged
        case movedForward
        case needsFullScan
    }

    static func cacheWindow(range: CostUsageDayRange, cache: CostUsageCache) -> CacheWindow {
        guard let cachedSince = cache.scanSinceKey,
              let cachedUntil = cache.scanUntilKey
        else {
            let isEmpty = cache.lastScanUnixMs == 0 && cache.files.isEmpty && cache.days.isEmpty
            return isEmpty ? .unchanged : .needsFullScan
        }
        let overlaps = range.scanSinceKey <= cachedUntil
        if !overlaps || range.scanSinceKey < cachedSince || range.scanUntilKey < cachedUntil { return .needsFullScan }
        return range.scanSinceKey == cachedSince && range.scanUntilKey == cachedUntil ? .unchanged : .movedForward
    }

    static func reusableEntry(
        _ entry: CostUsageFileUsage?,
        fileIdentifier: UInt64?,
        window: CacheWindow) -> CostUsageFileUsage?
    {
        guard let entry, entry.fileIdentifier == nil || entry.fileIdentifier == fileIdentifier else { return nil }
        switch window {
        case .unchanged: return entry
        case .movedForward: return entry.validForLaterWindows == true ? entry : nil
        case .needsFullScan: return nil
        }
    }

    static func sortedModelBreakdowns(_ breakdowns: [CostUsageDailyReport.ModelBreakdown])
        -> [CostUsageDailyReport.ModelBreakdown]
    {
        breakdowns.sorted { lhs, rhs in
            let lhsCost = lhs.costUSD ?? -1
            let rhsCost = rhs.costUSD ?? -1
            if lhsCost != rhsCost {
                return lhsCost > rhsCost
            }

            let lhsTokens = lhs.totalTokens ?? -1
            let rhsTokens = rhs.totalTokens ?? -1
            if lhsTokens != rhsTokens {
                return lhsTokens > rhsTokens
            }

            return lhs.modelName > rhs.modelName
        }
    }

    static func parseDayKey(_ key: String) -> Date? {
        let parts = key.split(separator: "-")
        guard parts.count == 3 else { return nil }
        guard
            let year = Int(parts[0]),
            let month = Int(parts[1]),
            let day = Int(parts[2])
        else { return nil }

        var comps = DateComponents()
        comps.calendar = Calendar.current
        comps.timeZone = TimeZone.current
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = 12
        return comps.date
    }
}

extension Data {
    func containsAscii(_ needle: String) -> Bool {
        guard let n = needle.data(using: .utf8) else { return false }
        return self.range(of: n) != nil
    }
}

extension [Int] {
    subscript(safe index: Int) -> Int? {
        if index < 0 { return nil }
        if index >= self.count { return nil }
        return self[index]
    }
}

extension [UInt8] {
    subscript(safe index: Int) -> UInt8? {
        if index < 0 { return nil }
        if index >= self.count { return nil }
        return self[index]
    }
}
