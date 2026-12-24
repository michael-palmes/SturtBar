import Foundation

/// Codex session-log cost scanning. A deliberately small reimplementation of the
/// CodexBar Codex scanner: it reads `~/.codex/sessions` + `archived_sessions`
/// JSONL, sums each `token_count` event's per-turn delta, and prices it with the
/// built-in Codex table. The CodexBar original's fork-baseline inheritance,
/// divergent-totals reconciliation, byte-level fast parser, and SQLite priority
/// map are all intentionally dropped — SturtBar reads no priority metadata and
/// prices every turn at standard rates.
///
/// Per-turn delta: each `token_count` event carries a self-contained
/// `last_token_usage` (the tokens for that turn), so the deltas simply sum.
/// Logs that only emit cumulative `total_token_usage` fall back to total-deltas
/// tracked within the file.
extension CostUsageScanner {
    // MARK: - Roots

    private static func defaultCodexSessionsRoots(options: Options) -> [URL] {
        if let override = options.codexSessionsRoots { return override }

        let home: URL = if let env = ProcessInfo.processInfo.environment["CODEX_HOME"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !env.isEmpty
        {
            URL(fileURLWithPath: env)
        } else {
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".codex", isDirectory: true)
        }

        return [
            home.appendingPathComponent("sessions", isDirectory: true),
            home.appendingPathComponent("archived_sessions", isDirectory: true),
        ]
    }

    // MARK: - Per-file parse

    /// Day/model aggregate slots: turns at or under the long-context threshold, then turns over it.
    private enum CodexSlot {
        static let count = 6
        static let longContextOffset = 3
    }

    /// Parses one Codex session file into a `dayKey -> model -> [input, cached, output,
    /// lcInput, lcCached, lcOutput]` aggregate, summing each turn's token delta into the standard
    /// or long-context slots by that turn's own input. Out-of-range days are skipped.
    static func parseCodexFile(
        fileURL: URL,
        range: CostUsageDayRange,
        checkCancellation: CancellationCheck? = nil) throws
        -> (days: [String: [String: [Int]]], validForLaterWindows: Bool)
    {
        func totals(_ value: Any?) -> (input: Int, cached: Int, output: Int)? {
            guard let dict = value as? [String: Any] else { return nil }
            return (
                input: CostUsageMath.tokenCount(dict["input_tokens"]),
                cached: max(
                    CostUsageMath.tokenCount(dict["cached_input_tokens"]),
                    CostUsageMath.tokenCount(dict["cache_read_input_tokens"])),
                output: CostUsageMath.tokenCount(dict["output_tokens"]))
        }

        var days: [String: [String: [Int]]] = [:]
        var validForLaterWindows = true
        var currentModel: String?
        var previousTotal: (input: Int, cached: Int, output: Int)?

        func add(dayKey: String, model: String, input: Int, cached: Int, output: Int) {
            guard dayKey >= range.scanSinceKey else { return }
            guard dayKey <= range.scanUntilKey else {
                validForLaterWindows = false
                return
            }
            let normModel = CostUsagePricing.normalizeCodexModel(model)
            var dayModels = days[dayKey] ?? [:]
            var packed = dayModels[normModel] ?? Array(repeating: 0, count: CodexSlot.count)
            let base = input > CostUsagePricing.codexLongContextThresholdTokens ? CodexSlot.longContextOffset : 0
            packed[base] = CostUsageMath.add(packed[safe: base] ?? 0, input)
            packed[base + 1] = CostUsageMath.add(packed[safe: base + 1] ?? 0, cached)
            packed[base + 2] = CostUsageMath.add(packed[safe: base + 2] ?? 0, output)
            dayModels[normModel] = packed
            days[dayKey] = dayModels
        }

        let maxLineBytes = 512 * 1024

        do {
            _ = try CostUsageJsonl.scan(
                fileURL: fileURL,
                maxLineBytes: maxLineBytes,
                prefixBytes: maxLineBytes,
                checkCancellation: checkCancellation,
                onLine: { line in
                    guard !line.bytes.isEmpty, !line.wasTruncated else { return }
                    // Cheap prefilter: only `turn_context` (model) and `token_count` lines matter.
                    let isTurnContext = line.bytes.containsAscii(#""turn_context""#)
                    let isTokenCount = line.bytes.containsAscii(#""token_count""#)
                    guard isTurnContext || isTokenCount else { return }

                    autoreleasepool {
                        guard
                            let obj = (try? JSONSerialization.jsonObject(with: line.bytes)) as? [String: Any],
                            let type = obj["type"] as? String
                        else { return }

                        if type == "turn_context" {
                            let payload = (obj["payload"] as? [String: Any]) ?? obj
                            if let model = (payload["model"] as? String) ?? (payload["model_name"] as? String),
                               !model.isEmpty
                            {
                                currentModel = model
                            }
                            return
                        }

                        guard
                            type == "event_msg",
                            let payload = obj["payload"] as? [String: Any],
                            payload["type"] as? String == "token_count",
                            let info = payload["info"] as? [String: Any],
                            let timestamp = obj["timestamp"] as? String,
                            let dayKey = Self.dayKeyFromTimestamp(timestamp) ?? Self.dayKeyFromParsedISO(timestamp)
                        else { return }

                        let recordModel = (info["model"] as? String)
                            ?? (info["model_name"] as? String)
                            ?? (payload["model"] as? String)
                        // turn_context model wins; fall back to the event's own model, then a safe default.
                        let model = currentModel ?? recordModel ?? "gpt-5"

                        let last = totals(info["last_token_usage"])
                        let total = totals(info["total_token_usage"])

                        var deltaInput = 0
                        var deltaCached = 0
                        var deltaOutput = 0
                        if let last {
                            // Self-contained per-turn delta.
                            deltaInput = last.input
                            deltaCached = last.cached
                            deltaOutput = last.output
                            if let total { previousTotal = total }
                        } else if let total {
                            // Derive the delta from cumulative totals.
                            let base = previousTotal ?? (input: 0, cached: 0, output: 0)
                            deltaInput = max(0, total.input - base.input)
                            deltaCached = max(0, total.cached - base.cached)
                            deltaOutput = max(0, total.output - base.output)
                            previousTotal = total
                        } else {
                            return
                        }

                        if deltaInput == 0, deltaCached == 0, deltaOutput == 0 { return }
                        add(
                            dayKey: dayKey,
                            model: model,
                            input: deltaInput,
                            cached: min(deltaCached, deltaInput),
                            output: deltaOutput)
                    }
                })
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Best-effort: a read/parse failure yields no rows for this file.
            return ([:], false)
        }

        return (days, validForLaterWindows)
    }

    // MARK: - Scan

    private final class CodexScanState {
        var cache: CostUsageCache
        var touched: Set<String>
        let range: CostUsageDayRange
        let window: CacheWindow
        let checkCancellation: CancellationCheck?

        init(
            cache: CostUsageCache,
            range: CostUsageDayRange,
            window: CacheWindow,
            checkCancellation: CancellationCheck?)
        {
            self.cache = cache
            self.touched = []
            self.range = range
            self.window = window
            self.checkCancellation = checkCancellation
        }
    }

    /// Files modified before the scan window cannot contain in-window turns
    /// (rows are appended as they happen). Skipping them — and letting the
    /// untouched-prune drop their stale cache entries — bounds rebuild cost.
    private static func codexMtimeSkipCutoffMs(range: CostUsageDayRange) -> Int64? {
        guard let scanSinceDate = parseDayKey(range.scanSinceKey) else { return nil }
        let startOfDay = Calendar.current.startOfDay(for: scanSinceDate)
        return Int64(startOfDay.timeIntervalSince1970 * 1000)
    }

    private static func processCodexFile(
        url: URL,
        size: Int64,
        mtimeMs: Int64,
        fileIdentifier: UInt64?,
        state: CodexScanState) throws
    {
        try state.checkCancellation?()
        let path = url.path
        state.touched.insert(path)

        let cachedFile = Self.reusableEntry(
            state.cache.files[path],
            fileIdentifier: fileIdentifier,
            window: state.window)
        if let cached = cachedFile, cached.mtimeUnixMs == mtimeMs, cached.size == size { return }

        let parsed = try Self.parseCodexFile(
            fileURL: url,
            range: state.range,
            checkCancellation: state.checkCancellation)
        state.cache.files[path] = CostUsageFileUsage(
            mtimeUnixMs: mtimeMs,
            size: size,
            days: parsed.days,
            fileIdentifier: fileIdentifier,
            validForLaterWindows: parsed.validForLaterWindows ? true : nil)
    }

    private static func scanCodexRoot(root: URL, state: CodexScanState) throws {
        try state.checkCancellation?()
        // Missing root: leave its files untouched so the untouched-prune drops them.
        guard FileManager.default.fileExists(atPath: root.path) else { return }

        let keys: [URLResourceKey] = [
            .isRegularFileKey,
            .contentModificationDateKey,
            .fileSizeKey,
            .fileIdentifierKey,
        ]
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return }

        let mtimeSkipCutoffMs = Self.codexMtimeSkipCutoffMs(range: state.range)

        for case let url as URL in enumerator {
            try state.checkCancellation?()
            guard url.pathExtension.lowercased() == "jsonl" else { continue }
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true
            else { continue }
            let size = Int64(values.fileSize ?? 0)
            if size <= 0 { continue }
            let mtimeMs = Int64((values.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000)
            if let mtimeSkipCutoffMs, mtimeMs < mtimeSkipCutoffMs { continue }
            try Self.processCodexFile(
                url: url,
                size: size,
                mtimeMs: mtimeMs,
                fileIdentifier: values.fileIdentifier,
                state: state)
        }
    }

    /// Rebuilds `cache.days` by summing every cached file's per-file day aggregate.
    private static func rebuildCodexDays(cache: inout CostUsageCache) {
        var days: [String: [String: [Int]]] = [:]
        for usage in cache.files.values {
            for (day, models) in usage.days {
                for (savedModel, packed) in models {
                    let model = CostUsagePricing.normalizeCodexModel(savedModel)
                    var dayModels = days[day] ?? [:]
                    var merged = dayModels[model] ?? Array(repeating: 0, count: CodexSlot.count)
                    for slot in 0..<CodexSlot.count {
                        merged[slot] = CostUsageMath.add(merged[safe: slot] ?? 0, packed[safe: slot] ?? 0)
                    }
                    dayModels[model] = merged
                    days[day] = dayModels
                }
            }
        }
        cache.days = days
    }

    static func loadCodexDaily(
        range: CostUsageDayRange,
        now: Date,
        options: Options,
        checkCancellation: CancellationCheck?) throws -> CostUsageDailyReport
    {
        var cache = CostUsageCacheIO.load(cacheRoot: options.cacheRoot, provider: .codex)
        let loadedCache = cache
        cache.timeZoneIdentifier = TimeZone.current.identifier
        cache.calendarIdentifier = CostUsageCacheIO.currentCalendarIdentifier
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)

        let refreshMs = Int64(max(0, options.refreshMinIntervalSeconds) * 1000)
        let window = options.forceRescan ? .needsFullScan : Self.cacheWindow(range: range, cache: cache)
        let shouldRefresh = window != .unchanged
            || refreshMs == 0
            || cache.lastScanUnixMs == 0
            || nowMs - cache.lastScanUnixMs > refreshMs

        // Shared models.dev catalog (same pipeline as Claude — no extra network).
        let modelsDevCatalog = CostUsagePricing.modelsDevCatalog(now: now, cacheRoot: options.cacheRoot)

        if shouldRefresh {
            try checkCancellation?()
            if options.forceRescan { cache = CostUsageCache() }
            if window == .movedForward {
                for (path, file) in cache.files {
                    cache.files[path]?.days = file.days.filter { $0.key >= range.scanSinceKey }
                }
            }

            let state = CodexScanState(
                cache: cache,
                range: range,
                window: window,
                checkCancellation: checkCancellation)

            for root in self.defaultCodexSessionsRoots(options: options) {
                try Self.scanCodexRoot(root: root, state: state)
            }
            try checkCancellation?()

            cache = state.cache
            cache.roots = nil
            for key in cache.files.keys where !state.touched.contains(key) {
                cache.files.removeValue(forKey: key)
            }

            Self.rebuildCodexDays(cache: &cache)
            Self.pruneDays(cache: &cache, sinceKey: range.scanSinceKey, untilKey: range.scanUntilKey)
            cache.scanSinceKey = range.scanSinceKey
            cache.scanUntilKey = range.scanUntilKey
            cache.lastScanUnixMs = nowMs
            try checkCancellation?()
            CostUsageCacheIO.saveIfChanged(
                cache: cache,
                loaded: loadedCache,
                cacheRoot: options.cacheRoot,
                provider: .codex)
        }

        return try Self.buildCodexReportFromCache(
            cache: cache,
            range: range,
            modelsDevCatalog: modelsDevCatalog,
            checkCancellation: checkCancellation)
    }

    private static func buildCodexReportFromCache(
        cache: CostUsageCache,
        range: CostUsageDayRange,
        modelsDevCatalog: ModelsDevCatalog?,
        checkCancellation: CancellationCheck?) throws -> CostUsageDailyReport
    {
        var entries: [CostUsageDailyReport.Entry] = []
        var totalInput = 0
        var totalOutput = 0
        var totalCacheRead = 0
        var totalTokens = 0
        var totalCost: Double = 0
        var costSeen = false

        let dayKeys = cache.days.keys.sorted().filter {
            CostUsageDayRange.isInRange(dayKey: $0, since: range.sinceKey, until: range.untilKey)
        }

        for day in dayKeys {
            try checkCancellation?()
            guard let models = cache.days[day] else { continue }
            let modelNames = models.keys.sorted()

            var dayInput = 0
            var dayOutput = 0
            var dayCached = 0
            var breakdown: [CostUsageDailyReport.ModelBreakdown] = []
            var dayCost: Double = 0
            var dayCostSeen = false
            var dayUnpricedTokens = 0

            for model in modelNames {
                let packed = models[model] ?? []
                func slot(_ index: Int) -> Int {
                    packed[safe: index] ?? 0
                }
                let lc = CodexSlot.longContextOffset
                let input = CostUsageMath.add(slot(0), slot(lc))
                let cached = CostUsageMath.add(slot(1), slot(lc + 1))
                let output = CostUsageMath.add(slot(2), slot(lc + 2))

                dayInput.addSaturating(input)
                dayCached.addSaturating(cached)
                dayOutput.addSaturating(output)

                // Codex input_tokens already includes the cached subset, so distinct
                // tokens = input + output.
                let modelTokens = CostUsageMath.add(input, output)
                let standardCost = CostUsagePricing.codexCostUSD(
                    model: model,
                    inputTokens: slot(0),
                    cachedInputTokens: slot(1),
                    outputTokens: slot(2),
                    isLongContextTurn: false,
                    modelsDevCatalog: modelsDevCatalog)
                let longContextCost = CostUsagePricing.codexCostUSD(
                    model: model,
                    inputTokens: slot(lc),
                    cachedInputTokens: slot(lc + 1),
                    outputTokens: slot(lc + 2),
                    isLongContextTurn: true,
                    modelsDevCatalog: modelsDevCatalog)
                let cost = standardCost.flatMap { standard in longContextCost.map { standard + $0 } }
                breakdown.append(CostUsageDailyReport.ModelBreakdown(
                    modelName: model,
                    costUSD: cost,
                    totalTokens: modelTokens,
                    unpricedTokens: cost == nil ? modelTokens : nil))
                if let cost {
                    dayCost += cost
                    dayCostSeen = true
                } else {
                    dayUnpricedTokens.addSaturating(modelTokens)
                }
            }

            let sortedBreakdown = Self.sortedModelBreakdowns(breakdown)
            let dayTotal = CostUsageMath.add(dayInput, dayOutput)
            let entryCost = dayCostSeen ? dayCost : nil
            entries.append(CostUsageDailyReport.Entry(
                date: day,
                inputTokens: dayInput,
                outputTokens: dayOutput,
                cacheReadTokens: dayCached,
                cacheCreationTokens: 0,
                totalTokens: dayTotal,
                costUSD: entryCost,
                modelsUsed: modelNames,
                modelBreakdowns: sortedBreakdown,
                unpricedTokens: dayUnpricedTokens))

            totalInput.addSaturating(dayInput)
            totalOutput.addSaturating(dayOutput)
            totalCacheRead.addSaturating(dayCached)
            totalTokens.addSaturating(dayTotal)
            if let entryCost {
                totalCost += entryCost
                costSeen = true
            }
        }

        let summary: CostUsageDailyReport.Summary? = entries.isEmpty
            ? nil
            : CostUsageDailyReport.Summary(
                totalInputTokens: totalInput,
                totalOutputTokens: totalOutput,
                cacheReadTokens: totalCacheRead,
                cacheCreationTokens: 0,
                totalTokens: totalTokens,
                totalCostUSD: costSeen ? totalCost : nil)

        return CostUsageDailyReport(data: entries, summary: summary)
    }
}
