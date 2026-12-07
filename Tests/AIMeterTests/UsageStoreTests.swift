import Combine
import Foundation
import XCTest
@testable import AIMeter

final class UsageStoreTests: XCTestCase {
    private var tempDir: URL!

    @MainActor
    func testStreamingUsageRevisionReplacesEarlierMessageAfterAppend() throws {
        let projects = try makeProjectsDir()
        let file = projects.appendingPathComponent("stream.jsonl")
        let now = Date(timeIntervalSince1970: 1_776_150_000)
        try write(try usageLine(messageID: "m", requestID: "r", timestamp: now, input: 100, output: 8) + "\n", to: file)
        let store = makeStore(projectsDir: projects, now: now)
        store.refreshSynchronouslyForTesting()
        XCTAssertEqual(store.ccEntries.first?.totalTokens, 108)
        try append(try usageLine(messageID: "m", requestID: "r", timestamp: now, input: 100, output: 235) + "\n", to: file)
        store.refreshSynchronouslyForTesting()
        XCTAssertEqual(store.ccEntries.count, 1)
        XCTAssertEqual(store.ccEntries.first?.totalTokens, 335)
        // A fork/copy with an older partial observation must not replace it.
        try write(try usageLine(messageID: "m", requestID: "r", timestamp: now, input: 100, output: 5) + "\n",
                  to: projects.appendingPathComponent("copy.jsonl"))
        store.refreshSynchronouslyForTesting()
        XCTAssertEqual(store.usageSummary.today.tokens, 335)
    }

    @MainActor
    func testLargeClaudeFileAndMoreThan200000LinesStillCountUsage() throws {
        let projects = try makeProjectsDir()
        let file = projects.appendingPathComponent("long-session.jsonl")
        let now = Date(timeIntervalSince1970: 1_776_150_000)
        try write("", to: file)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 65 * 1024 * 1024)
        try handle.close()
        try append("\n" + String(repeating: "{}\n", count: 200_001) +
                   usageLine(messageID: "tail", requestID: "r", timestamp: now, input: 123) + "\n", to: file)
        let store = makeStore(projectsDir: projects, now: now)
        store.refreshSynchronouslyForTesting()
        XCTAssertEqual(store.ccEntries.map(\.totalTokens), [128])
        try append(try usageLine(messageID: "append", requestID: "r2", timestamp: now, input: 10) + "\n", to: file)
        store.refreshSynchronouslyForTesting()
        XCTAssertEqual(store.ccEntries.reduce(0) { $0 + $1.totalTokens }, 143)
        XCTAssertEqual(store.lastTokenLoadStats.incrementalFiles, 1)
    }

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if tempDir != nil {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
    }

    @MainActor
    func testIncrementalRefreshReadsOnlyAppendedBytes() throws {
        let projectsDir = try makeProjectsDir()
        let logFile = projectsDir.appendingPathComponent("session.jsonl")
        let now = Date(timeIntervalSince1970: 1_776_150_000)

        try write([
            try usageLine(messageID: "m1", requestID: "r1", timestamp: now, input: 100),
            try usageLine(messageID: "m2", requestID: "r2", timestamp: now.addingTimeInterval(5), input: 200),
        ].joined(separator: "\n") + "\n", to: logFile)

        let store = makeStore(projectsDir: projectsDir, now: now)
        store.refreshSynchronouslyForTesting()

        let firstStats = store.lastTokenLoadStats
        XCTAssertEqual(store.ccEntries.count, 2)
        XCTAssertEqual(firstStats.fullParsedFiles, 1)
        XCTAssertEqual(firstStats.incrementalFiles, 0)
        XCTAssertEqual(firstStats.reusedFiles, 0)
        XCTAssertGreaterThan(firstStats.parsedBytes, 0)

        try append(try usageLine(messageID: "m3", requestID: "r3", timestamp: now.addingTimeInterval(10), input: 300) + "\n", to: logFile)
        store.refreshSynchronouslyForTesting()

        let secondStats = store.lastTokenLoadStats
        XCTAssertEqual(store.ccEntries.count, 3)
        XCTAssertEqual(store.ccEntries.map(\.id), ["m1:r1", "m2:r2", "m3:r3"])
        XCTAssertEqual(secondStats.fullParsedFiles, 0)
        XCTAssertEqual(secondStats.incrementalFiles, 1)
        XCTAssertEqual(secondStats.reusedFiles, 0)
        XCTAssertLessThan(secondStats.parsedBytes, firstStats.parsedBytes)
    }

    @MainActor
    func testClaudeRefreshRetriesUnreadableAppendedData() throws {
        let projectsDir = try makeProjectsDir()
        let logFile = projectsDir.appendingPathComponent("session.jsonl")
        let now = Date(timeIntervalSince1970: 1_776_150_000)
        try write(try usageLine(messageID: "m1", requestID: "r1", timestamp: now, input: 100) + "\n", to: logFile)
        let store = makeStore(projectsDir: projectsDir, now: now)
        store.refreshSynchronouslyForTesting()
        try append(try usageLine(messageID: "m2", requestID: "r2", timestamp: now.addingTimeInterval(1), input: 200) + "\n", to: logFile)

        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: logFile.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logFile.path) }
        XCTAssertThrowsError(try Data(contentsOf: logFile), "fixture must be unreadable")
        store.refreshSynchronouslyForTesting()
        XCTAssertEqual(store.ccEntries.map(\.id), ["m1:r1"])

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logFile.path)
        store.refreshSynchronouslyForTesting()
        XCTAssertEqual(store.ccEntries.map(\.id), ["m1:r1", "m2:r2"])
        XCTAssertEqual(store.lastTokenLoadStats.incrementalFiles, 1)
    }

    @MainActor
    func testClaudeRefreshRetriesUnreadableNewFile() throws {
        let projectsDir = try makeProjectsDir()
        let logFile = projectsDir.appendingPathComponent("session.jsonl")
        let now = Date(timeIntervalSince1970: 1_776_150_000)
        try write(try usageLine(messageID: "m1", requestID: "r1", timestamp: now, input: 100) + "\n", to: logFile)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: logFile.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logFile.path) }
        XCTAssertThrowsError(try Data(contentsOf: logFile), "fixture must be unreadable")
        let store = makeStore(projectsDir: projectsDir, now: now)
        store.refreshSynchronouslyForTesting()
        XCTAssertTrue(store.ccEntries.isEmpty)

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logFile.path)
        store.refreshSynchronouslyForTesting()
        XCTAssertEqual(store.ccEntries.map(\.id), ["m1:r1"])
        XCTAssertEqual(store.lastTokenLoadStats.fullParsedFiles, 1)
    }

    @MainActor
    func testIncrementalRefreshCompletesBufferedPartialLine() throws {
        let projectsDir = try makeProjectsDir()
        let logFile = projectsDir.appendingPathComponent("session.jsonl")
        let now = Date(timeIntervalSince1970: 1_776_150_100)

        let first = try usageLine(messageID: "m1", requestID: "r1", timestamp: now, input: 11)
        let second = try usageLine(messageID: "m2", requestID: "r2", timestamp: now.addingTimeInterval(3), input: 22)
        let splitIndex = second.index(second.startIndex, offsetBy: second.count / 2)

        try write(first + "\n" + String(second[..<splitIndex]), to: logFile)

        let store = makeStore(projectsDir: projectsDir, now: now)
        store.refreshSynchronouslyForTesting()

        XCTAssertEqual(store.ccEntries.map(\.id), ["m1:r1"])
        XCTAssertEqual(store.lastTokenLoadStats.fullParsedFiles, 1)

        try append(String(second[splitIndex...]) + "\n", to: logFile)
        store.refreshSynchronouslyForTesting()

        XCTAssertEqual(store.ccEntries.map(\.id), ["m1:r1", "m2:r2"])
        XCTAssertEqual(store.lastTokenLoadStats.incrementalFiles, 1)
    }

    @MainActor
    func testClaudeParserReadsCompleteFinalLineWithoutTrailingNewline() throws {
        let projectsDir = try makeProjectsDir()
        let logFile = projectsDir.appendingPathComponent("session.jsonl")
        let now = Date(timeIntervalSince1970: 1_776_150_125)

        try write(try usageLine(messageID: "m1", requestID: "r1", timestamp: now, input: 33), to: logFile)

        let store = makeStore(projectsDir: projectsDir, now: now)
        store.refreshSynchronouslyForTesting()

        XCTAssertEqual(store.ccEntries.map(\.id), ["m1:r1"])
        XCTAssertEqual(store.ccEntries[0].totalTokens, 38)
    }

    @MainActor
    func testClaudeParserReadsOneHourCacheCreationTokens() throws {
        let projectsDir = try makeProjectsDir()
        let logFile = projectsDir.appendingPathComponent("session.jsonl")
        let now = Date(timeIntervalSince1970: 1_776_150_130)

        try write(
            try usageLine(
                messageID: "m1",
                requestID: "r1",
                timestamp: now,
                model: "claude-fable-5",
                input: 1_000_000,
                output: 1_000_000,
                cacheCreation: 2_000_000,
                cacheCreation1h: 1_000_000,
                cacheRead: 1_000_000
            ) + "\n",
            to: logFile
        )

        let store = makeStore(projectsDir: projectsDir, now: now)
        store.refreshSynchronouslyForTesting()

        XCTAssertEqual(store.ccEntries[0].cacheCreationTokens, 2_000_000)
        XCTAssertEqual(store.ccEntries[0].cacheCreation1hTokens, 1_000_000)
        XCTAssertEqual(store.ccEntries[0].cost, 93.5, accuracy: 1e-12)
    }

    @MainActor
    func testClaudeParserUsesFastModePricing() throws {
        let projectsDir = try makeProjectsDir()
        let logFile = projectsDir.appendingPathComponent("session.jsonl")
        let now = Date(timeIntervalSince1970: 1_776_150_135)

        try write(
            try usageLine(
                messageID: "m1",
                requestID: "r1",
                timestamp: now,
                model: "claude-opus-4-8",
                input: 1_000_000,
                output: 1_000_000,
                cacheCreation: 2_000_000,
                cacheCreation1h: 1_000_000,
                cacheRead: 1_000_000,
                speed: "fast"
            ) + "\n",
            to: logFile
        )

        let store = makeStore(projectsDir: projectsDir, now: now)
        store.refreshSynchronouslyForTesting()

        XCTAssertEqual(store.ccEntries[0].speed, "fast")
        XCTAssertEqual(store.ccEntries[0].cost, 93.5, accuracy: 1e-12)
    }

    @MainActor
    func testClaudeOpus55FastUsageHasCompleteCost() throws {
        let projectsDir = try makeProjectsDir()
        let logFile = projectsDir.appendingPathComponent("session.jsonl")
        let now = Date(timeIntervalSince1970: 1_790_164_800)

        try write(
            try usageLine(
                messageID: "m1", requestID: "r1", timestamp: now,
                model: "claude-opus-5-5", input: 100_000, output: 100_000,
                cacheCreation: 200_000, cacheCreation1h: 100_000,
                cacheRead: 100_000, speed: "fast"
            ) + "\n",
            to: logFile
        )

        let store = makeStore(projectsDir: projectsDir, now: now)
        store.refreshSynchronouslyForTesting()

        XCTAssertEqual(store.ccEntries[0].cost, 7.44, accuracy: 1e-12)
        XCTAssertTrue(store.ccEntries[0].hasKnownCost)
        XCTAssertFalse(store.usageSummary.today.hasUnknownCost)
    }

    @MainActor
    func testClaudeParserMarksRetiredOpus47FastModeUnpriced() throws {
        let projectsDir = try makeProjectsDir()
        let logFile = projectsDir.appendingPathComponent("session.jsonl")
        let now = Date(timeIntervalSince1970: 1_776_150_140)

        try write(
            try usageLine(
                messageID: "m1",
                requestID: "r1",
                timestamp: now,
                model: "claude-opus-4-7",
                input: 1_000_000,
                output: 1_000_000,
                cacheCreation: 2_000_000,
                cacheCreation1h: 1_000_000,
                cacheRead: 1_000_000,
                speed: "fast"
            ) + "\n",
            to: logFile
        )

        let store = makeStore(projectsDir: projectsDir, now: now)
        store.refreshSynchronouslyForTesting()

        XCTAssertEqual(store.ccEntries[0].speed, "fast")
        XCTAssertEqual(store.ccEntries[0].cost, 0, accuracy: 1e-12)
        XCTAssertFalse(store.ccEntries[0].hasKnownCost)
        XCTAssertTrue(store.usageSummary.today.hasUnknownCost)
    }

    @MainActor
    func testClaudeParserAppliesUSInferencePricing() throws {
        let projectsDir = try makeProjectsDir()
        let logFile = projectsDir.appendingPathComponent("session.jsonl")
        let now = Date(timeIntervalSince1970: 1_776_150_145)

        try write(
            try usageLine(
                messageID: "m1",
                requestID: "r1",
                timestamp: now,
                model: "claude-fable-5",
                input: 1_000_000,
                output: 0,
                inferenceGeo: "us"
            ) + "\n",
            to: logFile
        )

        let store = makeStore(projectsDir: projectsDir, now: now)
        store.refreshSynchronouslyForTesting()

        XCTAssertEqual(store.ccEntries[0].inferenceGeo, "us")
        XCTAssertEqual(store.ccEntries[0].cost, 11, accuracy: 1e-12)
    }

    @MainActor
    func testUnknownModelMarksSummaryCostAsIncomplete() throws {
        let projectsDir = try makeProjectsDir()
        let logFile = projectsDir.appendingPathComponent("session.jsonl")
        let now = Date(timeIntervalSince1970: 1_776_150_147)

        try write(
            try usageLine(
                messageID: "m1",
                requestID: "r1",
                timestamp: now,
                model: "model_api/experimental_0630",
                input: 100
            ) + "\n",
            to: logFile
        )

        let store = makeStore(projectsDir: projectsDir, now: now)
        store.refreshSynchronouslyForTesting()

        XCTAssertTrue(store.usageSummary.today.hasUnknownCost)
        XCTAssertTrue(store.usageSummary.today.models[0].hasUnknownCost)
        XCTAssertEqual(store.usageSummary.today.cost, 0)
    }

    @MainActor
    func testGPT6SolCostReachesTodaySummaryWithoutPartialMarker() throws {
        let projectsDir = try makeProjectsDir()
        let now = Date()
        var entry = CodexReader.UsageEntry(
            id: "gpt6-sol:1",
            sessionID: "gpt6-sol",
            timestamp: now,
            model: "gpt-6-sol",
            inputTokens: 200_000,
            cachedInputTokens: 100_000,
            outputTokens: 10_000,
            reasoningOutputTokens: 0,
            totalTokens: 210_000
        )
        entry.cacheWriteInputTokens = 50_000
        entry.serviceTier = "fast"

        let store = makeStore(projectsDir: projectsDir, now: now, codexEntries: [entry])
        store.refreshSynchronouslyForTesting()

        XCTAssertEqual(store.usageSummary.today.cost, 0.69, accuracy: 1e-12)
        XCTAssertFalse(store.usageSummary.today.hasUnknownCost)
        let model = try XCTUnwrap(store.usageSummary.today.models.first)
        XCTAssertEqual(model.fullName, "gpt-6-sol")
        XCTAssertEqual(model.cost, 0.69, accuracy: 1e-12)
        XCTAssertFalse(model.hasUnknownCost)
    }

    @MainActor
    func testPricingDiscoveryIncludesCachedLogsAndRetainedCodexEntries() throws {
        let projectsDir = try makeProjectsDir()
        let now = Date()
        try write([
            try usageLine(messageID: "m1", requestID: "r1", timestamp: now,
                          model: "claude-sonnet-99-1", input: 100),
            try usageLine(messageID: "m2", requestID: "r2", timestamp: now,
                          model: "relay/already-billed", input: 200, costUSD: 0.5)
        ].joined(separator: "\n") + "\n", to: projectsDir.appendingPathComponent("session.jsonl"))
        let entry = CodexReader.UsageEntry(
            id: "new:1", sessionID: "new", timestamp: now, model: "gpt-99.1-new",
            inputTokens: 100, cachedInputTokens: 0, outputTokens: 10,
            reasoningOutputTokens: 0, totalTokens: 110, serviceTier: "priority"
        )
        var entries: [CodexReader.UsageEntry]? = [entry]
        var requests: [Set<Pricing.Request>] = []
        var codexWasRead = false
        let store = UsageStore(
            projectsDir: projectsDir, autoload: false, autoRefresh: false,
            now: { now }, claudeRateSnapshotReader: { (nil, .waitingForSessionData) },
            codexRateReader: { nil },
            codexEntriesReader: { _ in codexWasRead = true; return entries },
            geminiEntriesReader: { _ in [] },
            antigravityQuotaReader: { nil },
            pricingLoader: {
                XCTAssertTrue(codexWasRead)
                requests.append($0)
            }
        )
        store.refreshSynchronouslyForTesting()
        entries = nil
        codexWasRead = false
        store.refreshSynchronouslyForTesting()

        let expected: Set<Pricing.Request> = [
            Pricing.Request(model: "claude-sonnet-99-1"),
            Pricing.Request(model: "gpt-99.1-new", serviceTier: "priority")
        ]
        XCTAssertEqual(requests, [expected, expected])
        XCTAssertEqual(store.lastTokenLoadStats.reusedFiles, 1)
        XCTAssertTrue(store.usageSummary.today.hasUnknownCost)
        XCTAssertEqual(store.usageSummary.today.cost, 0.5)
    }

    @MainActor
    func testCachedClaudeEntriesArePrunedWhenTheyAgeOut() throws {
        let projectsDir = try makeProjectsDir()
        let logFile = projectsDir.appendingPathComponent("session.jsonl")
        let base = Date(timeIntervalSince1970: 1_776_150_150)
        var currentDate = base

        try write([
            try usageLine(messageID: "old", requestID: "r1", timestamp: base.addingTimeInterval(-6 * 86400), input: 10),
            try usageLine(messageID: "new", requestID: "r2", timestamp: base, input: 20),
        ].joined(separator: "\n") + "\n", to: logFile)
        try setModificationDate(base, for: logFile)

        let store = makeStore(projectsDir: projectsDir, nowProvider: { currentDate })
        store.refreshSynchronouslyForTesting()
        XCTAssertEqual(store.ccEntries.map(\.id), ["old:r1", "new:r2"])

        currentDate = base.addingTimeInterval(2 * 86400)
        store.refreshSynchronouslyForTesting()

        XCTAssertEqual(store.ccEntries.map(\.id), ["new:r2"])
        XCTAssertEqual(store.lastTokenLoadStats.reusedFiles, 1)
    }

    @MainActor
    func testUnchangedRefreshDoesNotRepublishObjectWillChange() throws {
        let projectsDir = try makeProjectsDir()
        let logFile = projectsDir.appendingPathComponent("session.jsonl")
        let now = Date(timeIntervalSince1970: 1_776_150_200)

        try write(try usageLine(messageID: "m1", requestID: "r1", timestamp: now, model: "claude-opus-4-6", input: 42) + "\n", to: logFile)

        let codexEntries = [
            CodexReader.UsageEntry(
                id: "session-1:1",
                sessionID: "session-1",
                timestamp: now,
                model: "gpt-5.4",
                inputTokens: 1200,
                cachedInputTokens: 200,
                outputTokens: 34,
                reasoningOutputTokens: 0,
                totalTokens: 1234
            ),
        ]
        let rate = RateLimit(
            fiveHourPct: 12,
            sevenDayPct: 34,
            fiveHourResetsAt: now.addingTimeInterval(3600),
            sevenDayResetsAt: now.addingTimeInterval(7 * 86400),
            updatedAt: now
        )

        let store = makeStore(
            projectsDir: projectsDir,
            now: now,
            claudeRate: rate,
            codexRate: rate,
            codexEntries: codexEntries
        )

        var changeCount = 0
        let cancellable = store.objectWillChange.sink {
            changeCount += 1
        }
        defer { cancellable.cancel() }

        store.refreshSynchronouslyForTesting()
        XCTAssertGreaterThan(changeCount, 0)

        changeCount = 0
        store.refreshSynchronouslyForTesting()
        XCTAssertEqual(changeCount, 0)
        XCTAssertEqual(store.lastTokenLoadStats.reusedFiles, 1)
    }

    @MainActor
    func testRefreshReadsClaudeRateSnapshotOnce() throws {
        let projectsDir = try makeProjectsDir()
        let now = Date(timeIntervalSince1970: 1_776_150_250)
        let rate = RateLimit(
            fiveHourPct: 12,
            sevenDayPct: 34,
            fiveHourResetsAt: now.addingTimeInterval(3600),
            sevenDayResetsAt: now.addingTimeInterval(7 * 86400),
            updatedAt: now
        )
        var calls = 0

        let store = UsageStore(
            projectsDir: projectsDir,
            autoload: false,
            autoRefresh: false,
            now: { now },
            claudeRateSnapshotReader: {
                calls += 1
                return (rate, .available)
            },
            codexRateReader: { nil },
            codexEntriesReader: { _ in [] },
            geminiEntriesReader: { _ in [] },
            antigravityQuotaReader: { nil },
            pricingLoader: { _ in }
        )

        store.refreshSynchronouslyForTesting()

        XCTAssertEqual(calls, 1)
        XCTAssertEqual(store.claudeRate, rate)
        XCTAssertEqual(store.claudeRateStatus, .available)
    }

    @MainActor
    func testClaudeMenuClearsExpiredSnapshotInsteadOfKeepingOldPercentage() {
        let now = Date(timeIntervalSince1970: 1_776_150_250)
        let rate = RateLimit(
            fiveHourPct: 84,
            sevenDayPct: 19,
            fiveHourResetsAt: nil,
            sevenDayResetsAt: nil,
            updatedAt: now
        )
        var snapshot: (rate: RateLimit?, status: ClaudeRateStatus) = (rate, .available)
        let store = UsageStore(
            projectsDir: tempDir,
            autoload: false,
            autoRefresh: false,
            now: { now },
            claudeRateSnapshotReader: { snapshot },
            codexRateReader: { nil },
            codexEntriesReader: { _ in [] },
            geminiEntriesReader: { _ in [] },
            antigravityQuotaReader: { nil },
            pricingLoader: { _ in }
        )

        store.refreshSynchronouslyForTesting()
        XCTAssertEqual(store.claudeMenuText, "Claude 84/19%")
        snapshot = (nil, .waitingForSessionData)
        store.refreshSynchronouslyForTesting()
        XCTAssertNil(store.claudeRate)
        XCTAssertEqual(store.claudeMenuText, "Claude —")
    }

    @MainActor
    func testMenuTextFormatsFiveHourOnlyWindow() {
        let now = Date(timeIntervalSince1970: 1_783_900_100)
        let fiveHourOnly = RateLimit(
            fiveHourPct: 12,
            sevenDayPct: nil,
            fiveHourResetsAt: now.addingTimeInterval(3600),
            sevenDayResetsAt: nil,
            updatedAt: now
        )
        let store = makeStore(
            projectsDir: tempDir,
            now: now,
            claudeRate: fiveHourOnly
        )

        store.refreshSynchronouslyForTesting()

        XCTAssertEqual(store.claudeMenuText, "Claude 12/-%")
    }

    @MainActor
    func testMenuBarHidesServicesWithNoRecentUsageOrPositiveQuota() throws {
        let now = Date(timeIntervalSince1970: 1_783_900_100)
        let defaults = UserDefaults.standard
        let keys = [AppPaths.Keys.claudeRoot, AppPaths.Keys.codexRoot, AppPaths.Keys.geminiRoot]
        let previous = Dictionary(uniqueKeysWithValues: keys.map { ($0, defaults.object(forKey: $0)) })
        let claudeRoot = tempDir.appendingPathComponent("claude", isDirectory: true)
        let codexRoot = tempDir.appendingPathComponent("codex", isDirectory: true)
        let geminiRoot = tempDir.appendingPathComponent("gemini", isDirectory: true)
        let agyRoot = geminiRoot.appendingPathComponent("antigravity", isDirectory: true)
        for dir in [claudeRoot, codexRoot, agyRoot] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defaults.set(claudeRoot.path, forKey: AppPaths.Keys.claudeRoot)
        defaults.set(codexRoot.path, forKey: AppPaths.Keys.codexRoot)
        defaults.set(geminiRoot.path, forKey: AppPaths.Keys.geminiRoot)
        defer {
            for (key, value) in previous {
                if let value { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
        }

        // All three installed, Codex has 0% 7D quota, Gemini has 0% quota, zero 7d tokens -> all hidden.
        let zeroCodexRate = RateLimit(fiveHourPct: nil, sevenDayPct: 0,
                                      fiveHourResetsAt: nil, sevenDayResetsAt: now.addingTimeInterval(86400),
                                      updatedAt: now)
        let zeroGeminiQuota = AntigravityQuota(
            pools: [QuotaPool(name: "Gemini", usedPct: 0, resetsAt: nil)],
            updatedAt: now
        )
        let idleStore = UsageStore(
            projectsDir: tempDir, autoload: false, autoRefresh: false, now: { now },
            claudeRateSnapshotReader: { (nil, .waitingForSessionData) },
            codexRateReader: { zeroCodexRate },
            codexEntriesReader: { _ in [] },
            geminiEntriesReader: { _ in [] },
            antigravityQuotaReader: { zeroGeminiQuota },
            pricingLoader: { _ in }
        )
        idleStore.refreshSynchronouslyForTesting()
        XCTAssertFalse(idleStore.showClaude)
        XCTAssertFalse(idleStore.showCodex)
        XCTAssertFalse(idleStore.showGemini)
        XCTAssertEqual(idleStore.menuBarItems, ["—"])

        // Codex with 0% quota stays hidden; Claude with positive quota and Gemini with recent tokens appear.
        let activeClaudeRate = RateLimit(fiveHourPct: 12, sevenDayPct: 45,
                                         fiveHourResetsAt: nil, sevenDayResetsAt: nil,
                                         updatedAt: now)
        let geminiEntry = UsageEntry(
            id: "gm-1", timestamp: now.addingTimeInterval(-600), model: "gemini-4-neon",
            inputTokens: 100, outputTokens: 20, cacheCreationTokens: 0, cacheCreation1hTokens: 0,
            cacheReadTokens: 0, speed: nil, inferenceGeo: nil, costUSD: nil
        )
        let activeStore = UsageStore(
            projectsDir: tempDir, autoload: false, autoRefresh: false, now: { now },
            claudeRateSnapshotReader: { (activeClaudeRate, .available) },
            codexRateReader: { zeroCodexRate },
            codexEntriesReader: { _ in [] },
            geminiEntriesReader: { _ in [geminiEntry] },
            antigravityQuotaReader: { zeroGeminiQuota },
            pricingLoader: { _ in }
        )
        activeStore.refreshSynchronouslyForTesting()
        XCTAssertTrue(activeStore.showClaude)
        XCTAssertFalse(activeStore.showCodex)
        XCTAssertTrue(activeStore.showGemini)
        XCTAssertEqual(activeStore.menuBarItems, ["Claude 12/45%", "Gemini 0%"])
    }

    @MainActor
    func testCodexMenuPercentageFallsBackToWeeklyOnlyWindow() {
        let now = Date(timeIntervalSince1970: 1_783_900_100)
        let weeklyOnly = RateLimit(
            fiveHourPct: nil,
            sevenDayPct: 44,
            fiveHourResetsAt: nil,
            sevenDayResetsAt: now.addingTimeInterval(5 * 86400),
            updatedAt: now
        )
        let store = makeStore(
            projectsDir: tempDir,
            now: now,
            codexRate: weeklyOnly
        )

        store.refreshSynchronouslyForTesting()

        XCTAssertEqual(store.codexRate?.isWeeklyOnly, true)
        XCTAssertEqual(store.codexMenuText, "Codex -/44%")
    }

    @MainActor
    func testCodexMenuDoesNotPresentMissingRateAsZero() {
        let store = makeStore(
            projectsDir: tempDir,
            now: Date(),
            codexRate: nil,
            codexEntries: []
        )

        store.refreshSynchronouslyForTesting()

        XCTAssertEqual(store.codexMenuText, "Codex —")
    }

    @MainActor
    func testWakeNotificationRefreshesRateLimitsImmediately() async {
        let now = Date()
        let wakeCenter = NotificationCenter()
        let wakeName = Notification.Name("UsageStoreTests.didWake")
        let expectedRate = RateLimit(
            fiveHourPct: 21,
            sevenDayPct: 43,
            fiveHourResetsAt: now.addingTimeInterval(3600),
            sevenDayResetsAt: now.addingTimeInterval(7 * 86400),
            updatedAt: now
        )
        let store = UsageStore(
            projectsDir: tempDir,
            autoload: false,
            autoRefresh: false,
            now: { now },
            claudeRateReader: { nil },
            claudeRateStatusReader: { .waitingForSessionData },
            codexRateReader: { expectedRate },
            codexEntriesReader: { _ in [] },
            geminiEntriesReader: { _ in [] },
            antigravityQuotaReader: { nil },
            pricingLoader: { _ in },
            wakeNotificationCenter: wakeCenter,
            wakeNotificationName: wakeName
        )

        wakeCenter.post(name: wakeName, object: nil)
        for _ in 0..<100 where store.codexRate == nil {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(store.codexRate, expectedRate)
    }

    @MainActor
    func testRewrittenFileFallsBackToFullParse() throws {
        let projectsDir = try makeProjectsDir()
        let logFile = projectsDir.appendingPathComponent("session.jsonl")
        let now = Date(timeIntervalSince1970: 1_776_150_300)

        try write([
            try usageLine(messageID: "m1", requestID: "r1", timestamp: now, input: 10),
            try usageLine(messageID: "m2", requestID: "r2", timestamp: now.addingTimeInterval(2), input: 20),
        ].joined(separator: "\n") + "\n", to: logFile)

        let store = makeStore(projectsDir: projectsDir, now: now)
        store.refreshSynchronouslyForTesting()
        XCTAssertEqual(store.ccEntries.map(\.id), ["m1:r1", "m2:r2"])

        try write(try usageLine(messageID: "m3", requestID: "r3", timestamp: now.addingTimeInterval(4), input: 30) + "\n", to: logFile)
        store.refreshSynchronouslyForTesting()

        XCTAssertEqual(store.ccEntries.map(\.id), ["m3:r3"])
        XCTAssertEqual(store.lastTokenLoadStats.fullParsedFiles, 1)
        XCTAssertEqual(store.lastTokenLoadStats.incrementalFiles, 0)
    }

    @MainActor
    func testClaudeModelsExcludeSyntheticEntries() throws {
        let projectsDir = try makeProjectsDir()
        let logFile = projectsDir.appendingPathComponent("session.jsonl")
        let now = Date(timeIntervalSince1970: 1_776_150_400)

        try write([
            try usageLine(messageID: "m1", requestID: "r1", timestamp: now, model: "<synthetic>", input: 0, output: 0),
            try usageLine(messageID: "m2", requestID: "r2", timestamp: now.addingTimeInterval(1), model: "claude-opus-4-6", input: 100, output: 20),
        ].joined(separator: "\n") + "\n", to: logFile)

        let store = makeStore(projectsDir: projectsDir, now: now)
        store.refreshSynchronouslyForTesting()

        XCTAssertEqual(store.ccEntries.map(\.model), ["<synthetic>", "claude-opus-4-6"])
        XCTAssertEqual(store.ccModels.map(\.model), ["claude-opus-4-6"])
        XCTAssertEqual(store.usageSummary.today.messageCount, 1)
    }

    @MainActor
    func testSameSizeInPlaceRewriteRebuildsClaudeCache() throws {
        let projects = try makeProjectsDir()
        let file = projects.appendingPathComponent("session.jsonl")
        let now = Date()
        let original = try usageLine(messageID: "m1", requestID: "r1", timestamp: now, input: 10) + "\n"
        let replacement = try usageLine(messageID: "m2", requestID: "r2", timestamp: now, input: 20) + "\n"
        XCTAssertEqual(original.utf8.count, replacement.utf8.count)
        try write(original, to: file)
        try setModificationDate(now, for: file)
        let store = makeStore(projectsDir: projects, now: now)
        store.refreshSynchronouslyForTesting()
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data(replacement.utf8))
        try handle.close()
        try setModificationDate(now.addingTimeInterval(1), for: file)
        store.refreshSynchronouslyForTesting()
        XCTAssertEqual(store.ccEntries.map(\.id), ["m2:r2"])
        XCTAssertEqual(store.lastTokenLoadStats.fullParsedFiles, 1)
    }

    private func makeStore(
        projectsDir: URL,
        now: Date,
        claudeRate: RateLimit? = nil,
        codexRate: RateLimit? = nil,
        codexEntries: [CodexReader.UsageEntry]? = []
    ) -> UsageStore {
        makeStore(
            projectsDir: projectsDir,
            nowProvider: { now },
            claudeRate: claudeRate,
            codexRate: codexRate,
            codexEntries: codexEntries
        )
    }

    private func makeStore(
        projectsDir: URL,
        nowProvider: @escaping UsageStore.Clock,
        claudeRate: RateLimit? = nil,
        codexRate: RateLimit? = nil,
        codexEntries: [CodexReader.UsageEntry]? = []
    ) -> UsageStore {
        UsageStore(
            projectsDir: projectsDir,
            autoload: false,
            autoRefresh: false,
            now: nowProvider,
            claudeRateReader: { claudeRate },
            claudeRateStatusReader: { claudeRate == nil ? .waitingForSessionData : .available },
            codexRateReader: { codexRate },
            codexEntriesReader: { _ in codexEntries },
            geminiEntriesReader: { _ in [] },
            antigravityQuotaReader: { nil },
            pricingLoader: { _ in }
        )
    }

    private func makeProjectsDir() throws -> URL {
        let dir = tempDir.appendingPathComponent("projects", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.data(using: .utf8).unwrap().write(to: url)
    }

    private func append(_ text: String, to url: URL) throws {
        guard let handle = try? FileHandle(forWritingTo: url) else {
            XCTFail("expected file at \(url.path)")
            return
        }
        defer { try? handle.close() }
        handle.seekToEndOfFile()
        try handle.write(contentsOf: text.data(using: .utf8).unwrap())
    }

    private func setModificationDate(_ date: Date, for url: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    private func usageLine(
        messageID: String,
        requestID: String,
        timestamp: Date,
        model: String = "claude-opus-4-6",
        input: Int,
        output: Int = 5,
        cacheCreation: Int = 0,
        cacheCreation1h: Int = 0,
        cacheRead: Int = 0,
        speed: String? = nil,
        inferenceGeo: String? = nil,
        costUSD: Double? = nil
    ) throws -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var json: [String: Any] = [
            "type": "assistant",
            "timestamp": formatter.string(from: timestamp),
            "requestId": requestID,
            "message": [
                "id": messageID,
                "model": model,
                "usage": [
                    "input_tokens": input,
                    "output_tokens": output,
                    "cache_creation_input_tokens": cacheCreation,
                    "cache_read_input_tokens": cacheRead,
                ],
            ],
        ]
        if cacheCreation1h > 0 {
            var message = json["message"] as? [String: Any] ?? [:]
            var usage = message["usage"] as? [String: Any] ?? [:]
            usage["cache_creation"] = [
                "ephemeral_5m_input_tokens": max(0, cacheCreation - cacheCreation1h),
                "ephemeral_1h_input_tokens": cacheCreation1h,
            ]
            message["usage"] = usage
            json["message"] = message
        }
        if let speed {
            var message = json["message"] as? [String: Any] ?? [:]
            var usage = message["usage"] as? [String: Any] ?? [:]
            usage["speed"] = speed
            message["usage"] = usage
            json["message"] = message
        }
        if let inferenceGeo {
            var message = json["message"] as? [String: Any] ?? [:]
            var usage = message["usage"] as? [String: Any] ?? [:]
            usage["inference_geo"] = inferenceGeo
            message["usage"] = usage
            json["message"] = message
        }
        if let costUSD {
            json["costUSD"] = costUSD
        }
        let data = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        return String(data: data, encoding: .utf8).unwrap()
    }
}

private extension Optional {
    func unwrap(file: StaticString = #filePath, line: UInt = #line) -> Wrapped {
        guard let value = self else {
            XCTFail("unexpected nil", file: file, line: line)
            fatalError("unexpected nil")
        }
        return value
    }
}
