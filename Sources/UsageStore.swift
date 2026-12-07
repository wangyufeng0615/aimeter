import SwiftUI
import AppKit

/// Coordinates fast rate-limit polling with slower background JSONL parsing.
/// All published UI state is committed on the main thread; background loads
/// operate on cache snapshots and use generation/in-flight guards to prevent
/// stale results from overwriting a newer path configuration.
final class UsageStore: ObservableObject {
    typealias Clock = () -> Date
    typealias RateReader = () -> RateLimit?
    typealias ClaudeRateSnapshotReader = () -> (rate: RateLimit?, status: ClaudeRateStatus)
    typealias CodexEntriesReader = (Date) -> [CodexReader.UsageEntry]?
    typealias GeminiEntriesReader = (Date) -> [UsageEntry]
    typealias AntigravityQuotaReading = () -> AntigravityQuota?
    typealias PricingLoader = (Set<Pricing.Request>) -> Void

    struct TokenLoadStats: Equatable {
        var scannedFiles = 0
        var fullParsedFiles = 0
        var incrementalFiles = 0
        var reusedFiles = 0
        var parsedBytes = 0

        static let zero = TokenLoadStats()
    }

    private struct CollectionSignature: Equatable {
        let count: Int
        let hash: Int

        static let empty = CollectionSignature(count: 0, hash: 0)
    }

    private struct CachedFile {
        let mod: Date
        let size: Int
        let fileID: UInt64?
        let discardingLine: Bool
        let trailingData: Data
        let entries: [UsageEntry]
    }

    private struct ParsedChunk {
        let entries: [UsageEntry]
        let discardingLine: Bool
        let trailingData: Data
        let bytesRead: Int
    }

    private struct ClaudeLoadResult {
        let entries: [UsageEntry]
        let signature: CollectionSignature
        let cache: [String: CachedFile]
        let stats: TokenLoadStats
    }

    private struct TokenLoadResult {
        let ccEntries: [UsageEntry]
        let ccSignature: CollectionSignature
        let cxEntries: [CodexReader.UsageEntry]?
        let cxSignature: CollectionSignature?
        let gmEntries: [UsageEntry]
        let gmSignature: CollectionSignature
        let usageSummary: UsageSummary
        let cache: [String: CachedFile]
        let stats: TokenLoadStats
    }

    // Server-provided rate limits
    @Published var claudeRate: RateLimit?
    @Published var codexRate: RateLimit?
    @Published var claudeRateStatus: ClaudeRateStatus = .waitingForSessionData
    @Published var antigravityQuota: AntigravityQuota?
    /// Re-evaluated on every quota tick, including after Antigravity quits,
    /// so the menu bar drops a value once its reset time has passed.
    @Published private(set) var geminiQuotaPct: Double?

    // Local token data for detail views
    @Published var ccEntries: [UsageEntry] = []
    @Published var cxEntries: [CodexReader.UsageEntry] = []
    @Published var gmEntries: [UsageEntry] = []
    @Published private(set) var usageSummary: UsageSummary = .empty
    @Published var isLoading = true

    private var timer: Timer?
    private var rateTimer: Timer?
    private var quotaTimer: Timer?
    private let claudeProjectsDirProvider: () -> URL
    private let now: Clock
    private let claudeRateSnapshotReader: ClaudeRateSnapshotReader
    private let codexRateReader: RateReader
    private let codexEntriesReader: CodexEntriesReader
    private let geminiEntriesReader: GeminiEntriesReader
    private let antigravityQuotaReader: AntigravityQuotaReading
    private let pricingLoader: PricingLoader
    private var defaultsObserver: NSObjectProtocol?
    private let wakeNotificationCenter: NotificationCenter
    private var wakeObserver: NSObjectProtocol?

    // File cache lives on the main thread; captured into Stage 2 by value,
    // written back on main when Stage 2 completes. `stage2InFlight` prevents
    // overlapping loads that would race on the cache. `stage1InFlight`
    // serializes rate-limit reads so out-of-order callbacks can't overwrite
    // fresher data with stale snapshots.
    private var fileCache: [String: CachedFile] = [:]
    private var stage1InFlight = false
    private var stage2InFlight = false
    private var quotaInFlight = false
    private var ccSignature = CollectionSignature.empty
    private var cxSignature = CollectionSignature.empty
    private var gmSignature = CollectionSignature.empty
    private var observedClaudeRoot = AppPaths.claudeRoot
    private var observedCodexRoot = AppPaths.codexRoot
    private var observedGeminiRoot = AppPaths.geminiRoot
    private var loadGeneration = 0

    private(set) var lastTokenLoadStats: TokenLoadStats = .zero

    private static let isoFull: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoBasic: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    init(
        projectsDir: URL? = nil,
        autoload: Bool = true,
        autoRefresh: Bool = true,
        refreshInterval: TimeInterval = 15,
        rateRefreshInterval: TimeInterval = 5,
        quotaRefreshInterval: TimeInterval = 60,
        now: @escaping Clock = Date.init,
        claudeRateReader: RateReader? = nil,
        claudeRateStatusReader: (() -> ClaudeRateStatus)? = nil,
        claudeRateSnapshotReader: @escaping ClaudeRateSnapshotReader = { ClaudeRateReader.inspect() },
        codexRateReader: @escaping RateReader = CodexRateReader.read,
        codexEntriesReader: @escaping CodexEntriesReader = CodexReader.readEntries,
        geminiEntriesReader: @escaping GeminiEntriesReader = GeminiReader.shared.readEntries(cutoff:),
        antigravityQuotaReader: @escaping AntigravityQuotaReading = AntigravityQuotaReader.read,
        pricingLoader: @escaping PricingLoader = Pricing.loadFromLiteLLM,
        wakeNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        wakeNotificationName: Notification.Name = NSWorkspace.didWakeNotification
    ) {
        self.claudeProjectsDirProvider = { projectsDir ?? AppPaths.claudeProjectsDir }
        self.now = now
        if claudeRateReader != nil || claudeRateStatusReader != nil {
            let snapshotReader = claudeRateSnapshotReader
            let rateReader = claudeRateReader ?? { snapshotReader().rate }
            let statusReader = claudeRateStatusReader ?? { snapshotReader().status }
            self.claudeRateSnapshotReader = { (rateReader(), statusReader()) }
        } else {
            self.claudeRateSnapshotReader = claudeRateSnapshotReader
        }
        self.codexRateReader = codexRateReader
        self.codexEntriesReader = codexEntriesReader
        self.geminiEntriesReader = geminiEntriesReader
        self.antigravityQuotaReader = antigravityQuotaReader
        self.pricingLoader = pricingLoader
        self.wakeNotificationCenter = wakeNotificationCenter
        self.defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard,
            queue: .main
        ) { [weak self] _ in
            self?.reloadIfPathsChanged()
        }
        self.wakeObserver = wakeNotificationCenter.addObserver(
            forName: wakeNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // Repeating timers do not provide a useful freshness guarantee
            // across system sleep. Refresh as soon as macOS reports a wake.
            self?.loadAsync()
            self?.loadQuotaAsync()
        }
        self.usageSummary = buildUsageSummary(ccEntries: [], cxEntries: [], gmEntries: [], now: now())

        if autoload {
            loadAsync()
            loadQuotaAsync()
        }
        if autoRefresh {
            timer = Timer.scheduledTimer(withTimeInterval: refreshInterval, repeats: true) { [weak self] _ in
                self?.loadAsync()
            }
            timer?.tolerance = refreshInterval * 0.1
            // Rate limits are cheap to read (a few KB) and the data the user
            // cares about most right after installing the hook. Poll them
            // faster than the full JSONL scan so new data shows up quickly.
            rateTimer = Timer.scheduledTimer(withTimeInterval: rateRefreshInterval, repeats: true) { [weak self] _ in
                self?.loadRateLimitsAsync()
            }
            rateTimer?.tolerance = rateRefreshInterval * 0.1
            // Antigravity quota is a loopback RPC to its language server, so it
            // runs on its own slower timer and never delays Claude/Codex limits.
            quotaTimer = Timer.scheduledTimer(withTimeInterval: quotaRefreshInterval, repeats: true) { [weak self] _ in
                self?.loadQuotaAsync()
            }
            quotaTimer?.tolerance = quotaRefreshInterval * 0.1
        }
    }

    deinit {
        timer?.invalidate()
        rateTimer?.invalidate()
        quotaTimer?.invalidate()
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
        }
        if let wakeObserver {
            wakeNotificationCenter.removeObserver(wakeObserver)
        }
    }

    // MARK: - Installed detection

    static var claudeCodeInstalled: Bool {
        FileManager.default.fileExists(atPath: AppPaths.claudeRoot.path)
    }

    static var claudeDesktopHistoryAvailable: Bool {
        FileManager.default.fileExists(atPath: AppPaths.claudeDesktopUsageHistoryFile.path)
    }

    static var claudeInstalled: Bool {
        claudeCodeInstalled || claudeDesktopHistoryAvailable
    }

    static var codexInstalled: Bool {
        FileManager.default.fileExists(atPath: AppPaths.codexRoot.path)
    }

    static var antigravityInstalled: Bool {
        AppPaths.antigravityRoots.contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    // MARK: - Menu bar

    private static func dualWindowMenuText(name: String, rate: RateLimit?) -> String {
        guard let rate, rate.fiveHourPct != nil || rate.sevenDayPct != nil else {
            return "\(name) —"
        }
        let five = rate.fiveHourPct.map { "\(Int($0))" } ?? "-"
        let seven = rate.sevenDayPct.map { "\(Int($0))" } ?? "-"
        return "\(name) \(five)/\(seven)%"
    }

    var claudeMenuText: String {
        Self.dualWindowMenuText(name: "Claude", rate: claudeRate)
    }
    var codexMenuText: String {
        Self.dualWindowMenuText(name: "Codex", rate: codexRate)
    }
    var geminiMenuText: String {
        geminiQuotaPct.map { "Gemini \(Int($0))%" } ?? "Gemini —"
    }

    var showClaude: Bool {
        Self.claudeInstalled && (ccEntries.contains { $0.totalTokens > 0 } || claudeRate?.hasPositiveUsage == true)
    }
    var showCodex: Bool {
        Self.codexInstalled && (cxEntries.contains { $0.totalTokens > 0 } || codexRate?.hasPositiveUsage == true)
    }
    var showGemini: Bool {
        Self.antigravityInstalled && (gmEntries.contains { $0.totalTokens > 0 } || (geminiQuotaPct ?? 0) > 0)
    }

    /// Menu bar entries in display order. Inactive services (no 7-day token
    /// usage and no positive quota) are hidden; falls back to a placeholder
    /// when all services are inactive.
    var menuBarItems: [String] {
        var items: [String] = []
        if showClaude { items.append(claudeMenuText) }
        if showCodex { items.append(codexMenuText) }
        if showGemini { items.append(geminiMenuText) }
        return items.isEmpty ? ["—"] : items
    }

    // MARK: - Claude detail data

    private static func isSyntheticClaudeModel(_ model: String) -> Bool {
        model.trimmingCharacters(in: .whitespacesAndNewlines) == "<synthetic>"
    }

    var ccToday: DailyUsage {
        let today = Calendar.current.startOfDay(for: now())
        return DailyUsage(id: "today", date: today, entries: ccEntries.filter { $0.timestamp >= today })
    }

    var ccWeekly: [DailyUsage] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: now())
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd"
        return (0..<7).reversed().map { ago in
            let d = cal.date(byAdding: .day, value: -ago, to: today)!
            let n = cal.date(byAdding: .day, value: 1, to: d)!
            return DailyUsage(id: df.string(from: d), date: d,
                              entries: ccEntries.filter { $0.timestamp >= d && $0.timestamp < n })
        }
    }

    var ccModels: [ModelUsage] {
        let today = Calendar.current.startOfDay(for: now())
        let todayEntries = ccEntries.filter {
            $0.timestamp >= today && !Self.isSyntheticClaudeModel($0.model)
        }
        // Group by the FULL model name so distinct snapshots stay separate
        let grouped = Dictionary(grouping: todayEntries) { $0.model }
        return grouped.map { ModelUsage(id: $0.key, model: $0.key, entries: $0.value) }
            .sorted { $0.totalTokens > $1.totalTokens }
    }

    // MARK: - Codex detail data

    var cxModels: [(model: String, tokens: Int, cost: Double)] {
        let today = Calendar.current.startOfDay(for: now())
        let todayEntries = cxEntries.filter { $0.timestamp >= today }
        let grouped = Dictionary(grouping: todayEntries) { CodexReader.shortenModel($0.model) }
        return grouped.map {
            (
                $0.key,
                $0.value.reduce(0) { $0 + $1.totalTokens },
                $0.value.reduce(0.0) { $0 + $1.cost }
            )
        }
        .sorted { $0.1 > $1.1 }
    }

    // MARK: - Combined weekly (Claude + Codex)

    struct WeeklyDay: Identifiable, Equatable {
        let id: String
        let date: Date
        let tokens: Int
        let cost: Double
        let hasUnknownCost: Bool
    }

    enum UsageSource: String, Equatable, Hashable {
        case claude
        case codex
        case gemini
    }

    struct ModelBreakdown: Identifiable, Equatable, Hashable {
        let source: UsageSource
        let displayName: String
        let fullName: String
        let tokens: Int
        let cost: Double
        let hasUnknownCost: Bool

        var id: String { "\(source.rawValue):\(fullName)" }
    }

    struct TodaySummary: Equatable {
        let tokens: Int
        let cost: Double
        let messageCount: Int
        let hasUnknownCost: Bool
        let models: [ModelBreakdown]

        static let empty = TodaySummary(tokens: 0, cost: 0, messageCount: 0,
                                        hasUnknownCost: false, models: [])
    }

    struct UsageSummary: Equatable {
        let today: TodaySummary
        let weekly: [WeeklyDay]

        static let empty = UsageSummary(today: .empty, weekly: [])
    }

    var weekly: [WeeklyDay] {
        usageSummary.weekly
    }

    // MARK: - Loading

    func refresh() { loadAsync() }

    func refreshSynchronouslyForTesting() {
        let rates = loadRateLimits()
        applyRateLimits(claude: rates.claude, claudeStatus: rates.claudeStatus, codex: rates.codex)
        let result = loadTokenData(snapshot: fileCache, previousCodexEntries: cxEntries)
        applyTokenData(result)
        applyQuota(antigravityQuotaReader())
    }

    private func loadAsync() {
        loadRateLimitsAsync()

        // Stage 2: Token data — slow, with race-guard
        guard !stage2InFlight else { return }
        stage2InFlight = true
        let snapshot = self.fileCache  // capture on main thread
        let previousCodexEntries = self.cxEntries
        let generation = loadGeneration

        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let result = self.loadTokenData(snapshot: snapshot, previousCodexEntries: previousCodexEntries)
            DispatchQueue.main.async {
                guard generation == self.loadGeneration else {
                    self.stage2InFlight = false
                    self.loadAsync()
                    return
                }
                self.applyTokenData(result)
                self.stage2InFlight = false
            }
        }
    }

    /// Stage 1 only — fast path, runs on the dedicated rate-limit timer.
    private func loadRateLimitsAsync() {
        guard !stage1InFlight else { return }
        stage1InFlight = true
        let generation = loadGeneration
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let rates = self.loadRateLimits()
            DispatchQueue.main.async {
                guard generation == self.loadGeneration else {
                    self.stage1InFlight = false
                    self.loadRateLimitsAsync()
                    return
                }
                self.applyRateLimits(claude: rates.claude, claudeStatus: rates.claudeStatus, codex: rates.codex)
                self.stage1InFlight = false
            }
        }
    }

    private func loadQuotaAsync() {
        guard !quotaInFlight else { return }
        quotaInFlight = true
        let generation = loadGeneration
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let quota = self.antigravityQuotaReader()
            DispatchQueue.main.async {
                self.quotaInFlight = false
                guard generation == self.loadGeneration else {
                    self.loadQuotaAsync()
                    return
                }
                self.applyQuota(quota)
            }
        }
    }

    /// The language server only runs while Antigravity is open. Keep the last
    /// snapshot (shown with its time) instead of blanking the card on quit.
    private func applyQuota(_ quota: AntigravityQuota?) {
        if let quota, quota != antigravityQuota { antigravityQuota = quota }
        let pct = antigravityQuota?.headlinePct(at: now())
        if geminiQuotaPct != pct { geminiQuotaPct = pct }
    }

    private func loadRateLimits() -> (claude: RateLimit?, claudeStatus: ClaudeRateStatus, codex: RateLimit?) {
        let claude = claudeRateSnapshotReader()
        return (claude.rate, claude.status, codexRateReader())
    }

    private func reloadIfPathsChanged() {
        let claudeRoot = AppPaths.claudeRoot
        let codexRoot = AppPaths.codexRoot
        let geminiRoot = AppPaths.geminiRoot
        guard claudeRoot != observedClaudeRoot || codexRoot != observedCodexRoot
                || geminiRoot != observedGeminiRoot else { return }

        loadGeneration += 1
        observedClaudeRoot = claudeRoot
        observedCodexRoot = codexRoot
        observedGeminiRoot = geminiRoot
        fileCache = [:]
        ccSignature = .empty
        cxSignature = .empty
        gmSignature = .empty
        claudeRate = nil
        codexRate = nil
        antigravityQuota = nil
        geminiQuotaPct = nil
        claudeRateStatus = .waitingForSessionData
        ccEntries = []
        cxEntries = []
        gmEntries = []
        usageSummary = buildUsageSummary(ccEntries: [], cxEntries: [], gmEntries: [], now: now())
        isLoading = true
        loadAsync()
        loadQuotaAsync()
    }

    private func applyRateLimits(claude: RateLimit?, claudeStatus: ClaudeRateStatus, codex: RateLimit?) {
        if claudeRate != claude { claudeRate = claude }
        if self.claudeRateStatus != claudeStatus {
            self.claudeRateStatus = claudeStatus
        }
        if codexRate != codex {
            codexRate = codex
        }
    }

    private func loadTokenData(
        snapshot: [String: CachedFile],
        previousCodexEntries: [CodexReader.UsageEntry]
    ) -> TokenLoadResult {
        var cache = snapshot
        let claude = loadClaudeEntries(cache: &cache)
        let cutoff = now().addingTimeInterval(-7 * 86400)
        let codexEntries = codexEntriesReader(cutoff)
        let visibleCodexEntries = codexEntries ?? previousCodexEntries
        let geminiEntries = geminiEntriesReader(cutoff)
        var priceRequests = Set(claude.entries.filter { $0.costUSD == nil }.map {
            Pricing.Request(model: $0.model, speed: $0.speed)
        })
        priceRequests.formUnion(visibleCodexEntries.map {
            Pricing.Request(model: $0.model, serviceTier: $0.serviceTier)
        })
        priceRequests.formUnion(geminiEntries.map { Pricing.Request(model: $0.model) })
        // Cached entries retain their token breakdown. Refresh prices before
        // aggregating so an unchanged log gets its cost in this same load.
        pricingLoader(priceRequests)
        let summary = buildUsageSummary(
            ccEntries: claude.entries,
            cxEntries: visibleCodexEntries,
            gmEntries: geminiEntries,
            now: now()
        )

        return TokenLoadResult(
            ccEntries: claude.entries,
            ccSignature: claude.signature,
            cxEntries: codexEntries,
            cxSignature: codexEntries.map(collectionSignature),
            gmEntries: geminiEntries,
            gmSignature: collectionSignature(geminiEntries),
            usageSummary: summary,
            cache: cache,
            stats: claude.stats
        )
    }

    private func applyTokenData(_ result: TokenLoadResult) {
        fileCache = result.cache
        lastTokenLoadStats = result.stats

        if result.ccSignature != ccSignature {
            ccEntries = result.ccEntries
            ccSignature = result.ccSignature
        }
        if let cxEntries = result.cxEntries,
           let cxSignature = result.cxSignature,
           cxSignature != self.cxSignature {
            self.cxEntries = cxEntries
            self.cxSignature = cxSignature
        }
        if result.gmSignature != gmSignature {
            gmEntries = result.gmEntries
            gmSignature = result.gmSignature
        }
        if result.usageSummary != usageSummary {
            usageSummary = result.usageSummary
        }
        if isLoading {
            isLoading = false
        }
    }

    private func buildUsageSummary(
        ccEntries: [UsageEntry],
        cxEntries: [CodexReader.UsageEntry],
        gmEntries: [UsageEntry],
        now: Date
    ) -> UsageSummary {
        let cal = Calendar.current
        let today = cal.startOfDay(for: now)
        let weekStart = cal.date(byAdding: .day, value: -6, to: today) ?? today
        let weekEnd = cal.date(byAdding: .day, value: 1, to: today) ?? now
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"

        var weeklyTokens = Array(repeating: 0, count: 7)
        var weeklyCosts = Array(repeating: 0.0, count: 7)
        var weeklyHasUnknownCost = Array(repeating: false, count: 7)
        var claudeModels: [String: (tokens: Int, cost: Double, hasUnknownCost: Bool)] = [:]
        var codexModels: [String: (tokens: Int, cost: Double, hasUnknownCost: Bool)] = [:]
        var geminiModels: [String: (tokens: Int, cost: Double, hasUnknownCost: Bool)] = [:]
        var todayMessageCount = 0

        func weekIndex(for date: Date) -> Int? {
            guard date >= weekStart && date < weekEnd else { return nil }
            let day = cal.startOfDay(for: date)
            let offset = cal.dateComponents([.day], from: weekStart, to: day).day ?? -1
            return (0..<7).contains(offset) ? offset : nil
        }

        for entry in ccEntries {
            if let index = weekIndex(for: entry.timestamp) {
                weeklyTokens[index] += entry.totalTokens
                weeklyCosts[index] += entry.cost
                if !Self.isSyntheticClaudeModel(entry.model) && !entry.hasKnownCost {
                    weeklyHasUnknownCost[index] = true
                }
            }

            guard entry.timestamp >= today else { continue }
            guard !Self.isSyntheticClaudeModel(entry.model) else { continue }
            todayMessageCount += 1

            let current = claudeModels[entry.model] ?? (tokens: 0, cost: 0, hasUnknownCost: false)
            claudeModels[entry.model] = (
                tokens: current.tokens + entry.totalTokens,
                cost: current.cost + entry.cost,
                hasUnknownCost: current.hasUnknownCost || !entry.hasKnownCost
            )
        }

        for entry in cxEntries {
            if let index = weekIndex(for: entry.timestamp) {
                weeklyTokens[index] += entry.totalTokens
                weeklyCosts[index] += entry.cost
                if !entry.hasKnownCost { weeklyHasUnknownCost[index] = true }
            }

            guard entry.timestamp >= today else { continue }
            let model = CodexReader.shortenModel(entry.model)
            let current = codexModels[model] ?? (tokens: 0, cost: 0, hasUnknownCost: false)
            codexModels[model] = (
                tokens: current.tokens + entry.totalTokens,
                cost: current.cost + entry.cost,
                hasUnknownCost: current.hasUnknownCost || !entry.hasKnownCost
            )
        }

        for entry in gmEntries {
            if let index = weekIndex(for: entry.timestamp) {
                weeklyTokens[index] += entry.totalTokens
                weeklyCosts[index] += entry.cost
                if !entry.hasKnownCost { weeklyHasUnknownCost[index] = true }
            }

            guard entry.timestamp >= today else { continue }
            let current = geminiModels[entry.model] ?? (tokens: 0, cost: 0, hasUnknownCost: false)
            geminiModels[entry.model] = (
                tokens: current.tokens + entry.totalTokens,
                cost: current.cost + entry.cost,
                hasUnknownCost: current.hasUnknownCost || !entry.hasKnownCost
            )
        }

        var models = claudeModels.map {
            ModelBreakdown(
                source: .claude,
                displayName: Pricing.shortenModelName($0.key),
                fullName: $0.key,
                tokens: $0.value.tokens,
                cost: $0.value.cost,
                hasUnknownCost: $0.value.hasUnknownCost
            )
        }
        models += codexModels.map {
            ModelBreakdown(
                source: .codex,
                displayName: $0.key,
                fullName: $0.key,
                tokens: $0.value.tokens,
                cost: $0.value.cost,
                hasUnknownCost: $0.value.hasUnknownCost
            )
        }
        models += geminiModels.map {
            ModelBreakdown(
                source: .gemini,
                displayName: $0.key,
                fullName: $0.key,
                tokens: $0.value.tokens,
                cost: $0.value.cost,
                hasUnknownCost: $0.value.hasUnknownCost
            )
        }
        models.sort { $0.tokens > $1.tokens }

        let weekly = (0..<7).map { index in
            let date = cal.date(byAdding: .day, value: index, to: weekStart) ?? weekStart
            return WeeklyDay(
                id: df.string(from: date),
                date: date,
                tokens: weeklyTokens[index],
                cost: weeklyCosts[index],
                hasUnknownCost: weeklyHasUnknownCost[index]
            )
        }
        let todaySummary = TodaySummary(
            tokens: models.reduce(0) { $0 + $1.tokens },
            cost: models.reduce(0.0) { $0 + $1.cost },
            messageCount: todayMessageCount,
            hasUnknownCost: models.contains(where: \.hasUnknownCost),
            models: models
        )

        return UsageSummary(today: todaySummary, weekly: weekly)
    }

    private func collectionSignature<T: Hashable>(_ values: [T]) -> CollectionSignature {
        var hasher = Hasher()
        hasher.combine(values.count)
        for value in values {
            hasher.combine(value)
        }
        return CollectionSignature(count: values.count, hash: hasher.finalize())
    }

    // MARK: - Claude JSONL parsing

    private func loadClaudeEntries(cache: inout [String: CachedFile]) -> ClaudeLoadResult {
        let cutoff = now().addingTimeInterval(-7 * 86400)
        var byID: [String: UsageEntry] = [:]
        var newCache: [String: CachedFile] = [:]
        var stats = TokenLoadStats.zero
        let projectsDir = claudeProjectsDirProvider()

        guard let enumerator = FileManager.default.enumerator(
            at: projectsDir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            cache = [:]
            return ClaudeLoadResult(entries: [], signature: .empty, cache: [:], stats: stats)
        }

        while let url = enumerator.nextObject() as? URL {
            guard url.pathExtension == "jsonl" else { continue }
            guard let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let mod = vals.contentModificationDate,
                  let size = vals.fileSize,
                  mod >= cutoff else { continue }

            stats.scannedFiles += 1
            let path = url.path
            let fileID = fileID(for: url)
            let fileEntries: [UsageEntry]

            if let cached = cache[path],
               cached.mod == mod,
               cached.size == size,
               cached.fileID == fileID {
                let cachedEntries = entriesInWindow(cached.entries, cutoff: cutoff)
                let updated = cachedEntries.count == cached.entries.count
                    ? cached
                    : CachedFile(
                        mod: cached.mod,
                        size: cached.size,
                        fileID: cached.fileID,
                        discardingLine: cached.discardingLine,
                        trailingData: cached.trailingData,
                        entries: cachedEntries
                    )
                stats.reusedFiles += 1
                newCache[path] = updated
                fileEntries = cachedEntries
            } else {
                let parsed: ParsedChunk?
                let incremental: Bool
                if let cached = cache[path],
                   cached.fileID != nil,
                   cached.fileID == fileID,
                   size > cached.size {
                    parsed = parseAppendedFile(url, fromOffset: cached.size, throughOffset: size, cached: cached)
                    incremental = true
                } else {
                    parsed = parseWholeFile(url, throughOffset: size)
                    incremental = false
                }

                if let parsed {
                    let priorEntries = incremental ? (cache[path]?.entries ?? []) : []
                    let entries = entriesInWindow(priorEntries + parsed.entries, cutoff: cutoff)
                    newCache[path] = CachedFile(
                        mod: mod, size: size, fileID: fileID,
                        discardingLine: parsed.discardingLine,
                        trailingData: parsed.trailingData,
                        entries: entries
                    )
                    if incremental { stats.incrementalFiles += 1 }
                    else { stats.fullParsedFiles += 1 }
                    stats.parsedBytes += parsed.bytesRead
                    fileEntries = entries
                } else if let cached = cache[path] {
                    // Keep the previous offset so a transient read failure is retried.
                    newCache[path] = cached
                    fileEntries = entriesInWindow(cached.entries, cutoff: cutoff)
                } else {
                    continue
                }
            }

            for entry in fileEntries where entry.timestamp >= cutoff {
                // Streaming assistant records can revise output usage for the
                // same message/request. Keep the fullest observation, including
                // updates appended after this file was first cached.
                if let prior = byID[entry.id], prior.totalTokens >= entry.totalTokens { continue }
                byID[entry.id] = entry
            }
        }

        cache = newCache
        let sorted = byID.values.sorted { $0.timestamp < $1.timestamp }
        return ClaudeLoadResult(entries: sorted,
                                signature: collectionSignature(sorted),
                                cache: newCache,
                                stats: stats)
    }

    private func entriesInWindow(_ entries: [UsageEntry], cutoff: Date) -> [UsageEntry] {
        entries.filter { $0.timestamp >= cutoff }
    }

    private static let usageMarker = Data(#""input_tokens""#.utf8)

    private func parseWholeFile(_ url: URL, throughOffset: Int) -> ParsedChunk? {
        readFile(url, fromOffset: 0, throughOffset: throughOffset, carryover: Data(), discardingLine: false)
    }

    private func parseAppendedFile(_ url: URL, fromOffset offset: Int, throughOffset: Int, cached: CachedFile) -> ParsedChunk? {
        readFile(url, fromOffset: offset, throughOffset: throughOffset,
                 carryover: cached.trailingData, discardingLine: cached.discardingLine)
    }

    private func readFile(_ url: URL, fromOffset offset: Int, throughOffset endOffset: Int,
                          carryover: Data, discardingLine: Bool) -> ParsedChunk? {
        var entries: [UsageEntry] = []
        guard let result = JSONLStreamReader.read(
            url, fromOffset: offset, throughOffset: endOffset,
            carryover: carryover, discardingLine: discardingLine,
            requiredMarker: Self.usageMarker,
            onObject: { json in
                if let entry = self.parseObject(json) { entries.append(entry) }
            }
        ) else { return nil }
        return ParsedChunk(entries: entries, discardingLine: result.discardingLine,
                           trailingData: result.trailingData, bytesRead: result.bytesRead)
    }

    private func fileID(for url: URL) -> UInt64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let raw = attrs[.systemFileNumber] as? NSNumber else { return nil }
        return raw.uint64Value
    }

    private func parseObject(_ json: [String: Any]) -> UsageEntry? {
        guard let type = json["type"] as? String, type == "assistant",
              let msg = json["message"] as? [String: Any],
              let usage = msg["usage"] as? [String: Any],
              let ts = json["timestamp"] as? String,
              let date = parseDate(ts)
        else { return nil }

        let reqId = json["requestId"] as? String ?? ""
        let msgId = msg["id"] as? String ?? ""
        guard !reqId.isEmpty || !msgId.isEmpty else { return nil }

        // ccusage "auto" mode: prefer costUSD from JSONL if available
        let costUSD = json["costUSD"] as? Double
        let cacheCreationTotal = usage["cache_creation_input_tokens"] as? Int ?? 0
        let cacheCreation = usage["cache_creation"] as? [String: Any]
        let cacheCreation5m = cacheCreation?["ephemeral_5m_input_tokens"] as? Int ?? 0
        let cacheCreation1h = cacheCreation?["ephemeral_1h_input_tokens"] as? Int ?? 0
        let detailedCacheCreationTotal = cacheCreation5m + cacheCreation1h
        let normalizedCacheCreationTotal = max(cacheCreationTotal, detailedCacheCreationTotal)

        return UsageEntry(
            id: "\(msgId):\(reqId)", timestamp: date,
            model: JSONLStreamReader.detachedString(msg["model"]) ?? "unknown",
            inputTokens: usage["input_tokens"] as? Int ?? 0,
            outputTokens: usage["output_tokens"] as? Int ?? 0,
            cacheCreationTokens: normalizedCacheCreationTotal,
            cacheCreation1hTokens: min(cacheCreation1h, normalizedCacheCreationTotal),
            cacheReadTokens: usage["cache_read_input_tokens"] as? Int ?? 0,
            speed: JSONLStreamReader.detachedString(usage["speed"]),
            inferenceGeo: JSONLStreamReader.detachedString(usage["inference_geo"]),
            costUSD: costUSD)
    }

    private func parseDate(_ s: String) -> Date? {
        Self.isoFull.date(from: s) ?? Self.isoBasic.date(from: s)
    }
}
