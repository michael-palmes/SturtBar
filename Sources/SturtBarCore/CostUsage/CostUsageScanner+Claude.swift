import Foundation

/// Ported as-is from CodexBar's CostUsageScanner+Claude with:
/// - models.dev catalog pricing (Phase 2b): the catalog is loaded once per
///   loadClaudeDaily call and threaded down through ClaudeScanState and into
///   buildClaudeReportFromCache to avoid per-row file reads,
/// - the bounded-scan mtime skip (see "Bounded scan" below).
extension CostUsageScanner {
    // MARK: - Claude

    private struct ClaudeDayModelKey: Hashable {
        let day: String
        let model: String
    }

    /// One response's identity: streamed chunks and repeated proxy snapshots share it, so the last wins.
    private enum ClaudeRowKey: Hashable, Comparable {
        case request(messageId: String, requestId: String)
        case session(sessionId: String, messageId: String)
    }

    private struct ClaudeRepricedCost {
        var total: Double = 0
        var sampleCount: Int = 0
        var pricedCount: Int = 0
        var unpricedTokens: Int = 0
        var fastCost: Double = 0
        var fastTokens: Int = 0
        var sawFast = false
    }

    private static func defaultClaudeProjectsRoots(options: Options) -> [URL] {
        if let override = options.claudeProjectsRoots { return override }

        var roots: [URL] = []

        if let env = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !env.isEmpty
        {
            for part in env.split(separator: ",") {
                let raw = String(part).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !raw.isEmpty else { continue }
                let url = URL(fileURLWithPath: raw)
                if url.lastPathComponent == "projects" {
                    roots.append(url)
                } else {
                    roots.append(url.appendingPathComponent("projects", isDirectory: true))
                }
            }
        } else {
            let home = FileManager.default.homeDirectoryForCurrentUser
            roots.append(home.appendingPathComponent(".config/claude/projects", isDirectory: true))
            roots.append(home.appendingPathComponent(".claude/projects", isDirectory: true))
        }

        // Opt-in Claude Desktop stores; row-level reconciliation dedupes any overlap.
        if options.includeClaudeDesktopRoots {
            let known = Set(roots.map(\.standardizedFileURL.path))
            for root in ClaudeDesktopProjectsLocator.roots() where !known.contains(root.path) {
                roots.append(root)
            }
        }

        return roots
    }

    static func parseClaudeFile(
        fileURL: URL,
        range: CostUsageDayRange,
        providerFilter: ClaudeLogProviderFilter,
        startOffset: Int64 = 0,
        modelsDevCatalog: ModelsDevCatalog? = nil) -> ClaudeParseResult
    {
        (
            try? self.parseClaudeFileCancellable(
                fileURL: fileURL,
                range: range,
                providerFilter: providerFilter,
                startOffset: startOffset,
                checkCancellation: nil,
                modelsDevCatalog: modelsDevCatalog))
            ?? ClaudeParseResult(rows: [], parsedBytes: startOffset, validForLaterWindows: false)
    }

    static func parseClaudeFileCancellable(
        fileURL: URL,
        range: CostUsageDayRange,
        providerFilter: ClaudeLogProviderFilter,
        startOffset: Int64 = 0,
        checkCancellation: CancellationCheck? = nil,
        modelsDevCatalog: ModelsDevCatalog? = nil) throws -> ClaudeParseResult
    {
        let pathRole = Self.claudePathRole(fileURL: fileURL)
        var keyedRows: [ClaudeRowKey: ClaudeUsageRow] = [:]
        var unkeyedRows: [ClaudeUsageRow] = []
        var validForLaterWindows = true

        let maxLineBytes = 512 * 1024
        // Keep the full line so usage at the tail isn't dropped on large tool outputs.
        let prefixBytes = maxLineBytes

        let parsedBytes: Int64
        do {
            parsedBytes = try CostUsageJsonl.scan(
                fileURL: fileURL,
                offset: startOffset,
                maxLineBytes: maxLineBytes,
                prefixBytes: prefixBytes,
                checkCancellation: checkCancellation,
                onLine: { line in
                    guard !line.bytes.isEmpty else { return }
                    guard !line.wasTruncated else { return }
                    guard line.bytes.containsAscii(#""type":"assistant""#) else { return }
                    guard line.bytes.containsAscii(#""usage""#) else { return }

                    autoreleasepool {
                        guard
                            let obj = (try? JSONSerialization.jsonObject(with: line.bytes)) as? [String: Any],
                            let row = Self.claudeRow(
                                from: obj,
                                pathRole: pathRole,
                                range: range,
                                providerFilter: providerFilter,
                                modelsDevCatalog: modelsDevCatalog)
                        else { return }
                        guard row.dayKey <= range.scanUntilKey else {
                            validForLaterWindows = false
                            return
                        }

                        if let key = Self.claudeRowKey(row) {
                            if let previous = keyedRows.updateValue(row, forKey: key), previous.dayKey > row.dayKey {
                                validForLaterWindows = false
                            }
                        } else {
                            // Older logs omit IDs; treat each line as distinct to avoid dropping usage.
                            unkeyedRows.append(row)
                        }
                    }
                })
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // On non-cancellation read error return no rows and reset parsedBytes
            // to startOffset so the next scan retries from the same position,
            // preventing double-counting of any partial rows that were accumulated.
            return ClaudeParseResult(rows: [], parsedBytes: startOffset, validForLaterWindows: false)
        }

        let rows = keyedRows.keys.sorted().compactMap { keyedRows[$0] } + unkeyedRows

        return ClaudeParseResult(rows: rows, parsedBytes: parsedBytes, validForLaterWindows: validForLaterWindows)
    }

    private static func claudeRow(
        from obj: [String: Any],
        pathRole: ClaudePathRole,
        range: CostUsageDayRange,
        providerFilter: ClaudeLogProviderFilter,
        modelsDevCatalog: ModelsDevCatalog?) -> ClaudeUsageRow?
    {
        guard obj["type"] as? String == "assistant",
              self.matchesClaudeProviderFilter(obj: obj, filter: providerFilter),
              let tsText = obj["timestamp"] as? String,
              let timestamp = dateFromTimestamp(tsText),
              let dayKey = dayKeyFromTimestamp(tsText) ?? dayKeyFromParsedISO(tsText),
              let message = obj["message"] as? [String: Any],
              let model = message["model"] as? String,
              let usage = message["usage"] as? [String: Any]
        else { return nil }

        let input = CostUsageMath.tokenCount(usage["input_tokens"])
        let cacheCreate = CostUsageMath.tokenCount(usage["cache_creation_input_tokens"])
        let cacheCreate1h = Self.claudeOneHourCacheCreationTokens(usage: usage, total: cacheCreate)
        let cacheRead = CostUsageMath.tokenCount(usage["cache_read_input_tokens"])
        let output = CostUsageMath.tokenCount(usage["output_tokens"])
        if input == 0, cacheCreate == 0, cacheRead == 0, output == 0 { return nil }
        // Proxies can log a cache-unaware estimate before the response ends; the final row replaces it.
        let isPreliminaryProxyRow = message["stop_reason"] is NSNull && input > 0 && output == 0
            && usage["cache_read_input_tokens"] == nil && usage["cache_creation_input_tokens"] == nil
        if isPreliminaryProxyRow { return nil }
        guard dayKey >= range.scanSinceKey else { return nil }

        let isFast = usage["speed"] as? String == "fast"
        let cost = CostUsagePricing.claudeCostUSD(
            model: model,
            inputTokens: input,
            cacheReadInputTokens: cacheRead,
            cacheCreationInputTokens: cacheCreate,
            cacheCreationInputTokens1h: cacheCreate1h,
            outputTokens: output,
            pricingDate: timestamp,
            isFast: isFast,
            modelsDevCatalog: modelsDevCatalog)
        let costNanos = cost.flatMap(CostUsageMath.nanos(fromUSD:))
        let sessionId = obj["sessionId"] as? String
            ?? obj["session_id"] as? String
            ?? (obj["metadata"] as? [String: Any])?["sessionId"] as? String
            ?? (message["metadata"] as? [String: Any])?["sessionId"] as? String
        let isSidechain = (obj["isSidechain"] as? Bool) ?? (obj["isSidechain"] as? NSNumber)?.boolValue ?? false

        return ClaudeUsageRow(
            dayKey: dayKey,
            model: CostUsagePricing.normalizeClaudeModel(model),
            sessionId: sessionId,
            messageId: message["id"] as? String,
            requestId: obj["requestId"] as? String,
            timestampUnixMs: Int64((timestamp.timeIntervalSince1970 * 1000).rounded()),
            isSidechain: isSidechain,
            pathRole: pathRole,
            input: input,
            cacheRead: cacheRead,
            cacheCreate: cacheCreate,
            cacheCreate1h: cacheCreate1h,
            output: output,
            costNanos: costNanos ?? 0,
            costPriced: costNanos != nil,
            isFast: isFast ? true : nil)
    }

    private static func claudeOneHourCacheCreationTokens(usage: [String: Any], total: Int) -> Int {
        guard let cacheCreation = usage["cache_creation"] as? [String: Any] else { return 0 }
        return min(total, CostUsageMath.tokenCount(cacheCreation["ephemeral_1h_input_tokens"]))
    }

    private static func claudePathRole(fileURL: URL) -> ClaudePathRole {
        fileURL.path.contains("/subagents/") ? .subagent : .parent
    }

    private static func claudeRowKey(_ row: ClaudeUsageRow) -> ClaudeRowKey? {
        guard let messageId = row.messageId, !messageId.trimmingCharacters(in: .whitespaces).isEmpty
        else { return nil }
        if let requestId = row.requestId {
            return .request(messageId: messageId, requestId: requestId)
        }
        guard let sessionId = row.sessionId, !sessionId.trimmingCharacters(in: .whitespaces).isEmpty
        else { return nil }
        return .session(sessionId: sessionId, messageId: messageId)
    }

    private static func mergeClaudeRows(
        existing: [ClaudeUsageRow],
        delta: [ClaudeUsageRow]) -> (rows: [ClaudeUsageRow], validForLaterWindows: Bool)
    {
        var keyedRows: [ClaudeRowKey: ClaudeUsageRow] = [:]
        var unkeyedRows: [ClaudeUsageRow] = []
        var validForLaterWindows = true

        for row in existing + delta {
            if let key = Self.claudeRowKey(row) {
                if let previous = keyedRows.updateValue(row, forKey: key), previous.dayKey > row.dayKey {
                    validForLaterWindows = false
                }
            } else {
                unkeyedRows.append(row)
            }
        }

        return (keyedRows.keys.sorted().compactMap { keyedRows[$0] } + unkeyedRows, validForLaterWindows)
    }

    private static func currentCost(of row: ClaudeUsageRow, modelsDevCatalog: ModelsDevCatalog?) -> Double? {
        CostUsagePricing.claudeCostUSD(
            model: row.model,
            inputTokens: row.input,
            cacheReadInputTokens: row.cacheRead,
            cacheCreationInputTokens: row.cacheCreate,
            cacheCreationInputTokens1h: row.cacheCreate1h ?? 0,
            outputTokens: row.output,
            pricingDate: row.timestampUnixMs.map { Date(timeIntervalSince1970: Double($0) / 1000) },
            isFast: row.isFast ?? false,
            modelsDevCatalog: modelsDevCatalog)
    }

    private static func moveClaudeRowsForward(
        cache: inout CostUsageCache,
        range: CostUsageDayRange,
        modelsDevCatalog: ModelsDevCatalog?)
    {
        for (path, file) in cache.files {
            cache.files[path]?.claudeRows = file.claudeRows?.compactMap { row in
                guard row.dayKey >= range.scanSinceKey else { return nil }
                let costNanos = Self.currentCost(of: row, modelsDevCatalog: modelsDevCatalog)
                    .flatMap(CostUsageMath.nanos(fromUSD:))
                var row = row
                row.model = CostUsagePricing.normalizeClaudeModel(row.model)
                row.costNanos = costNanos ?? 0
                row.costPriced = costNanos != nil
                return row
            }
        }
    }

    private static func claudeRowWins(
        lhs: (path: String, row: ClaudeUsageRow),
        rhs: (path: String, row: ClaudeUsageRow)) -> Bool
    {
        if lhs.row.isSidechain != rhs.row.isSidechain {
            return rhs.row.isSidechain
        }
        if lhs.row.pathRole != rhs.row.pathRole {
            return rhs.row.pathRole == .subagent
        }
        return lhs.path < rhs.path
    }

    private static func reconciledClaudeRows(
        cache: CostUsageCache,
        checkCancellation: CancellationCheck? = nil) throws -> [ClaudeUsageRow]
    {
        var rows: [ClaudeUsageRow] = []
        var winners: [ClaudeRowKey: (path: String, row: ClaudeUsageRow)] = [:]
        var rowCount = 0

        for path in cache.files.keys.sorted() {
            guard let fileRows = cache.files[path]?.claudeRows else { continue }
            for row in fileRows {
                rowCount += 1
                if rowCount & 4095 == 0 { try checkCancellation?() }

                guard let canonicalKey = Self.claudeRowKey(row) else {
                    rows.append(row)
                    continue
                }
                let candidate = (path: path, row: row)
                if let existing = winners[canonicalKey] {
                    if Self.claudeRowWins(lhs: candidate, rhs: existing) {
                        winners[canonicalKey] = candidate
                    }
                } else {
                    winners[canonicalKey] = candidate
                }
            }
        }

        rows.append(contentsOf: winners.keys.sorted().compactMap { winners[$0]?.row })
        return rows
    }

    private static func rebuildClaudeDays(
        cache: inout CostUsageCache,
        reconciledRows: [ClaudeUsageRow],
        checkCancellation: CancellationCheck? = nil) throws
    {
        var days: [String: [String: [Int]]] = [:]

        for (index, row) in reconciledRows.enumerated() {
            if index & 4095 == 0 { try checkCancellation?() }

            var dayModels = days[row.dayKey] ?? [:]
            var packed = dayModels[row.model] ?? [0, 0, 0, 0, 0, 0, 0, 0]
            packed[0] = CostUsageMath.add(packed[safe: 0] ?? 0, row.input)
            packed[1] = CostUsageMath.add(packed[safe: 1] ?? 0, row.cacheRead)
            packed[2] = CostUsageMath.add(packed[safe: 2] ?? 0, row.cacheCreate)
            packed[3] = CostUsageMath.add(packed[safe: 3] ?? 0, row.output)
            packed[4] = CostUsageMath.add(packed[safe: 4] ?? 0, row.costNanos)
            packed[5] = CostUsageMath.add(packed[safe: 5] ?? 0, 1)
            packed[6] = CostUsageMath.add(packed[safe: 6] ?? 0, (row.costPriced ?? (row.costNanos > 0)) ? 1 : 0)
            packed[7] = CostUsageMath.add(packed[safe: 7] ?? 0, row.cacheCreate1h ?? 0)
            dayModels[row.model] = packed
            days[row.dayKey] = dayModels
        }

        cache.days = days
    }

    private static func makeClaudeFileUsage(
        url: URL,
        mtimeMs: Int64,
        size: Int64,
        fileIdentifier: UInt64?,
        parsed: ClaudeParseResult) -> CostUsageFileUsage
    {
        CostUsageFileUsage(
            mtimeUnixMs: mtimeMs,
            size: size,
            days: [:],
            parsedBytes: parsed.parsedBytes,
            claudeRows: parsed.rows,
            fileIdentifier: fileIdentifier,
            validForLaterWindows: parsed.validForLaterWindows ? true : nil,
            parsedTailDigest: self.tailDigest(fileURL: url, endOffset: parsed.parsedBytes))
    }

    private static let vertexProviderKeys: Set<String> = [
        "provider",
        "platform",
        "backend",
        "api_provider",
        "apiprovider",
        "api_type",
        "apitype",
        "source",
        "vendor",
        "client",
    ]

    private static func matchesClaudeProviderFilter(
        obj: [String: Any],
        filter: ClaudeLogProviderFilter) -> Bool
    {
        switch filter {
        case .all:
            true
        case .vertexAIOnly:
            self.isVertexAIUsageEntry(obj: obj)
        case .excludeVertexAI:
            !self.isVertexAIUsageEntry(obj: obj)
        }
    }

    private static func isVertexAIUsageEntry(obj: [String: Any]) -> Bool {
        // Primary detection: Vertex AI message IDs and request IDs have "vrtx" prefix
        // e.g., "msg_vrtx_0154LUXjFVzQGUca3yK2RUeo", "req_vrtx_011CWjK86SWeFuXqZKUtgB1H"
        if let message = obj["message"] as? [String: Any],
           let messageId = message["id"] as? String,
           messageId.contains("_vrtx_")
        {
            return true
        }
        if let requestId = obj["requestId"] as? String,
           requestId.contains("_vrtx_")
        {
            return true
        }

        // Secondary detection: model name with @ version separator (Vertex AI format)
        // e.g., "claude-opus-4-5@20251101" vs "claude-opus-4-5-20251101"
        if let message = obj["message"] as? [String: Any],
           let model = message["model"] as? String,
           Self.modelNameLooksVertex(model)
        {
            return true
        }

        // Fallback: check for explicit Vertex AI metadata fields
        var candidates: [[String: Any]] = [obj]
        if let metadata = obj["metadata"] as? [String: Any] { candidates.append(metadata) }
        if let request = obj["request"] as? [String: Any] { candidates.append(request) }
        if let context = obj["context"] as? [String: Any] { candidates.append(context) }
        if let client = obj["client"] as? [String: Any] { candidates.append(client) }
        if let message = obj["message"] as? [String: Any] {
            if let metadata = message["metadata"] as? [String: Any] { candidates.append(metadata) }
            if let request = message["request"] as? [String: Any] { candidates.append(request) }
        }

        return candidates.contains { Self.containsVertexAIMetadata(in: $0) }
    }

    /// Detects Vertex AI model names by format.
    /// Vertex AI uses @ for version separator: claude-opus-4-5@20251101
    /// Anthropic API uses -: claude-opus-4-5-20251101
    private static func modelNameLooksVertex(_ model: String) -> Bool {
        // Vertex AI model format: claude-{variant}@{version}
        // Examples: claude-opus-4-5@20251101, claude-sonnet-4-5@20250514
        guard model.hasPrefix("claude-") else { return false }
        return model.contains("@")
    }

    private static func containsVertexAIMetadata(in dict: [String: Any]) -> Bool {
        for (key, value) in dict {
            let lowerKey = key.lowercased()
            if lowerKey.contains("vertex") || lowerKey.contains("gcp") {
                return true
            }
            if Self.vertexProviderKeys.contains(lowerKey),
               let text = value as? String,
               Self.stringLooksVertex(text)
            {
                return true
            }
            if let nested = value as? [String: Any] {
                if Self.containsVertexAIMetadata(in: nested) { return true }
            } else if let array = value as? [Any] {
                if Self.containsVertexAIMetadata(in: array) { return true }
            }
        }

        return false
    }

    private static func containsVertexAIMetadata(in array: [Any]) -> Bool {
        for entry in array {
            if let dict = entry as? [String: Any] {
                if self.containsVertexAIMetadata(in: dict) { return true }
            }
        }

        return false
    }

    private static func stringLooksVertex(_ value: String) -> Bool {
        value.lowercased().contains("vertex")
    }

    private static func claudeRootCandidates(for rootPath: String) -> [String] {
        if rootPath.hasPrefix("/var/") {
            return ["/private" + rootPath, rootPath]
        }
        if rootPath.hasPrefix("/private/var/") {
            let trimmed = String(rootPath.dropFirst("/private".count))
            return [rootPath, trimmed]
        }
        return [rootPath]
    }

    private final class ClaudeScanState {
        var cache: CostUsageCache
        var touched: Set<String>
        let range: CostUsageDayRange
        let providerFilter: ClaudeLogProviderFilter
        let window: CacheWindow
        let checkCancellation: CancellationCheck?
        /// models.dev catalog loaded once for the scan; nil means no catalog available.
        let modelsDevCatalog: ModelsDevCatalog?

        init(
            cache: CostUsageCache,
            range: CostUsageDayRange,
            providerFilter: ClaudeLogProviderFilter,
            window: CacheWindow,
            checkCancellation: CancellationCheck?,
            modelsDevCatalog: ModelsDevCatalog? = nil)
        {
            self.cache = cache
            self.touched = []
            self.range = range
            self.providerFilter = providerFilter
            self.window = window
            self.checkCancellation = checkCancellation
            self.modelsDevCatalog = modelsDevCatalog
        }
    }

    private static func processClaudeFile(
        url: URL,
        size: Int64,
        mtimeMs: Int64,
        fileIdentifier: UInt64?,
        state: ClaudeScanState) throws
    {
        try state.checkCancellation?()
        let path = url.path
        state.touched.insert(path)

        let cachedFile = Self.reusableEntry(
            state.cache.files[path],
            fileIdentifier: fileIdentifier,
            window: state.window)
        if let cached = cachedFile {
            if cached.mtimeUnixMs == mtimeMs, cached.size == size { return }

            let startOffset = cached.parsedBytes ?? cached.size
            let canIncremental = size > cached.size && startOffset > 0 && startOffset <= size
                && cached.claudeRows != nil
            if canIncremental,
               let digest = cached.parsedTailDigest,
               digest == Self.tailDigest(fileURL: url, endOffset: startOffset)
            {
                let delta = try Self.parseClaudeFileCancellable(
                    fileURL: url,
                    range: state.range,
                    providerFilter: state.providerFilter,
                    startOffset: startOffset,
                    checkCancellation: state.checkCancellation,
                    modelsDevCatalog: state.modelsDevCatalog)
                let merged = Self.mergeClaudeRows(existing: cached.claudeRows ?? [], delta: delta.rows)
                state.cache.files[path] = Self.makeClaudeFileUsage(
                    url: url,
                    mtimeMs: mtimeMs,
                    size: size,
                    fileIdentifier: fileIdentifier,
                    parsed: ClaudeParseResult(
                        rows: merged.rows,
                        parsedBytes: delta.parsedBytes,
                        validForLaterWindows: cached.validForLaterWindows == true
                            && delta.validForLaterWindows && merged.validForLaterWindows))
                return
            }
        }

        let parsed = try Self.parseClaudeFileCancellable(
            fileURL: url,
            range: state.range,
            providerFilter: state.providerFilter,
            checkCancellation: state.checkCancellation,
            modelsDevCatalog: state.modelsDevCatalog)
        state.cache.files[path] = Self.makeClaudeFileUsage(
            url: url,
            mtimeMs: mtimeMs,
            size: size,
            fileIdentifier: fileIdentifier,
            parsed: parsed)
    }

    // MARK: - Bounded scan (rebuild performance bound)

    /// Files last modified more than a day before the scan window start cannot
    /// contain rows inside the window: rows are appended as they happen, so a
    /// file's newest row timestamp is bounded by its modification time (with a
    /// one-day buffer for timezone skew, matching the range's scan buffer).
    /// Skipping them avoids opening and parsing old session logs entirely.
    private static func claudeMtimeSkipCutoffMs(range: CostUsageDayRange) -> Int64? {
        guard let scanSinceDate = parseDayKey(range.scanSinceKey) else { return nil }
        let startOfDay = Calendar.current.startOfDay(for: scanSinceDate)
        return Int64(startOfDay.timeIntervalSince1970 * 1000)
    }

    private static func scanClaudeRoot(
        root: URL,
        state: ClaudeScanState) throws
    {
        try state.checkCancellation?()
        let rootPath = root.path
        let rootCandidates = Self.claudeRootCandidates(for: rootPath)
        let prefixes = Set(rootCandidates).map { path in
            path.hasSuffix("/") ? path : "\(path)/"
        }
        let rootExists = rootCandidates.contains { FileManager.default.fileExists(atPath: $0) }

        guard rootExists else {
            let stale = state.cache.files.keys.filter { path in
                prefixes.contains(where: { path.hasPrefix($0) })
            }
            for path in stale {
                state.cache.files.removeValue(forKey: path)
            }
            return
        }

        // Always enumerate the directory tree. The per-file mtime/size cache in
        // processClaudeFile already skips unchanged files, so the only cost here is
        // the directory walk itself. The previous root-mtime optimization skipped
        // enumeration entirely when the root directory mtime was unchanged, but on
        // POSIX systems a directory mtime only updates for direct child changes —
        // not for files created or modified inside subdirectories. This caused new
        // session logs to go undetected until the cache was manually cleared.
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

        // Bounded scan (rebuild performance bound): see claudeMtimeSkipCutoffMs.
        let mtimeSkipCutoffMs = Self.claudeMtimeSkipCutoffMs(range: state.range)

        for case let url as URL in enumerator {
            try state.checkCancellation?()
            guard url.pathExtension.lowercased() == "jsonl" else { continue }
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            guard values.isRegularFile == true else { continue }
            let size = Int64(values.fileSize ?? 0)
            if size <= 0 { continue }

            let mtime = values.contentModificationDate?.timeIntervalSince1970 ?? 0
            let mtimeMs = Int64(mtime * 1000)
            // Bounded scan (rebuild performance bound): the file was last
            // modified before the window, so it cannot contain in-window rows.
            // Leaving it untouched also drops any stale cache entry for it.
            if let mtimeSkipCutoffMs, mtimeMs < mtimeSkipCutoffMs { continue }
            try Self.processClaudeFile(
                url: url,
                size: size,
                mtimeMs: mtimeMs,
                fileIdentifier: values.fileIdentifier,
                state: state)
        }

        // Root mtime caching removed — see comment above.
    }

    static func loadClaudeDaily(
        range: CostUsageDayRange,
        now: Date,
        options: Options,
        checkCancellation: CancellationCheck?) throws -> CostUsageDailyReport
    {
        var cache = CostUsageCacheIO.load(cacheRoot: options.cacheRoot)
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

        let roots = self.defaultClaudeProjectsRoots(options: options)
        // The Claude scan always excludes Vertex AI rows (vertex billing is not
        // part of the Anthropic transcript spend this scanner reports).
        let providerFilter = ClaudeLogProviderFilter.excludeVertexAI

        // Load the models.dev catalog once for the full scan / report pass.
        // Passing it explicitly avoids per-row disk reads inside the scan loop.
        let modelsDevCatalog = CostUsagePricing.modelsDevCatalog(now: now, cacheRoot: options.cacheRoot)

        var touched: Set<String> = []

        if shouldRefresh {
            try checkCancellation?()
            if options.forceRescan {
                cache = CostUsageCache()
            }
            if window == .movedForward {
                Self.moveClaudeRowsForward(cache: &cache, range: range, modelsDevCatalog: modelsDevCatalog)
            }
            let scanState = ClaudeScanState(
                cache: cache,
                range: range,
                providerFilter: providerFilter,
                window: window,
                checkCancellation: checkCancellation,
                modelsDevCatalog: modelsDevCatalog)

            for root in roots {
                try Self.scanClaudeRoot(
                    root: root,
                    state: scanState)
            }
            try checkCancellation?()

            cache = scanState.cache
            touched = scanState.touched
            cache.roots = nil

            for key in cache.files.keys where !touched.contains(key) {
                cache.files.removeValue(forKey: key)
            }

            let reconciledRows = try Self.reconciledClaudeRows(cache: cache, checkCancellation: checkCancellation)
            try Self.rebuildClaudeDays(
                cache: &cache,
                reconciledRows: reconciledRows,
                checkCancellation: checkCancellation)
            Self.pruneDays(cache: &cache, sinceKey: range.scanSinceKey, untilKey: range.scanUntilKey)
            cache.scanSinceKey = range.scanSinceKey
            cache.scanUntilKey = range.scanUntilKey
            cache.lastScanUnixMs = nowMs
            try checkCancellation?()
            CostUsageCacheIO.saveIfChanged(cache: cache, loaded: loadedCache, cacheRoot: options.cacheRoot)

            return try Self.buildClaudeReportFromCache(
                cache: cache,
                reconciledRows: reconciledRows,
                range: range,
                modelsDevCatalog: modelsDevCatalog,
                checkCancellation: checkCancellation)
        }

        let reconciledRows = try Self.reconciledClaudeRows(cache: cache, checkCancellation: checkCancellation)
        return try Self.buildClaudeReportFromCache(
            cache: cache,
            reconciledRows: reconciledRows,
            range: range,
            modelsDevCatalog: modelsDevCatalog,
            checkCancellation: checkCancellation)
    }

    private static func buildClaudeReportFromCache(
        cache: CostUsageCache,
        reconciledRows: [ClaudeUsageRow],
        range: CostUsageDayRange,
        modelsDevCatalog: ModelsDevCatalog? = nil,
        checkCancellation: CancellationCheck? = nil) throws -> CostUsageDailyReport
    {
        var entries: [CostUsageDailyReport.Entry] = []
        var totalInput = 0
        var totalOutput = 0
        var totalCacheRead = 0
        var totalCacheCreate = 0
        var totalTokens = 0
        var totalCost: Double = 0
        var costSeen = false
        let costScale = 1_000_000_000.0
        var repricedCosts: [ClaudeDayModelKey: ClaudeRepricedCost] = [:]

        for (index, row) in reconciledRows.enumerated() {
            if index & 4095 == 0 { try checkCancellation?() }
            let key = ClaudeDayModelKey(day: row.dayKey, model: row.model)
            var aggregate = repricedCosts[key] ?? ClaudeRepricedCost()
            aggregate.sampleCount += 1
            let isPriced = row.costPriced ?? (row.costNanos > 0)
            let currentPricingCost = Self.currentCost(of: row, modelsDevCatalog: modelsDevCatalog)
            let cost: Double? = if isPriced, row.costNanos == 0 {
                0
            } else if let currentPricingCost {
                currentPricingCost
            } else if isPriced {
                Double(row.costNanos) / costScale
            } else {
                nil
            }
            if row.isFast == true {
                aggregate.sawFast = true
                aggregate.fastTokens.addSaturating(
                    CostUsageMath.sum(row.input, row.cacheRead, row.cacheCreate, row.output))
                aggregate.fastCost += cost ?? 0
            }
            if let cost {
                aggregate.total += cost
                aggregate.pricedCount += 1
            } else {
                aggregate.unpricedTokens.addSaturating(
                    CostUsageMath.sum(row.input, row.cacheRead, row.cacheCreate, row.output))
            }
            repricedCosts[key] = aggregate
        }

        let dayKeys = cache.days.keys.sorted().filter {
            CostUsageDayRange.isInRange(dayKey: $0, since: range.sinceKey, until: range.untilKey)
        }

        for day in dayKeys {
            guard let models = cache.days[day] else { continue }
            let modelNames = models.keys.sorted()

            var dayInput = 0
            var dayOutput = 0
            var dayCacheRead = 0
            var dayCacheCreate = 0

            var breakdown: [CostUsageDailyReport.ModelBreakdown] = []
            var dayCost: Double = 0
            var dayCostSeen = false
            var dayUnpricedTokens = 0

            for model in modelNames {
                let packed = models[model] ?? [0, 0, 0, 0]
                let input = packed[safe: 0] ?? 0
                let cacheRead = packed[safe: 1] ?? 0
                let cacheCreate = packed[safe: 2] ?? 0
                let output = packed[safe: 3] ?? 0
                let sampleCount = packed[safe: 5] ?? 0
                let totalTokens = CostUsageMath.sum(input, cacheRead, cacheCreate, output)

                // Cache tokens are tracked separately; totalTokens includes input + cache.
                dayInput.addSaturating(input)
                dayCacheRead.addSaturating(cacheRead)
                dayCacheCreate.addSaturating(cacheCreate)
                dayOutput.addSaturating(output)

                // A row-count mismatch means the day aggregate and rows disagree; price nothing rather than guess.
                let repriced = repricedCosts[ClaudeDayModelKey(day: day, model: model)]
                    .flatMap { $0.sampleCount == sampleCount ? $0 : nil }
                let cost = repriced.flatMap { $0.pricedCount > 0 ? $0.total : nil }
                let unpricedTokens = repriced?.unpricedTokens ?? totalTokens
                // Split Std/Fast only when every turn has a price; otherwise the "no price" row says it.
                let fast = repriced.flatMap { $0.sawFast && $0.unpricedTokens == 0 ? $0 : nil }
                breakdown.append(
                    CostUsageDailyReport.ModelBreakdown(
                        modelName: model,
                        costUSD: cost,
                        totalTokens: totalTokens,
                        standardCostUSD: fast.map { $0.total - $0.fastCost },
                        priorityCostUSD: fast?.fastCost,
                        standardTokens: fast.map { max(0, totalTokens - $0.fastTokens) },
                        priorityTokens: fast?.fastTokens,
                        unpricedTokens: unpricedTokens))
                if let cost {
                    dayCost += cost
                    dayCostSeen = true
                }
                dayUnpricedTokens.addSaturating(unpricedTokens)
            }

            let sortedBreakdown = Self.sortedModelBreakdowns(breakdown)

            let dayTotal = CostUsageMath.sum(dayInput, dayCacheRead, dayCacheCreate, dayOutput)
            let entryCost = dayCostSeen ? dayCost : nil
            entries.append(CostUsageDailyReport.Entry(
                date: day,
                inputTokens: dayInput,
                outputTokens: dayOutput,
                cacheReadTokens: dayCacheRead,
                cacheCreationTokens: dayCacheCreate,
                totalTokens: dayTotal,
                costUSD: entryCost,
                modelsUsed: modelNames,
                modelBreakdowns: sortedBreakdown,
                unpricedTokens: dayUnpricedTokens))

            totalInput.addSaturating(dayInput)
            totalOutput.addSaturating(dayOutput)
            totalCacheRead.addSaturating(dayCacheRead)
            totalCacheCreate.addSaturating(dayCacheCreate)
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
                cacheCreationTokens: totalCacheCreate,
                totalTokens: totalTokens,
                totalCostUSD: costSeen ? totalCost : nil)

        return CostUsageDailyReport(data: entries, summary: summary)
    }
}
