import Foundation
import SwiftData
import XCTest
@testable import simStock3

nonisolated private final class UpdateURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var responses: [String: (Int, Data)] = [:]
    nonisolated(unsafe) private static var paths: [String] = []
    nonisolated(unsafe) private static var delay: TimeInterval = 0
    nonisolated(unsafe) private static var pathDelays: [String: TimeInterval] = [:]

    static func configure(_ values: [String: (Int, String)], delay: TimeInterval = 0,
                          delays: [String: TimeInterval] = [:]) {
        lock.lock(); defer { lock.unlock() }
        responses = values.mapValues { ($0.0, Data($0.1.utf8)) }
        paths = []; self.delay = delay; pathDelays = delays
    }
    static var requestedPaths: [String] {
        lock.lock(); defer { lock.unlock() }; return paths
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        let path = request.url!.path
        Self.paths.append(path)
        let queryPath = path + "?" + (request.url!.query ?? "")
        let reply = Self.responses[queryPath] ?? Self.responses[path]
        let delay = Self.pathDelays[path] ?? Self.delay
        Self.lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [self] in
            guard let reply else {
                client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
                return
            }
            if reply.0 < 0 {
                client?.urlProtocol(self, didFailWithError: URLError(URLError.Code(rawValue: reply.0)))
                return
            }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: reply.0,
                httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply.1)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

/// Catch unexpected shared-session HTTP locally; this test must never contact a provider.
nonisolated private final class RemovedCompanyInfoNetworkGuard: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var requests: [URL] = []
    static func reset() { lock.lock(); defer { lock.unlock() }; requests = [] }
    static var urls: [URL] { lock.lock(); defer { lock.unlock() }; return requests }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        if let url = request.url { Self.requests.append(url) }
        Self.lock.unlock()
        client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
    }
    override func stopLoading() {}
}

@MainActor
final class ForegroundPriceUpdateTests: XCTestCase {
    private let calendarPath = "/holidaySchedule/holidaySchedule"
    private let ordinaryCalendar = "{\"stat\":\"ok\",\"queryYear\":2026,\"fields\":[\"日期\",\"名稱\",\"說明\"],\"data\":[[\"2026-01-01\",\"元旦\",\"\"]]}"
    private func date(_ value: String) -> Date {
        twDateTime.dateFromString(value, format: "yyyy/MM/dd HH:mm")!
    }
    private func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UpdateURLProtocol.self]
        return URLSession(configuration: config)
    }
    private func calendar(now: Date, age: TimeInterval = 0, year: Int = 2026,
                          session: URLSession) throws -> (TWSETradingCalendar, URL) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(TWSETradingCalendarSnapshot(version: 1, sourceURL: "mock", fetchedAt: now.addingTimeInterval(-age),
            year: year, entries: [])).write(to: file)
        return (TWSETradingCalendar(fileURL: file, session: session, clock: { now }), file)
    }
    private func fixture(calendar: TWSETradingCalendar, session: URLSession,
                         lastStockDay: String = "2026/10/02 13:30", storeURL: URL? = nil,
                         denseHistory: Bool = false) throws -> (ModelContainer, simObject, Stock) {
        let schema = Schema([Stock.self, Trade.self, MarketDay.self])
        let configuration = storeURL.map { ModelConfiguration(schema: schema, url: $0) }
            ?? ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: configuration)
        let context = container.mainContext
        // A valid market fixture uses real bounded calculation with sufficient
        // preparation, not two warmup rows that masquerade as an available phase.
        let firstMarket = date(denseHistory ? "2016/10/03 13:30" : "2025/10/01 13:30")
        let marketEnd = min(date(lastStockDay), date("2026/10/02 13:30"))
        var denseDates: [Date] = []
        if denseHistory {
            var day = firstMarket
            while day <= marketEnd {
                let weekday = twDateTime.calendar.component(.weekday, from: day)
                if weekday != 1 && weekday != 7 { denseDates.append(day) }
                day = twDateTime.calendar.date(byAdding: .day, value: 1, to: day)!
            }
        }
        let marketDates = Set((1...249).map {
            twDateTime.calendar.date(byAdding: .day, value: -$0, to: firstMarket)!
        } + [firstMarket, date("2026/10/02 13:30"), marketEnd] + denseDates)
        let market = MarketDataStore(modelContext: context)
        _ = try market.applyOfficialRecords(marketDates.sorted().map {
            .init(date: $0, open: 100, high: 101, low: 99, close: 100)
        })
        try market.rebuildPricePath()
        let stock = Stock(sId: "TEST", sName: "測試", group: "A",
            dateFirst: date(denseHistory ? "2016/10/03 00:00" : "2025/10/01 00:00"),
            dateStart: date(denseHistory ? "2017/10/03 00:00" : "2026/10/01 00:00"))
        context.insert(stock)
        let stockDates = denseHistory ? denseDates : [date("2025/10/01 13:30"), date(lastStockDay)]
        for value in stockDates {
            let trade = Trade(stock: stock, dateTime: value)
            trade.priceClose = 100; trade.priceOpen = 100; trade.priceHigh = 101; trade.priceLow = 99
            trade.dataSource = "TWSE"
            context.insert(trade)
        }
        // This sparse fixture explicitly represents already confirmed source
        // history; the product may not infer that claim from its two rows.
        for month in stock.unconfirmedHistoryMonths(through: date(lastStockDay)) {
            let next = twDateTime.calendar.date(byAdding: .month, value: 1, to: month)!
            try stock.confirmHistoryMonth(month, through: min(next.addingTimeInterval(-1), twDateTime.endOfDay(date(lastStockDay))))
        }
        stock.technicalStateVersion = Int(Technical.technicalRuleVersion.dropFirst())!
        stock.simulationStateVersion = Int(Technical.simulationRuleVersion.dropFirst())!
        try context.save()
        _ = try Technical(modelContext: context).recalculate(stock: stock,
            plan: .init(technical: .all, simulation: .all))
        return (container, simObject(modelContext: context, tradingCalendar: calendar, marketSession: session, marketRetryDelays: []), stock)
    }

    func testForegroundHistoricalReplayUsesSharedPlanAndPreservesRetainedRows() async throws {
        let now = date("2026/10/05 15:10"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let (container, sim, stock) = try fixture(calendar: calendar, session: session,
            storeURL: dir.appendingPathComponent("historical-replay.store"), denseHistory: true)
        defer { sim.tech.invalidateTimer(); withExtendedLifetime(container) {} }
        let context = container.mainContext
        let rows = try Trade.fetchCalculationWindow(in: context, for: stock)
        XCTAssertGreaterThan(rows.count, 2300)
        let target = rows[rows.count - 20]
        let oldPrice = target.priceClose
        let oldKd = target.tKdJ
        let retained = RetainedStockPresentation(stock: stock, trades: [rows.last!])
        stock.retainedPresentation = retained
        // Make a historical correction; existing durable dirty markers and
        // retained display must survive worker commit until batch publication.
        target.priceClose = oldPrice + 7
        target.priceHigh = max(target.priceHigh, target.priceClose)
        try sim.tech.persistDirtyState(for: stock, plan: .init(technical: .from(target.dateTime), simulation: .from(target.dateTime)))
        try context.save()
        let reads = OfficialPriceReadSession(context: context)
        reads.refreshChanges()
        XCTAssertTrue(PriceUpdateLease.acquire(context))
        defer { PriceUpdateLease.release(context) }
        let before = sim.tech.backgroundForegroundRecoveryCount
        _ = try await sim.tech.recoverOrMigrateRecalculationState(for: stock, readSession: reads,
            foregroundAsOf: now)
        XCTAssertEqual(sim.tech.backgroundForegroundRecoveryCount, before + 1)
        XCTAssertNil(stock.technicalDirtyFrom)
        XCTAssertNil(stock.simulationDirtyFrom)
        let dates = sim.tech.lastRecalculationTrace.technicalDates
        XCTAssertTrue(dates.contains(target.dateTime))
        let refreshed = try XCTUnwrap(Trade.fetch(in: context, for: stock, on: target.date))
        XCTAssertEqual(refreshed.priceClose, oldPrice + 7)
        let old = try XCTUnwrap(retained.presentedTrades([refreshed]).first { $0.date == target.date })
        XCTAssertEqual(old.priceClose, oldPrice)
        XCTAssertEqual(old.tKdJ, oldKd)
        XCTAssertGreaterThan(retained.capturedRowCount, 1)
        // The same plan, rerun in the established foreground context, must
        // yield identical derived values; this checks more than disappearance
        // of the pending markers, and keeps the old retained snapshot intact.
        let actual = try Trade.fetchCalculationWindow(in: context, for: stock).map {
            [$0.tKdJ, $0.tMa20, $0.tOsc, $0.simAmtBalance, $0.rollAmtProfit, $0.simQtyInventory]
        }
        stock.retainedPresentation = nil
        _ = try sim.tech.recalculate(stock: stock, plan: .init(technical: .all, simulation: .all))
        let control = try Trade.fetchCalculationWindow(in: context, for: stock).map {
            [$0.tKdJ, $0.tMa20, $0.tOsc, $0.simAmtBalance, $0.rollAmtProfit, $0.simQtyInventory]
        }
        XCTAssertEqual(actual, control)
    }

    // Explicit preparation only. The XCUITest uses this dedicated synthetic
    // database in a fresh copy, not the normal store or actual holdings.
    func testPrepareIsolatedForegroundUIResponseSeed() throws {
        guard ProcessInfo.processInfo.environment["SIMSTOCK_PREPARE_UI_RESPONSE"] == "1" else {
            throw XCTSkip("Explicit isolated fixture preparation only")
        }
        let dir = ForegroundPriceResponseFixtureData.directory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let seed = ForegroundPriceResponseFixtureData.seed
        precondition(!FileManager.default.fileExists(atPath: seed.path))
        let urlSession = session()
        let (calendar, file) = try calendar(now: ForegroundPriceResponseFixtureData.clock, session: urlSession)
        defer { try? FileManager.default.removeItem(at: file); urlSession.invalidateAndCancel() }
        let (container, _, first) = try fixture(calendar: calendar, session: urlSession, storeURL: seed, denseHistory: true)
        let context = container.mainContext
        first.sName = "丙測試"
        let originals = try Trade.fetch(in: context, for: first, ascending: true)
        for (id,name) in [("FAST","甲測試"),("SAME","乙測試")] {
            let stock = Stock(sId: id, sName: name, group: "A", dateFirst: first.dateFirst, dateStart: first.dateStart)
            context.insert(stock); stock.twseHistoryCoverage = first.twseHistoryCoverage
            stock.technicalStateVersion = first.technicalStateVersion
            stock.simulationStateVersion = first.simulationStateVersion
            for row in originals {
                let trade = Trade(stock: stock, dateTime: row.dateTime)
                trade.priceOpen = 100; trade.priceHigh = 101; trade.priceLow = 99; trade.priceClose = 100; trade.dataSource = "TWSE"
                context.insert(trade)
            }
            try context.save()
            _ = try Technical(modelContext: context).recalculate(stock: stock, plan: .init(technical: .all, simulation: .all))
        }
        try context.save()
        XCTAssertEqual(try Stock.fetchGrouped(in: context).count, 3)
        print("UI_PRICE_SEED rows=\(originals.count) path=\(seed.path)")
    }

    func testKnownWeekendCompleteInputsUseOneReadPerSourceAndNoNetworkOrLookupRebuild() async throws {
        let now = date("2026/10/04 10:00"), session = session()
        UpdateURLProtocol.configure([:])
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        for pass in 0..<2 { // The second foreground reuses confirmed unchanged inputs.
            var messages: [String] = []
            let result = await sim.updateTWSEPrices(stocks: [stock], asOf: now, onProgress: { messages.append($0) })
            XCTAssertFalse(messages.contains { $0.contains("確認交易日曆") })
            XCTAssertEqual(result.marketDayStatus, .closed)
            XCTAssertEqual(result.expectedCompletedTradingDay, date("2026/10/02 00:00"))
            XCTAssertEqual(result.requestedMonths, 0)
            XCTAssertEqual(result.market.requestedMonths, 0)
            XCTAssertTrue(result.market.isReadyForSimulation)
            XCTAssertTrue(result.realtimeBlockedStockIDs.isEmpty)
            XCTAssertEqual(result.timings.stockHistoryReads, pass == 0 ? 1 : 0)
            XCTAssertEqual(result.timings.marketHistoryReads, pass == 0 ? 1 : 0)
            XCTAssertEqual(result.timings.marketLookupReloads, 0)
        }
        XCTAssertTrue(UpdateURLProtocol.requestedPaths.isEmpty)
        XCTAssertEqual(try Trade.fetch(in: container.mainContext, for: stock).count, 2)
    }

    func testNovemberCalendarFailureThenAnnualRecoveryRunsEntireDailyPipelineWithoutDeletingHistory() async throws {
        let now = date("2026/11/16 09:14"), session = session()
        let (calendar, file) = try calendar(now: now, age: 3 * 86400, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, blocked, stock) = try fixture(calendar: calendar, session: session, lastStockDay: "2026/11/12 13:30")
        defer { blocked.tech.invalidateTimer(); withExtendedLifetime(container) {} }
        let originals = try Trade.fetch(in: container.mainContext, for: stock, ascending: true)
        let originalDates = originals.map(\.dateTime), originalPrices = originals.map(\.priceClose)
        let wrongYear = #"{"stat":"ok","queryYear":2027,"fields":["日期","名稱","說明"],"data":[["2027-01-01","元旦",""]]}"#
        UpdateURLProtocol.configure([calendarPath: (200, wrongYear)])
        let failed = await blocked.updateDailyPrices(stocks: [stock], clock: { now }, recheckYahooTradingDay: true)
        XCTAssertEqual(failed.twse.marketDayStatus, .unknown)
        XCTAssertEqual(failed.yahoo.requestedStocks, 0)
        XCTAssertTrue(failed.statusText.contains("Yahoo 尚未查詢（交易日待確認）"))
        XCTAssertEqual(UpdateURLProtocol.requestedPaths, [calendarPath])
        XCTAssertEqual(originals.map(\.dateTime), originalDates)
        XCTAssertEqual(originals.map(\.priceClose), originalPrices)
        XCTAssertEqual(try Trade.fetch(in: container.mainContext, for: stock).count, originals.count)
        XCTAssertNil(try MarketDay.fetchSameDay(as: now, in: container.mainContext))
        let retry = await blocked.updateDailyPrices(stocks: [stock], clock: { now }, recheckYahooTradingDay: true)
        XCTAssertEqual(retry.twse.timings.calendarRequests, 0)
        XCTAssertEqual(retry.yahoo.requestedStocks, 0)

        // Simulate a cold reopen with the same saved calendar and stock store.
        // Correct annual response now unblocks both official sources and Yahoo.
        let reopened = TWSETradingCalendar(fileURL: file, session: session, clock: { now })
        let sim = simObject(modelContext: container.mainContext, tradingCalendar: reopened,
                            marketSession: session, marketRetryDelays: [])
        defer { sim.tech.invalidateTimer() }
        UpdateURLProtocol.configure([
            calendarPath: (200, ordinaryCalendar),
            "/exchangeReport/STOCK_DAY": (200, #"{"stat":"OK","data":[["115/11/13","1000000","0","100","101","99","100","0","1"]]}"#),
            "/indicesReport/MI_5MINS_HIST?response=json&date=20261001": (200, #"{"stat":"OK","fields":["日期","開盤指數","最高指數","最低指數","收盤指數"],"data":[["115/10/02","100","101","99","100"]]}"#),
            "/indicesReport/MI_5MINS_HIST?response=json&date=20261101": (200, #"{"stat":"OK","fields":["日期","開盤指數","最高指數","最低指數","收盤指數"],"data":[["115/11/13","100","101","99","100"]]}"#),
            "/quote/TEST": (200, quote("2026/11/16 09:14", close: 105)),
            "/quote/^TWII": (200, quote("2026/11/16 09:14", market: true, close: 105))])
        let result = await sim.updateDailyPrices(stocks: [stock], clock: { now }, recheckYahooTradingDay: true)
        XCTAssertEqual(result.twse.marketDayStatus, .tradingDay)
        XCTAssertEqual(result.twse.expectedCompletedTradingDay, date("2026/11/13 00:00"))
        XCTAssertEqual(result.yahoo.updatedStocks, 1)
        XCTAssertTrue(result.yahoo.marketUpdated)
        XCTAssertEqual(result.twse.failedMonths, 0)
        XCTAssertEqual(result.twse.market.failedMonths, 0)
        XCTAssertTrue(result.twse.pendingCalculationStockIDs.isEmpty)
        XCTAssertNil(stock.technicalDirtyFrom)
        XCTAssertNil(stock.simulationDirtyFrom)
        XCTAssertEqual(try Trade.last(in: container.mainContext, for: stock)?.priceClose, 105)
        XCTAssertEqual(try MarketDay.fetchSameDay(as: now, in: container.mainContext)?.indexClose, 105)
        XCTAssertEqual(originals.map(\.dateTime), originalDates)
        XCTAssertEqual(originals.map(\.priceClose), originalPrices)
        let paths = UpdateURLProtocol.requestedPaths
        XCTAssertEqual(paths.first, calendarPath)
        let officialStock = try XCTUnwrap(paths.firstIndex(of: "/exchangeReport/STOCK_DAY"))
        let yahooStock = try XCTUnwrap(paths.firstIndex(of: "/quote/TEST"))
        let officialMarket = try XCTUnwrap(paths.firstIndex(of: "/indicesReport/MI_5MINS_HIST"))
        let yahooMarket = try XCTUnwrap(paths.firstIndex(of: "/quote/^TWII"))
        XCTAssertLessThan(officialStock, yahooStock)
        XCTAssertLessThan(yahooStock, officialMarket)
        XCTAssertLessThan(officialMarket, yahooMarket)
    }

    func testPersistentCompletedForegroundAvoidsHistoryScansAndP10AcrossPassesAndReopen() async throws {
        let now = date("2026/10/04 10:00"), session = session()
        UpdateURLProtocol.configure([:])
        let (calendar, file) = try calendar(now: now, session: session)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: directory)
            session.invalidateAndCancel()
        }
        let url = directory.appendingPathComponent("foreground.store")
        let (container, sim, stock) = try fixture(calendar: calendar, session: session, storeURL: url)
        let first = await sim.updateDailyPrices(stocks: [stock], clock: { now })
        XCTAssertEqual(first.twse.requestedMonths, 0)
        XCTAssertEqual(first.twse.timings.p10Executions, 0)
        for _ in 0..<3 {
            let next = await sim.updateDailyPrices(stocks: [stock], clock: { now })
            XCTAssertEqual(next.twse.timings.stockHistoryReads, 0)
            XCTAssertEqual(next.twse.timings.marketHistoryReads, 0)
            XCTAssertEqual(next.twse.timings.windowBuilds, 0)
            XCTAssertEqual(next.twse.timings.windowInputScans, 0)
            XCTAssertEqual(next.twse.timings.windowObservedRows, 0)
            XCTAssertEqual(next.twse.timings.p10Executions, 0)
            XCTAssertTrue(next.twse.calculatedStockIDs.isEmpty)
            XCTAssertFalse(next.twse.historyCoverageSaveFailed)
        }
        let schema = Schema([Stock.self, Trade.self, MarketDay.self])
        let reopened = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url))
        let other = simObject(modelContext: reopened.mainContext, tradingCalendar: calendar,
            marketSession: session, marketRetryDelays: [])
        let result = await other.updateDailyPrices(clock: { now })
        XCTAssertEqual(result.twse.timings.stockHistoryReads, 0)
        XCTAssertEqual(result.twse.timings.marketHistoryReads, 0)
        XCTAssertEqual(result.twse.timings.windowObservedRows, 0)
                XCTAssertEqual(result.twse.timings.windowInputScans, 0)
        XCTAssertEqual(result.twse.timings.p10Executions, 0)
        XCTAssertTrue(UpdateURLProtocol.requestedPaths.isEmpty)
        withExtendedLifetime((container, reopened)) {}
    }

    func testMissingOfficialStockStillRequestsAndFailureCannotBecomeComplete() async throws {
        let now = date("2026/10/04 10:00"), session = session()
        UpdateURLProtocol.configure(["/exchangeReport/STOCK_DAY": (200, "{\"stat\":\"not ready\"}")])
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session, lastStockDay: "2026/10/01 13:30")
        let yahoo = Trade(stock: stock, dateTime: date("2026/10/02 13:30"))
        yahoo.dataSource = "Yahoo"; yahoo.priceClose = 100
        container.mainContext.insert(yahoo); try container.mainContext.save()
        let result = await sim.updateTWSEPrices(stocks: [stock], asOf: now)
        XCTAssertEqual(result.requestedMonths, 1)
        XCTAssertEqual(result.failedMonths, 1)
        XCTAssertTrue(result.realtimeBlockedStockIDs.contains(stock.sId))
        XCTAssertEqual(UpdateURLProtocol.requestedPaths, ["/exchangeReport/STOCK_DAY"])
    }

    func testInvalidOfficialCloseCannotCertifyLatestSourceCoverage() async throws {
        let now = date("2026/10/04 10:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        let last = try XCTUnwrap(Trade.last(in: container.mainContext, for: stock))
        last.priceClose = 0
        UpdateURLProtocol.configure(["/exchangeReport/STOCK_DAY": (200, "{\"stat\":\"not ready\"}")])
        let result = await sim.updateTWSEPrices(stocks: [stock], asOf: now)
        XCTAssertEqual(result.requestedMonths, 1)
        XCTAssertEqual(result.failedMonths, 1)
        XCTAssertTrue(result.realtimeBlockedStockIDs.contains(stock.sId))
        XCTAssertFalse(result.statusText.contains("股價已是最新"))
    }

    func testExpiredCalendarIsRefreshedBeforePlanningNewTradingDay() async throws {
        let now = date("2026/10/04 16:00"), session = session()
        let special = "{\"stat\":\"ok\",\"queryYear\":2026,\"fields\":[\"日期\",\"名稱\",\"說明\"],\"data\":[[\"2026-10-04\",\"補行交易\",\"\"]]}"
        UpdateURLProtocol.configure([calendarPath: (200, special)])
        let (calendar, file) = try calendar(now: now, age: 86_401, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let decision = await calendar.decision(for: now)
        let completed = await calendar.latestCompletedTradingDay(asOf: now)
        XCTAssertEqual(decision.status, .tradingDay)
        XCTAssertEqual(decision.requestCount, 1)
        XCTAssertEqual(completed, date("2026/10/04 00:00"))
        XCTAssertEqual(UpdateURLProtocol.requestedPaths, [calendarPath])
    }

    func testExpiredCalendarFailureAndRetryThrottleRemainUnknown() async throws {
        let now = date("2026/10/04 10:00"), session = session()
        UpdateURLProtocol.configure([calendarPath: (503, "unavailable")])
        let (calendar, file) = try calendar(now: now, age: 86_401, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let failed = await calendar.decision(for: now)
        let retried = await calendar.decision(for: now)
        let completed = await calendar.latestCompletedTradingDay(asOf: now)
        XCTAssertNotNil(failed.refreshError)
        XCTAssertEqual(failed.status, .unknown)
        XCTAssertEqual(retried.status, .unknown)
        XCTAssertNil(completed)
        XCTAssertEqual(UpdateURLProtocol.requestedPaths, [calendarPath])
    }

    func testConcurrentCalendarCallersAwaitSameRefresh() async throws {
        let now = date("2026/10/04 10:00"), session = session()
        UpdateURLProtocol.configure([calendarPath: (200, ordinaryCalendar)], delay: 0.1)
        let (calendar, file) = try calendar(now: now, age: 86_401, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        async let first = calendar.decision(for: now)
        async let second = calendar.decision(for: now)
        let values = await [first, second]
        XCTAssertTrue(values.allSatisfy { $0.refreshed && $0.status == .closed })
        XCTAssertEqual(values.reduce(0) { $0 + $1.requestCount }, 1)
        XCTAssertEqual(UpdateURLProtocol.requestedPaths, [calendarPath])
    }

    func testCrossYearRefreshRejectsPreviousYearResponse() async throws {
        let now = date("2027/01/01 08:59"), session = session()
        UpdateURLProtocol.configure([calendarPath: (200, ordinaryCalendar)])
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let result = await calendar.decision(for: now)
        XCTAssertEqual(result.status, .unknown)
        XCTAssertNotNil(result.refreshError)
        let completed = await calendar.latestCompletedTradingDay(asOf: now)
        XCTAssertNil(completed)
    }

    func testReadSessionSeesDirtyAndVersionChangesAndInvalidatesInsertedRows() async throws {
        let now = date("2026/10/04 10:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        let reads = OfficialPriceReadSession(context: container.mainContext)
        XCTAssertTrue(sim.tech.stocksRequiringRecalculation(in: [stock], readSession: reads).isEmpty)
        stock.simulationDirtyFrom = date("2026/10/01 00:00")
        XCTAssertEqual(sim.tech.stocksRequiringRecalculation(in: [stock], readSession: reads).count, 1)
        stock.simulationDirtyFrom = nil; stock.simulationStateVersion = 0
        XCTAssertEqual(sim.tech.stocksRequiringRecalculation(in: [stock], readSession: reads).count, 1)
        XCTAssertEqual(reads.stockHistoryReads, 1)
        let trade = Trade(stock: stock, dateTime: now)
        container.mainContext.insert(trade)
        reads.invalidateStock(stock)
        XCTAssertEqual(try reads.stockTrades(stock).count, 3)
        XCTAssertEqual(reads.stockHistoryReads, 2)
        reads.invalidateAll()
        XCTAssertEqual(try reads.stockTrades(stock).count, 3)
        XCTAssertEqual(reads.stockHistoryReads, 3)
    }

    func testOfficialReadWindowCannotBorrowOutsideCoverageAndRekeysOnSettingChange() async throws {
        let now = date("2026/10/04 10:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, _, stock) = try fixture(calendar: calendar, session: session)
        let old = Trade(stock: stock, dateTime: date("2020/01/01 13:30"))
        old.dataSource = "TWSE"; old.priceClose = 50
        container.mainContext.insert(old); try container.mainContext.save()
        let reads = OfficialPriceReadSession(context: container.mainContext)
        XCTAssertEqual(try reads.stockTrades(stock).first?.dateTime, date("2025/10/01 13:30"))
        stock.dateStart = date("2027/10/01 00:00")
        XCTAssertEqual(try reads.stockTrades(stock).map(\.dateTime), [date("2026/10/02 13:30")])
        XCTAssertEqual(reads.stockHistoryReads, 2)
        XCTAssertEqual(try Trade.fetch(in: container.mainContext, for: stock).count, 3)
    }

    func testMarketRevisionInvalidatesCoverageAndDirtyFlagsWithoutStockRefetch() async throws {
        let now = date("2026/10/04 10:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        let reads = OfficialPriceReadSession(context: container.mainContext)
        let store = MarketDataStore(modelContext: container.mainContext, session: session)
        XCTAssertTrue(sim.tech.stocksRequiringRecalculation(in: [stock], readSession: reads).isEmpty)
        _ = try reads.marketDays()
        let record = MarketDataStore.Record(date: date("2026/10/02 13:30"), open: 100, high: 102, low: 99, close: 101)
        XCTAssertEqual(try store.applyOfficialRecords([record], readSession: reads), 1)
        let plan = try XCTUnwrap(store.inputPlan(stocks: [stock], through: date("2026/10/02 00:00"), readSession: reads))
        XCTAssertTrue(plan.requiresTechnicalRebuild)
        XCTAssertEqual(sim.tech.stocksRequiringRecalculation(in: [stock], readSession: reads).count, 1)
        XCTAssertEqual(reads.stockHistoryReads, 1)
        XCTAssertEqual(reads.marketHistoryReads, 2)
        XCTAssertEqual(try store.applyOfficialRecords([record], readSession: reads), 0)
        _ = try reads.marketDays()
        XCTAssertEqual(reads.marketHistoryReads, 2)
    }
    func testTaipeiCutoffsAndPreopenUseAbsoluteInstantsAcrossTimezones() async throws {
        let session = session()
        let now = date("2026/10/05 08:59")
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        // UTC 00:59 is Taipei 08:59, independently of the device timezone.
        let formatter = ISO8601DateFormatter()
        let utc = try XCTUnwrap(formatter.date(from: "2026-10-05T00:59:00Z"))
        XCTAssertEqual(utc, now)
        for (time, expected) in [("2026/10/05 08:59", "2026/10/02 00:00"),
                                 ("2026/10/05 09:00", "2026/10/02 00:00"),
                                 ("2026/10/05 15:34", "2026/10/02 00:00"),
                                 ("2026/10/05 15:35", "2026/10/05 00:00")] {
            let completed = await calendar.latestCompletedTradingDay(asOf: date(time))
            XCTAssertEqual(completed, date(expected))
        }
        XCTAssertFalse(DailyPriceUpdatePolicy.shouldRequestYahoo(marketStatus: .tradingDay,
            asOf: utc, hasOfficialDataForToday: false, lastSuccessfulCloseRefresh: nil,
            calendar: twDateTime.calendar))
        XCTAssertTrue(DailyPriceUpdatePolicy.shouldRequestYahoo(marketStatus: .tradingDay,
            asOf: utc.addingTimeInterval(60), hasOfficialDataForToday: false, lastSuccessfulCloseRefresh: nil,
            calendar: twDateTime.calendar))
    }

    func testLongHolidayAndMissingCalendarStayConservative() async throws {
        let snapshot = TWSETradingCalendarSnapshot(version: 1, sourceURL: "mock", fetchedAt: Date(), year: 2026,
            entries: ["1151005", "1151006"].map {
                TWSEHolidayEntry(name: "休市", date: $0, weekday: "", description: "")
            })
        XCTAssertEqual(TWSETradingCalendar.latestCompletedTradingDay(asOf: date("2026/10/06 16:00"),
            snapshot: snapshot), date("2026/10/02 00:00"))
        XCTAssertNil(TWSETradingCalendar.latestCompletedTradingDay(asOf: date("2026/10/06 16:00"), snapshot: nil))
    }

    func testExpiredCalendarReplansPipelineAfterHolidayCorrection() async throws {
        let now = date("2026/10/04 10:00"), session = session()
        let holiday = "{\"stat\":\"ok\",\"queryYear\":2026,\"fields\":[\"日期\",\"名稱\",\"說明\"],\"data\":[[\"2026-10-02\",\"休市\",\"\"]]}"
        UpdateURLProtocol.configure([calendarPath: (200, holiday)])
        let (calendar, file) = try calendar(now: now, age: 86_401, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session, lastStockDay: "2026/10/01 13:30")
        let result = await sim.updateTWSEPrices(stocks: [stock], asOf: now)
        XCTAssertEqual(result.expectedCompletedTradingDay, date("2026/10/01 00:00"))
        XCTAssertEqual(result.requestedMonths, 0)
        XCTAssertEqual(result.timings.calendarRequests, 1)
        XCTAssertEqual(UpdateURLProtocol.requestedPaths, [calendarPath])
        _ = container
    }

    func testNewStockIsNotHiddenByCompleteExistingStock() async throws {
        let now = date("2026/10/04 10:00"), session = session()
        UpdateURLProtocol.configure(["/exchangeReport/STOCK_DAY": (200, "{\"stat\":\"not ready\"}")])
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        let newStock = Stock(sId: "NEW", sName: "新股", group: "A", dateFirst: now, dateStart: now)
        container.mainContext.insert(newStock); try container.mainContext.save()
        let result = await sim.updateTWSEPrices(stocks: [stock, newStock], asOf: now)
        XCTAssertEqual(result.requestedMonths, 1)
        XCTAssertEqual(result.failedMonths, 1)
        XCTAssertTrue(result.realtimeBlockedStockIDs.contains("NEW"))
        XCTAssertEqual(UpdateURLProtocol.requestedPaths, ["/exchangeReport/STOCK_DAY"])
    }

    func testSuccessfulStockAppendInvalidatesReadSessionBeforeRecalculation() async throws {
        let now = date("2026/10/04 10:00"), session = session()
        // The published strict monthly parser requires change and trade-count
        // columns too. Keep this an append test, not a malformed-row fixture.
        let body = "{\"stat\":\"OK\",\"data\":[[\"115/10/02\",\"0\",\"0\",\"100\",\"101\",\"99\",\"100\",\"0\",\"0\"]]}"
        UpdateURLProtocol.configure(["/exchangeReport/STOCK_DAY": (200, body)])
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session, lastStockDay: "2026/10/01 13:30")
        let result = await sim.updateTWSEPrices(stocks: [stock], asOf: now)
        XCTAssertEqual(result.requestedMonths, 1)
        XCTAssertEqual(result.failedMonths, 0)
        XCTAssertEqual(result.timings.stockHistoryReads, 2)
        XCTAssertEqual(sim.tech.officialPriceRevision, 1)
        let latest = try XCTUnwrap(Trade.fetch(in: container.mainContext, for: stock, TWSE: true, ascending: false).first)
        XCTAssertEqual(latest.dateTime, date("2026/10/02 13:30"))
        XCTAssertNil(stock.technicalDirtyFrom)
        XCTAssertNil(stock.simulationDirtyFrom)
        let next = await sim.updateTWSEPrices(stocks: [stock], asOf: now)
        XCTAssertEqual(next.requestedMonths, 0)
        XCTAssertEqual(UpdateURLProtocol.requestedPaths, ["/exchangeReport/STOCK_DAY"])
    }

    func testPendingMarketRebuildRefreshesLookupOnceThenReusesIt() async throws {
        let now = date("2026/10/04 10:00"), session = session()
        UpdateURLProtocol.configure([:])
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        let day = try XCTUnwrap(MarketDay.fetchAll(in: container.mainContext).last)
        day.technicalStateVersion = 0
        let first = await sim.updateTWSEPrices(stocks: [stock], asOf: now)
        XCTAssertTrue(first.market.isReadyForSimulation)
        XCTAssertEqual(first.timings.marketLookupReloads, 1)
        let second = await sim.updateTWSEPrices(stocks: [stock], asOf: now)
        XCTAssertEqual(second.timings.marketLookupReloads, 0)
        XCTAssertTrue(UpdateURLProtocol.requestedPaths.isEmpty)
    }

    func testDailyWeekendPipelineSkipsYahooAndProducesDiagnostics() async throws {
        let now = date("2026/10/04 10:00"), session = session()
        UpdateURLProtocol.configure([:])
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        let result = await sim.updateDailyPrices(stocks: [stock], clock: { now })
        XCTAssertEqual(result.yahoo.requestedStocks, 0)
        XCTAssertFalse(result.yahoo.marketUpdated)
        XCTAssertEqual(result.twse.timings.calendarRequests, 0)
        XCTAssertEqual(result.twse.timings.stockHistoryReads, 1)
        XCTAssertGreaterThanOrEqual(result.twse.timings.totalSeconds, result.twse.timings.officialSeconds)
        XCTAssertTrue(UpdateURLProtocol.requestedPaths.isEmpty)
        _ = container
    }

    func testDiagnosticSnapshotRemainsCompatibleWithOlderSavedData() async throws {
        let snapshot = PriceUpdateDiagnosticSnapshot(completedAt: date("2026/10/04 10:00"), statusText: "test",
            expectedTradingDate: nil, marketStatus: "休市", twseRequestedMonths: 0, twseFailedMonths: 0, twsePendingHistoryMonths: nil,
            yahooRequestedStocks: 0, yahooUpdatedStocks: 0, yahooSuccessfulStocks: 0, yahooSkippedStocks: 0)
        let data = try JSONEncoder().encode(snapshot)
        XCTAssertNil(try JSONDecoder().decode(PriceUpdateDiagnosticSnapshot.self, from: data).timings)
        var updated = snapshot
        updated.timings = PriceUpdateTimings(calendarSeconds: 0.25, calendarRequests: 1, stockHistoryReads: 10)
        let roundTrip = try JSONDecoder().decode(PriceUpdateDiagnosticSnapshot.self, from: JSONEncoder().encode(updated))
        XCTAssertEqual(roundTrip.timings?.calendarRequests, 1)
        XCTAssertTrue(roundTrip.timings!.diagnosticText.contains("0.250s"))
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        for _ in 0..<400 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for isolated state transition")
    }

    func testExpiredWeekendPreflightUsesNoNetworkAndRejectsMissingOrDirtyInputs() async throws {
        let now = date("2026/10/04 10:00"), session = session()
        UpdateURLProtocol.configure([:])
        let (calendar, file) = try calendar(now: now, age: 90_000, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        let provisional = await sim.provisionalNoPriceWork(asOf: now)
        XCTAssertEqual(provisional?.expectedCompletedTradingDay, date("2026/10/02 00:00"))
        XCTAssertEqual(provisional?.stockHistoryReads, 1)
        XCTAssertEqual(provisional?.marketHistoryReads, 1)
        XCTAssertTrue(UpdateURLProtocol.requestedPaths.isEmpty)
        stock.simulationDirtyFrom = now
        let dirty = await sim.provisionalNoPriceWork(asOf: now)
        XCTAssertNil(dirty)
        stock.simulationDirtyFrom = nil
        let last = try XCTUnwrap(Trade.fetch(in: container.mainContext, for: stock, ascending: true).last)
        last.dataSource = "Yahoo"
        let missing = await sim.provisionalNoPriceWork(asOf: now)
        XCTAssertNil(missing)
        XCTAssertTrue(UpdateURLProtocol.requestedPaths.isEmpty)
    }

    func testProvisionalRejectsMarketHoursCrossYearAndFutureCache() async throws {
        let now = date("2026/10/05 08:59"), session = session()
        UpdateURLProtocol.configure([:])
        let (calendar, file) = try calendar(now: now, age: 90_000, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, _) = try fixture(calendar: calendar, session: session)
        defer { withExtendedLifetime(container) {} }
        let preopen = await sim.provisionalNoPriceWork(asOf: now)
        XCTAssertNotNil(preopen)
        for value in ["2026/10/05 09:00", "2026/10/05 15:34", "2026/10/05 15:35", "2027/01/01 08:00"] {
            let result = await sim.provisionalNoPriceWork(asOf: date(value))
            XCTAssertNil(result, value) // 15:35 now requires Monday official data.
        }
        let (future, futureFile) = try self.calendar(now: now, age: -60, session: session)
        defer { try? FileManager.default.removeItem(at: futureFile) }
        let futureResult = await future.provisionalSnapshot(for: now)
        XCTAssertNil(futureResult)
        let empty = TWSETradingCalendar(fileURL: file.appendingPathExtension("absent"), session: session, clock: { now })
        let emptyResult = await empty.provisionalSnapshot(for: now)
        XCTAssertNil(emptyResult)
        XCTAssertTrue(UpdateURLProtocol.requestedPaths.isEmpty)
    }

    func testBackgroundCalendarReleasesUIBeforeResponseThenConfirmsWithoutPrices() async throws {
        let now = date("2026/10/04 10:00"), session = session()
        UpdateURLProtocol.configure([calendarPath: (200, ordinaryCalendar)], delay: 0.3)
        let (calendar, file) = try calendar(now: now, age: 90_000, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        let ui = uiObject(modelContext: container.mainContext, priceCheckSimulation: sim,
                          priceCheckClock: { now })
        ui.startDailyPriceUpdate(stocks: [stock], allowProvisionalCalendar: true)
        try await waitUntil { ui.calendarConfirmation == .pending }
        XCTAssertFalse(ui.isUpdatingPrices)
        XCTAssertFalse(ui.isTradeOperationLocked)
        XCTAssertTrue(ui.priceUpdateMessage.contains("暫無更新"))
        XCTAssertFalse(ui.priceUpdateMessage.contains("已是最新"))
        try await waitUntil { ui.calendarConfirmation == .none && !ui.isUpdatingPrices }
        XCTAssertTrue(ui.priceUpdateMessage.contains("已是最新"))
        XCTAssertEqual(UpdateURLProtocol.requestedPaths, [calendarPath])
    }

    func testBackgroundFailureKeepsProvisionalUIAndDoesNotClaimCompletion() async throws {
        let now = date("2026/10/04 10:00"), session = session()
        UpdateURLProtocol.configure([calendarPath: (503, "unavailable")], delay: 0.2)
        let (calendar, file) = try calendar(now: now, age: 90_000, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        let ui = uiObject(modelContext: container.mainContext, priceCheckSimulation: sim,
                          priceCheckClock: { now })
        ui.startDailyPriceUpdate(stocks: [stock], allowProvisionalCalendar: true)
        try await waitUntil { ui.calendarConfirmation == .pending }
        XCTAssertFalse(ui.isUpdatingPrices)
        try await waitUntil { ui.calendarConfirmation == .failed }
        XCTAssertTrue(ui.priceUpdateMessage.contains("尚未確認"))
        XCTAssertFalse(ui.priceUpdateMessage.contains("已是最新"))
        XCTAssertEqual(UpdateURLProtocol.requestedPaths, [calendarPath])
    }

    func testManualCheckJoinsBackgroundRequestAndWaitsForConfirmation() async throws {
        let now = date("2026/10/04 10:00"), session = session()
        UpdateURLProtocol.configure([calendarPath: (200, ordinaryCalendar)], delay: 0.3)
        let (calendar, file) = try calendar(now: now, age: 90_000, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        let ui = uiObject(modelContext: container.mainContext, priceCheckSimulation: sim,
                          priceCheckClock: { now })
        ui.startDailyPriceUpdate(stocks: [stock], allowProvisionalCalendar: true)
        try await waitUntil { ui.calendarConfirmation == .pending && !UpdateURLProtocol.requestedPaths.isEmpty }
        ui.startDailyPriceUpdate(stocks: [stock])
        XCTAssertTrue(ui.isUpdatingPrices)
        try await waitUntil { !ui.isUpdatingPrices }
        XCTAssertTrue(ui.priceUpdateMessage.contains("已是最新"))
        XCTAssertEqual(UpdateURLProtocol.requestedPaths, [calendarPath])
    }

    func testBackgroundChangedCalendarReplansMissingOfficialData() async throws {
        let now = date("2026/10/04 16:00"), session = session()
        let special = "{\"stat\":\"ok\",\"queryYear\":2026,\"fields\":[\"日期\",\"名稱\",\"說明\"],\"data\":[[\"2026-10-04\",\"補行交易\",\"\"]]}"
        UpdateURLProtocol.configure([calendarPath: (200, special),
            "/exchangeReport/STOCK_DAY": (200, "{\"stat\":\"not ready\"}")], delay: 0.1)
        let (calendar, file) = try calendar(now: now, age: 90_000, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, _) = try fixture(calendar: calendar, session: session)
        defer { withExtendedLifetime(container) {} }
        let provisional = await sim.provisionalNoPriceWork(asOf: now)
        XCTAssertNotNil(provisional)
        let decision = await sim.tech.refreshTradingCalendar(for: now)
        XCTAssertEqual(decision.status, .tradingDay)
        let newCutoff = await sim.tech.latestCompletedTWSETradingDay(asOf: now)
        XCTAssertEqual(newCutoff, date("2026/10/04 00:00"))
        let stillProvisional = await sim.provisionalNoPriceWork(asOf: now)
        XCTAssertNil(stillProvisional)
        // The existing expired-calendar pipeline test covers the ensuing
        // official download. Here verify the changed cutoff creates real work.
        let progress = sim.officialUpdateProgress(stocks: sim.getStocks(), allGroupedStocks: sim.getStocks(), through: newCutoff)
        XCTAssertFalse(progress.subjects.isEmpty)
        XCTAssertEqual(UpdateURLProtocol.requestedPaths, [calendarPath])
    }

    func testDataChangedDuringBackgroundConfirmationIsRechecked() async throws {
        let now = date("2026/10/04 10:00"), session = session()
        UpdateURLProtocol.configure([calendarPath: (200, ordinaryCalendar),
            "/exchangeReport/STOCK_DAY": (200, "{\"stat\":\"not ready\"}")], delay: 0.2)
        let (calendar, file) = try calendar(now: now, age: 90_000, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        let ui = uiObject(modelContext: container.mainContext, priceCheckSimulation: sim,
                          priceCheckClock: { now })
        ui.startDailyPriceUpdate(stocks: [stock], allowProvisionalCalendar: true)
        try await waitUntil { ui.calendarConfirmation == .pending }
        let trades = try Trade.fetch(in: container.mainContext, for: stock, ascending: true)
        try XCTUnwrap(trades.last).dataSource = "Yahoo"
        try await waitUntil { UpdateURLProtocol.requestedPaths.contains("/exchangeReport/STOCK_DAY") }
        try await waitUntil { !ui.isUpdatingPrices }
        XCTAssertEqual(UpdateURLProtocol.requestedPaths.filter { $0 == calendarPath }.count, 1)
        XCTAssertTrue(ui.priceUpdateMessage.contains("部分下載完成"))
        XCTAssertTrue(ui.priceUpdateMessage.contains("Yahoo 無需查詢"))
    }

    func testRepeatedForegroundSharesBackgroundRequest() async throws {
        let now = date("2026/10/04 10:00"), session = session()
        UpdateURLProtocol.configure([calendarPath: (200, ordinaryCalendar)], delay: 0.3)
        let (calendar, file) = try calendar(now: now, age: 90_000, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        let ui = uiObject(modelContext: container.mainContext, priceCheckSimulation: sim,
                          priceCheckClock: { now })
        ui.startDailyPriceUpdate(stocks: [stock], allowProvisionalCalendar: true)
        try await waitUntil { ui.calendarConfirmation == .pending && !UpdateURLProtocol.requestedPaths.isEmpty }
        ui.startDailyPriceUpdate(stocks: [stock], allowProvisionalCalendar: true)
        try await waitUntil { ui.calendarConfirmation == .pending && !ui.isUpdatingPrices }
        try await waitUntil { ui.calendarConfirmation == .none && !ui.isUpdatingPrices }
        XCTAssertEqual(UpdateURLProtocol.requestedPaths, [calendarPath])
    }

    func testCalendarSuccessPersistsAndNextForegroundAndColdInstanceDoNotQueryOrShowRefresh() async throws {
        let now = date("2026/10/04 10:00"), session = session()
        UpdateURLProtocol.configure([calendarPath: (200, ordinaryCalendar)])
        let (calendar, file) = try calendar(now: now, age: 90_000, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        defer { withExtendedLifetime(container) {} }
        var firstMessages: [String] = []
        let first = await sim.updateTWSEPrices(stocks: [stock], asOf: now, onProgress: { firstMessages.append($0) })
        XCTAssertEqual(first.timings.calendarRequests, 1)
        XCTAssertTrue(firstMessages.contains { $0.contains("確認交易日曆") })
        let pending = await sim.provisionalNoPriceWork(asOf: now)
        XCTAssertNil(pending)
        var nextMessages: [String] = []
        let second = await sim.updateTWSEPrices(stocks: [stock], asOf: now, onProgress: { nextMessages.append($0) })
        XCTAssertEqual(second.timings.calendarRequests, 0)
        XCTAssertFalse(nextMessages.contains { $0.contains("確認交易日曆") })
        let reloaded = TWSETradingCalendar(fileURL: file, session: session, clock: { now })
        let needsWait = await reloaded.needsRefreshWait(for: now)
        XCTAssertFalse(needsWait)
        let cold = await reloaded.decision(for: now)
        XCTAssertEqual(cold.requestCount, 0)
        XCTAssertEqual(cold.status, .closed)
        XCTAssertEqual(UpdateURLProtocol.requestedPaths, [calendarPath])
    }

    func testFailedCalendarBackoffDoesNotPretendAnotherRefreshIsRunning() async throws {
        let now = date("2026/10/04 10:00"), session = session()
        UpdateURLProtocol.configure([calendarPath: (503, "unavailable")])
        let (calendar, file) = try calendar(now: now, age: 90_000, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let before = await calendar.needsRefreshWait(for: now)
        XCTAssertTrue(before)
        let first = await calendar.decision(for: now)
        XCTAssertEqual(first.status, .unknown)
        let throttled = await calendar.needsRefreshWait(for: now)
        XCTAssertFalse(throttled)
        let second = await calendar.decision(for: now)
        XCTAssertEqual(second.status, .unknown)
        XCTAssertEqual(second.requestCount, 0)
        XCTAssertEqual(UpdateURLProtocol.requestedPaths, [calendarPath])
    }


    func testHolidayFallbackFullRoundRepeatedForegroundRestartAndManualRecovery() async throws {
        let now = date("2026/10/05 10:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: file.appendingPathExtension("yahoo-pause.json"))
            session.invalidateAndCancel()
        }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        let trades = try Trade.fetch(in: container.mainContext, for: stock, ascending: true)
        let originalPrices = trades.map(\.priceClose)
        let originalDirty = stock.simulationDirtyFrom
        UpdateURLProtocol.configure([
            "/quote/TEST": (200, quote("2026/10/02 13:30")),
            "/quote/^TWII": (200, quote("2026/10/02 13:30", market: true))])
        let first = await sim.updateDailyPrices(stocks: [stock], clock: { now })
        XCTAssertTrue(first.yahoo.pausedForDay)
        XCTAssertFalse(first.yahoo.marketFailed)
        XCTAssertEqual(first.yahoo.requestedStocks, 1)
        XCTAssertEqual(UpdateURLProtocol.requestedPaths, ["/quote/TEST", "/quote/^TWII"])
        XCTAssertEqual(trades.map(\.priceClose), originalPrices)
        XCTAssertEqual(stock.simulationDirtyFrom, originalDirty)
        XCTAssertEqual(try Trade.fetch(in: container.mainContext, for: stock).count, 2)
        XCTAssertNil(try MarketDay.fetchSameDay(as: now, in: container.mainContext))
        for _ in 0..<3 {
            UpdateURLProtocol.configure([:])
            let resumed = await sim.updateDailyPrices(stocks: [stock], clock: { now.addingTimeInterval(30) })
            XCTAssertTrue(resumed.yahoo.pausedForDay)
            XCTAssertTrue(UpdateURLProtocol.requestedPaths.isEmpty)
        }
        let reopenedCalendar = TWSETradingCalendar(fileURL: file, session: session, clock: { now })
        let reopened = simObject(modelContext: container.mainContext, tradingCalendar: reopenedCalendar,
                                 marketSession: session, marketRetryDelays: [])
        let result = await reopened.updateDailyPrices(stocks: [stock], clock: { now })
        XCTAssertTrue(result.yahoo.pausedForDay)
        XCTAssertTrue(UpdateURLProtocol.requestedPaths.isEmpty)
        UpdateURLProtocol.configure([
            "/quote/TEST": (200, quote("2026/10/05 10:00")),
            "/quote/^TWII": (200, quote("2026/10/05 10:00", market: true))])
        let manual = await reopened.updateDailyPrices(stocks: [stock], clock: { now }, recheckYahooTradingDay: true)
        XCTAssertFalse(manual.yahoo.pausedForDay)
        XCTAssertEqual(manual.yahoo.updatedStocks, 1)
        XCTAssertTrue(manual.yahoo.marketUpdated)
    }

    func testHolidayFallbackAnyTodayQuotePreventsPauseInBothResponseOrders() async throws {
        let now = date("2026/10/05 10:00"), previous = date("2026/10/02 13:30")
        for todayFirst in [false, true] {
            let session = session()
            let (calendar, file) = try calendar(now: now, session: session)
            defer {
                try? FileManager.default.removeItem(at: file)
                try? FileManager.default.removeItem(at: file.appendingPathExtension("yahoo-pause.json"))
                session.invalidateAndCancel()
            }
            let (container, sim, first) = try fixture(calendar: calendar, session: session)
            defer { sim.tech.invalidateTimer() }
            let second = Stock(sId: "SECOND", sName: "第二檔", group: "A",
                dateFirst: date("2025/10/01 00:00"), dateStart: date("2026/10/01 00:00"))
            container.mainContext.insert(second)
            try container.mainContext.save()
            let timestamps = todayFirst
                ? ["2026/10/05 10:00", "2026/10/02 13:30"]
                : ["2026/10/02 13:30", "2026/10/05 10:00"]
            UpdateURLProtocol.configure([
                "/quote/TEST": (200, quote(timestamps[0])),
                "/quote/SECOND": (200, quote(timestamps[1])),
                "/quote/^TWII": (200, quote("2026/10/02 13:30", market: true))])
            let result = await sim.tech.updateYahooPrices(stocks: [first, second], asOf: now, rawPricesOnly: true)
            XCTAssertEqual(Set(UpdateURLProtocol.requestedPaths.prefix(2)), ["/quote/TEST", "/quote/SECOND"])
            XCTAssertEqual(UpdateURLProtocol.requestedPaths.last, "/quote/^TWII")
            XCTAssertEqual(result.quoteDates, todayFirst ? [now, previous] : [previous, now])
            XCTAssertEqual(result.requestedStocks, 2)
            XCTAssertEqual(result.updatedStocks, 1)
            XCTAssertFalse(result.pausedForDay)
            XCTAssertFalse(result.marketFailed)
            let paused = await calendar.isYahooPaused(asOf: now)
            XCTAssertFalse(paused)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.appendingPathExtension("yahoo-pause.json").path))
            withExtendedLifetime(container) {}
        }
    }

    func testNewStockExceptionAndOverlappingRequestsKeepOneBatch() async throws {
        let now = date("2026/10/05 10:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, first) = try fixture(calendar: calendar, session: session)
        defer { sim.tech.invalidateTimer() }
        UpdateURLProtocol.configure(["/quote/TEST": (200, quote("2026/10/05 10:00")),
                                     "/quote/^TWII": (200, quote("2026/10/05 10:00", market: true))])
        _ = await sim.updateDailyPrices(stocks: [first], clock: { now })
        let context = container.mainContext
        let second = Stock(sId: "SECOND", sName: "第二檔", group: "A", dateFirst: first.dateFirst, dateStart: first.dateStart)
        context.insert(second)
        second.twseHistoryCoverage = first.twseHistoryCoverage
        second.technicalStateVersion = first.technicalStateVersion
        second.simulationStateVersion = first.simulationStateVersion
        for original in try Trade.fetch(in: context, for: first, ascending: true) where original.dateTime < now {
            let trade = Trade(stock: second, dateTime: original.dateTime)
            trade.priceOpen = 100; trade.priceHigh = 101; trade.priceLow = 99; trade.priceClose = 100
            trade.dataSource = "TWSE"; context.insert(trade)
        }
        try context.save()
        sim.tech.yahooBatchSchedule.newlyAddedStockIDs.insert(second.sId)
        UpdateURLProtocol.configure(["/quote/SECOND": (200, quote("2026/10/05 10:00"))], delay: 0.05)
        let addition = Task { await sim.updateDailyPrices(stocks: [second], clock: { now.addingTimeInterval(30) }) }
        await Task.yield()
        let overlap = await sim.updateDailyPrices(stocks: [first], clock: { now.addingTimeInterval(30) })
        let result = await addition.value
        XCTAssertTrue(overlap.twse.wasInterrupted)
        XCTAssertEqual(result.yahoo.requestedStocks, 1)
        XCTAssertEqual(UpdateURLProtocol.requestedPaths, ["/quote/SECOND"])
        UpdateURLProtocol.configure([:])
        _ = await sim.updateDailyPrices(stocks: [first], clock: { now.addingTimeInterval(120) })
        XCTAssertTrue(UpdateURLProtocol.requestedPaths.isEmpty, "The addition resets the common cadence")
        sim.tech.yahooSchedulingIsForeground = false
        sim.tech.scheduleIntradayYahooUpdates([first, second], asOf: now.addingTimeInterval(120))
        XCTAssertFalse(sim.tech.hasScheduledPriceUpdate)
        sim.tech.yahooSchedulingIsForeground = true
        sim.tech.scheduleIntradayYahooUpdates([first, second], asOf: now.addingTimeInterval(120))
        XCTAssertTrue(sim.tech.hasScheduledPriceUpdate)
    }

    func testExistingForegroundEntryCatchesMissingCloseAtAllBoundaries() async throws {
        for time in ["13:30", "13:35", "15:35"] {
            let now = date("2026/10/05 " + time), session = session()
            let (calendar, file) = try calendar(now: now, session: session)
            defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
            let (container, sim, stock) = try fixture(calendar: calendar, session: session)
            let ui = uiObject(modelContext: container.mainContext, priceCheckSimulation: sim,
                              priceCheckClock: { now })
            defer { ui.cancelScheduledOfficialCloseUpdate(); sim.tech.invalidateTimer(); NotificationCenter.default.removeObserver(ui) }
            sim.tech.yahooBatchSchedule.finish(startedAt: date("2026/10/05 09:52"), endedAt: date("2026/10/05 09:52"))
            UpdateURLProtocol.configure(["/quote/TEST": (200, quote("2026/10/05 13:30")),
                                         "/quote/^TWII": (200, quote("2026/10/05 13:30", market: true))])
            ui.startDailyPriceUpdate(stocks: [stock])
            try await waitUntil { !ui.isUpdatingPrices }
            XCTAssertEqual(UpdateURLProtocol.requestedPaths.filter { $0.hasPrefix("/quote/") }.sorted(), ["/quote/TEST", "/quote/^TWII"], time)
            XCTAssertEqual(try Trade.last(in: container.mainContext, for: stock)?.dateTime, date("2026/10/05 13:30"))
            XCTAssertFalse(ui.priceUpdateMessage.contains("收盤行情尚待確認"))
            if time != "13:30" { XCTAssertFalse(sim.tech.hasScheduledPriceUpdate) }
            // Completed closing prices are not queried again, even after the batch expires.
            UpdateURLProtocol.configure([:])
            _ = await sim.updateDailyPrices(stocks: [stock], clock: { now.addingTimeInterval(121) }, allowsPostCloseCatchUp: true)
            XCTAssertFalse(UpdateURLProtocol.requestedPaths.contains { $0.hasPrefix("/quote/") })
            withExtendedLifetime(container) {}
        }
    }

    func testPostCloseScheduledEntryDoesNotBecomeForegroundCatchUp() async throws {
        let now = date("2026/10/05 15:35"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        let ui = uiObject(modelContext: container.mainContext, priceCheckSimulation: sim,
                          priceCheckClock: { now })
        defer { ui.cancelScheduledOfficialCloseUpdate(); sim.tech.invalidateTimer(); NotificationCenter.default.removeObserver(ui) }
        UpdateURLProtocol.configure([:])
        ui.startDailyPriceUpdate(stocks: [stock], isYahooTimerRequest: true)
        XCTAssertFalse(ui.isUpdatingPrices)
        XCTAssertTrue(UpdateURLProtocol.requestedPaths.isEmpty)
        // The existing official-close timer can run TWSE, including a queued
        // pass, but must not start Yahoo after the periodic cutoff.
        ui.startDailyPriceUpdate(stocks: [stock], allowsPostCloseCatchUp: false)
        ui.startDailyPriceUpdate(stocks: [stock], ensureFollowUpIfBusy: true, allowsPostCloseCatchUp: false)
        try await waitUntil { !ui.isUpdatingPrices }
        XCTAssertFalse(UpdateURLProtocol.requestedPaths.contains { $0.hasPrefix("/quote/") })
        XCTAssertTrue(ui.priceUpdateMessage.contains("收盤行情尚待確認"))
        UpdateURLProtocol.configure(["/quote/TEST": (200, quote("2026/10/05 13:30")),
                                     "/quote/^TWII": (200, quote("2026/10/05 13:30", market: true))])
        ui.startDailyPriceUpdate(stocks: [stock])
        try await waitUntil { !ui.isUpdatingPrices }
        XCTAssertEqual(UpdateURLProtocol.requestedPaths.filter { $0.hasPrefix("/quote/") }.count, 2)
        withExtendedLifetime(container) {}
    }

    func testMissingCloseStatusPreservesSourceFailure() {
        var yahoo = Technical.YahooUpdateSummary()
        yahoo.requestedStocks = 1
        yahoo.marketFailed = true
        let result = simObject.DailyPriceUpdateSummary(twse: .init(), yahoo: yahoo,
            pendingClosingStocks: 1, pendingClosingMarket: true)
        XCTAssertFalse(result.statusText.contains("已是最新"))
        XCTAssertTrue(result.statusText.contains("Yahoo 略過 1 檔"))
        XCTAssertTrue(result.statusText.contains("大盤當日指數查詢失敗"))
        XCTAssertTrue(result.hasIncompleteWork)
    }

    func testPostCloseIncompleteQuoteCooldownBackgroundAndManualRetry() async throws {
        let now = date("2026/10/05 15:13"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        defer { sim.tech.invalidateTimer() }
        UpdateURLProtocol.configure(["/quote/TEST": (200, quote("2026/10/05 09:52")),
                                     "/quote/^TWII": (200, quote("2026/10/05 09:49", market: true))])
        let first = await sim.updateDailyPrices(stocks: [stock], clock: { now }, allowsPostCloseCatchUp: true)
        XCTAssertEqual(first.pendingClosingStocks, 1)
        XCTAssertTrue(first.pendingClosingMarket)
        XCTAssertTrue(first.hasIncompleteWork)
        XCTAssertFalse(first.statusText.contains("已是最新"))
        XCTAssertTrue(first.statusText.contains("收盤行情尚待確認"))
        UpdateURLProtocol.configure([:])
        let second = await sim.updateDailyPrices(stocks: [stock], clock: { now.addingTimeInterval(60) }, allowsPostCloseCatchUp: true)
        XCTAssertTrue(UpdateURLProtocol.requestedPaths.isEmpty)
        XCTAssertFalse(second.statusText.contains("Yahoo 無需查詢"))
        XCTAssertFalse(sim.tech.hasScheduledPriceUpdate)
        sim.tech.yahooSchedulingIsForeground = false
        _ = await sim.updateDailyPrices(stocks: [stock], clock: { now.addingTimeInterval(121) }, allowsPostCloseCatchUp: true)
        XCTAssertTrue(UpdateURLProtocol.requestedPaths.isEmpty)
        XCTAssertEqual(sim.tech.yahooBatchSchedule.completedAt, now, "Background does not consume a batch")
        sim.tech.yahooSchedulingIsForeground = true
        UpdateURLProtocol.configure(["/quote/TEST": (200, quote("2026/10/05 13:33")),
                                     "/quote/^TWII": (200, quote("2026/10/05 13:30", market: true))])
        let manual = await sim.updateDailyPrices(stocks: [stock], clock: { now.addingTimeInterval(122) }, allowsPostCloseCatchUp: true)
        XCTAssertEqual(manual.pendingClosingStocks, 0)
        XCTAssertFalse(manual.pendingClosingMarket)
        withExtendedLifetime(container) {}
    }

    func testAutomaticBatchStopsStartingRequestsAtDeadline() async throws {
        let now = date("2026/10/05 13:34")
        let session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        defer { sim.tech.invalidateTimer() }
        UpdateURLProtocol.configure(["/quote/TEST": (200, quote("2026/10/05 13:30")),
                                     "/quote/^TWII": (200, quote("2026/10/05 13:30", market: true))])
        let result = await sim.updateDailyPrices(stocks: [stock], clock: {
            // The fake transport records the request when it actually starts.
            UpdateURLProtocol.requestedPaths.contains("/quote/TEST") ? self.date("2026/10/05 13:35") : now
        })
        XCTAssertEqual(result.yahoo.requestedStocks, 1)
        XCTAssertEqual(UpdateURLProtocol.requestedPaths, ["/quote/TEST"], "An in-flight request may finish; no new market request starts")
        XCTAssertFalse(sim.tech.hasScheduledPriceUpdate)
        withExtendedLifetime(container) {}
    }

    func testLegacyTimerUsesUnifiedCutoffWhenDailyPipelineIsInstalled() throws {
        let now = date("2026/10/05 13:34"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        defer { sim.tech.invalidateTimer() }
        sim.tech.automaticYahooUpdateRequest = { _ in }
        sim.tech.yahooBatchSchedule.finish(startedAt: now, endedAt: now)
        sim.tech.setupTimer([stock], timeInterval: 15, asOf: now)
        XCTAssertFalse(sim.tech.hasScheduledPriceUpdate, "Legacy completion cannot introduce a 15-second retry past the common deadline")
        sim.tech.yahooSchedulingIsForeground = false
        sim.tech.setupTimer([stock], timeInterval: 15, asOf: date("2026/10/05 10:00"))
        XCTAssertFalse(sim.tech.hasScheduledPriceUpdate)
        withExtendedLifetime(container) {}
    }

    func testUnifiedYahooClockCloseBoundariesAndFailedBatchCooldown() {
        var schedule = YahooBatchSchedule()
        let now = date("2026/10/05 13:29")
        schedule.finish(startedAt: now, endedAt: now.addingTimeInterval(20))
        XCTAssertFalse(schedule.isDue(at: now.addingTimeInterval(60), manual: false))
        XCTAssertEqual(schedule.nextDate(asOf: now.addingTimeInterval(60)), now.addingTimeInterval(90))
        XCTAssertTrue(schedule.isDue(at: now.addingTimeInterval(90), manual: false))
        schedule.finish(startedAt: now.addingTimeInterval(90), endedAt: now.addingTimeInterval(100))
        XCTAssertFalse(schedule.isDue(at: now.addingTimeInterval(219), manual: false))
        XCTAssertTrue(schedule.isDue(at: now.addingTimeInterval(220), manual: false))
        XCTAssertTrue(schedule.isDue(at: now.addingTimeInterval(101), manual: true))
        XCTAssertEqual(schedule.nextDate(asOf: now.addingTimeInterval(101)), now.addingTimeInterval(220))
        schedule.finish(startedAt: now.addingTimeInterval(220), endedAt: now.addingTimeInterval(250))
        XCTAssertNil(schedule.nextDate(asOf: now.addingTimeInterval(250)))
        XCTAssertFalse(schedule.isDue(at: date("2026/10/05 13:35"), manual: false))
        XCTAssertTrue(schedule.isDue(at: date("2026/10/05 13:35"), manual: true))
        XCTAssertTrue(schedule.isDue(at: date("2026/10/06 09:00"), manual: false))
    }

    func testUnifiedYahooFailureManualRetryAndClosingDeadline() async throws {
        let now = date("2026/10/05 13:29"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        defer { sim.tech.invalidateTimer() }
        UpdateURLProtocol.configure(["/quote/TEST": (503, "offline"), "/quote/^TWII": (503, "offline")])
        _ = await sim.updateDailyPrices(stocks: [stock], clock: { now })
        UpdateURLProtocol.configure([:])
        _ = await sim.updateDailyPrices(stocks: [stock], clock: { now.addingTimeInterval(20) })
        XCTAssertTrue(UpdateURLProtocol.requestedPaths.isEmpty, "Failure waits for the common round")
        UpdateURLProtocol.configure(["/quote/TEST": (200, quote("2026/10/05 13:29")),
                                     "/quote/^TWII": (200, quote("2026/10/05 13:30", market: true))])
        let close = await sim.updateDailyPrices(stocks: [stock], clock: { now.addingTimeInterval(90) })
        XCTAssertEqual(close.yahoo.requestedStocks, 1)
        XCTAssertTrue(close.yahoo.marketUpdated)
        UpdateURLProtocol.configure([:])
        _ = await sim.updateDailyPrices(stocks: [stock], clock: { now.addingTimeInterval(120) })
        XCTAssertTrue(UpdateURLProtocol.requestedPaths.isEmpty)
        UpdateURLProtocol.configure(["/quote/TEST": (200, quote("2026/10/05 13:29"))])
        let next = await sim.updateDailyPrices(stocks: [stock], clock: { now.addingTimeInterval(210) })
        XCTAssertEqual(next.yahoo.requestedStocks, 1)
        XCTAssertEqual(UpdateURLProtocol.requestedPaths, ["/quote/TEST"])
        UpdateURLProtocol.configure([:])
        _ = await sim.updateDailyPrices(stocks: [stock], clock: { self.date("2026/10/05 13:35") })
        XCTAssertTrue(UpdateURLProtocol.requestedPaths.isEmpty)
        XCTAssertFalse(sim.tech.hasScheduledPriceUpdate)
        UpdateURLProtocol.configure(["/quote/TEST": (200, quote("2026/10/05 13:33"))])
        let manual = await sim.updateDailyPrices(stocks: [stock], clock: { self.date("2026/10/05 13:35") },
                                                recheckYahooTradingDay: true)
        XCTAssertEqual(manual.yahoo.requestedStocks, 1)
        XCTAssertEqual(try Trade.last(in: container.mainContext, for: stock)?.dateTime, date("2026/10/05 13:33"))
    }

    func testDailyYahooTimerSurvivesMarketAndDeduplicatedForegroundResume() async throws {
        let now = date("2026/10/05 10:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        defer { sim.tech.invalidateTimer() }
        var lifecycle = PriceUpdateLifecycleGate()
        XCTAssertEqual(lifecycle.actionWhenReady(isSceneActive: true, hasStocks: true), .initial)
        for elapsed in [0.0, 30, 60, 120] {
            UpdateURLProtocol.configure([
                "/quote/TEST": (200, quote("2026/10/05 10:00")),
                "/quote/^TWII": (200, quote("2026/10/05 10:00", market: true))])
            let result = await sim.updateDailyPrices(stocks: [stock], clock: { now.addingTimeInterval(elapsed) })
            XCTAssertEqual(result.yahoo.requestedStocks, elapsed == 0 || elapsed == 120 ? 1 : 0)
            XCTAssertEqual(UpdateURLProtocol.requestedPaths.contains("/quote/^TWII"), elapsed == 0 || elapsed == 120)
            XCTAssertTrue(sim.tech.hasScheduledPriceUpdate)
            lifecycle.markBackground()
            XCTAssertEqual(lifecycle.actionWhenReady(isSceneActive: false, hasStocks: true), .none)
            XCTAssertEqual(lifecycle.actionWhenReady(isSceneActive: true, hasStocks: true), .resume)
            XCTAssertEqual(lifecycle.actionWhenReady(isSceneActive: true, hasStocks: true), .none)
        }
        _ = await sim.updateDailyPrices(stocks: [stock], clock: { self.date("2026/10/05 14:00") })
        XCTAssertFalse(sim.tech.hasScheduledPriceUpdate)
        withExtendedLifetime(container) {}
    }

    func testMarketOnlyYahooRefreshPreservesScheduledStockRefresh() async throws {
        let now = date("2026/10/05 10:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        defer { sim.tech.invalidateTimer() }
        sim.tech.setupTimer([stock], timeInterval: 3600)
        XCTAssertTrue(sim.tech.hasScheduledPriceUpdate)
        UpdateURLProtocol.configure(["/quote/^TWII": (200, quote("2026/10/05 10:00", market: true))])
        _ = await sim.tech.updateYahooPrices(stocks: [], updateMarket: true, asOf: now, rawPricesOnly: true)
        XCTAssertTrue(sim.tech.hasScheduledPriceUpdate)
        withExtendedLifetime(container) {}
    }

    func testYahooPauseDoesNotBlockRequiredRecalculationCallback() async throws {
        let now = date("2026/10/05 10:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: file.appendingPathExtension("yahoo-pause.json"))
            session.invalidateAndCancel()
        }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        try await calendar.setYahooPause(.init(day: twDateTime.startOfDay(now)))
        stock.simulationDirtyFrom = date("2026/10/01 00:00")
        try container.mainContext.save()
        var requested: [String] = []
        sim.tech.requiredDataRuleMigrationRequest = { requested = $0.map(\.sId) }
        UpdateURLProtocol.configure([:])
        _ = await sim.tech.updateYahooPrices(stocks: [stock], asOf: now)
        XCTAssertEqual(requested, [stock.sId])
        XCTAssertNotNil(stock.simulationDirtyFrom)
        XCTAssertTrue(UpdateURLProtocol.requestedPaths.isEmpty)
        withExtendedLifetime(container) {}
    }

    func testHolidayFallbackDoesNotConvertErrorsOrIndividualHaltToMarketClosure() async throws {
        let now = date("2026/10/05 10:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        _ = container
        let old = quote("2026/10/02 13:30")
        let oldIndex = quote("2026/10/02 13:30", market: true)
        let replies: [[String: (Int, String)]] = [
            ["/quote/TEST": (503, old), "/quote/^TWII": (200, oldIndex)],
            ["/quote/TEST": (200, old)], // Index transport failure.
            ["/quote/TEST": (200, old.replacingOccurrences(of: "100</span>", with: "--</span>")),
             "/quote/^TWII": (200, oldIndex)],
            ["/quote/TEST": (200, old), "/quote/^TWII": (200, "malformed")],
            ["/quote/TEST": (200, old), "/quote/^TWII": (200, quote("2026/10/05 10:00", market: true))]
        ]
        for reply in replies {
            UpdateURLProtocol.configure(reply)
            let result = await sim.updateDailyPrices(stocks: [stock], clock: { now })
            XCTAssertFalse(result.yahoo.pausedForDay)
            let paused = await calendar.isYahooPaused(asOf: now)
            XCTAssertFalse(paused)
            XCTAssertEqual(result.yahoo.updatedStocks, 0)
        }
        withExtendedLifetime(container) {}
    }

    private func quote(_ timestamp: String, market: Bool = false, close: Int = 100) -> String {
        (market ? "<title>加權指數(^TWII)</title>" : "<title>測試</title>")
            + "<time datetime=\"\(timestamp)\">"
            + [("開盤", 100), ("最高", 120), ("最低", 90), ("成交", close), ("總量", 1000)]
                .map { "<span>\($0.0)</span><span>\($0.1)</span>" }.joined()
    }

    /// Successful source completion accepts the available sequence without
    /// adding historical holidays or synthesizing missing market rows.
    func testCompletedSourcesBridgeExceptionalClosureWithoutChangingCalendar() async throws {
        let now = date("2026/10/27 10:00")
        for (closureIsIndependentlyConfirmed, yahooMarketAvailable, legacyReceipt) in [(false, true, false), (true, true, false), (false, false, false), (false, false, true)] {
            let session = session()
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
            var entries = [TWSEHolidayEntry(name: "補假", date: "1151026", weekday: "一", description: "fixture")]
            if closureIsIndependentlyConfirmed {
                entries.append(TWSEHolidayEntry(name: "全日休市", date: "1151023", weekday: "五", description: "independent fixture evidence"))
            }
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(TWSETradingCalendarSnapshot(version: 1, sourceURL: "mock", fetchedAt: now,
                year: 2026, entries: entries)).write(to: file)
            let calendar = TWSETradingCalendar(fileURL: file, session: session, clock: { now })
            defer {
                try? FileManager.default.removeItem(at: file)
                try? FileManager.default.removeItem(at: file.appendingPathExtension("yahoo-pause.json"))
                session.invalidateAndCancel()
            }
            try await calendar.setYahooPause(.init(day: date("2026/10/23 00:00")))
            let paused = await calendar.isYahooPaused(asOf: now)
            XCTAssertFalse(paused, "The approved same-day pause must not become historical calendar evidence")
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let storeURL = folder.appendingPathComponent("legacy.store")
            var (container, sim, stock) = try fixture(calendar: calendar, session: session,
                lastStockDay: "2026/10/22 13:30", storeURL: legacyReceipt ? storeURL : nil)
            defer { sim.tech.invalidateTimer(); withExtendedLifetime(container) {} }
            let market = MarketDataStore(modelContext: container.mainContext)
            _ = try market.applyOfficialRecords([.init(date: date("2026/10/22 13:30"),
                open: 100, high: 101, low: 99, close: 100)])
            try market.rebuildPricePath()
            _ = try await sim.tech.recoverOrMigrateRecalculationState(for: stock)
            XCTAssertNil(stock.simulationDirtyFrom)
            if legacyReceipt {
                let ledger = UpdateWorkLedger.shared(in: container.mainContext)
                ledger.refresh()
                let segment = date("2026/10/23 00:00"), completed = date("2026/10/24 10:00")
                ledger.rememberStockQuery(stock, segment: segment, checkedAt: completed)
                ledger.rememberMarketQuery(floor: try XCTUnwrap(MarketDataStore.requiredStartMonth(for: [stock])),
                    segment: segment, checkedAt: completed)
                try ledger.persist()
                sim.tech.invalidateTimer()
                let schema = Schema([Stock.self, Trade.self, MarketDay.self])
                container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: storeURL))
                stock = try XCTUnwrap(Stock.fetchGrouped(in: container.mainContext).first)
                sim = simObject(modelContext: container.mainContext, tradingCalendar: calendar,
                    marketSession: session, marketRetryDelays: [])
            }
            UpdateURLProtocol.configure([
                "/exchangeReport/STOCK_DAY": (200, "{\"stat\":\"OK\",\"data\":[[\"115/10/22\",\"1000000\",\"0\",\"100\",\"101\",\"99\",\"100\",\"0\",\"1\"]]}"),
                "/indicesReport/MI_5MINS_HIST": (200, "{\"stat\":\"OK\",\"fields\":[\"日期\",\"開盤指數\",\"最高指數\",\"最低指數\",\"收盤指數\"],\"data\":[[\"115/10/22\",\"100\",\"101\",\"99\",\"100\"]]}"),
                "/quote/TEST": (200, quote("2026/10/27 10:00")),
                "/quote/^TWII": (yahooMarketAvailable ? 200 : 503, quote("2026/10/27 10:00", market: true))])
            let result = await sim.updateDailyPrices(stocks: [stock], clock: { now })
            XCTAssertEqual(result.yahoo.updatedStocks, 1)
            XCTAssertEqual(result.twse.failedMonths, 0)
            XCTAssertEqual(result.twse.market.failedMonths, 0)
            XCTAssertNil(stock.technicalDirtyFrom)
            if closureIsIndependentlyConfirmed {
                XCTAssertEqual(result.twse.expectedCompletedTradingDay, date("2026/10/22 00:00"))
                XCTAssertTrue(result.yahoo.marketUpdated)
                XCTAssertNil(stock.simulationDirtyFrom)
                XCTAssertTrue(result.twse.pendingCalculationStockIDs.isEmpty)
            } else {
                XCTAssertEqual(result.twse.expectedCompletedTradingDay, date("2026/10/23 00:00"))
                XCTAssertEqual(result.twse.requestedMonths, legacyReceipt ? 0 : 1)
                XCTAssertEqual(result.twse.market.requestedMonths, legacyReceipt ? 0 : 1)
                XCTAssertEqual(result.yahoo.marketFailed, !yahooMarketAvailable)
                XCTAssertTrue(UpdateURLProtocol.requestedPaths.contains("/quote/^TWII"))
                XCTAssertNil(stock.simulationDirtyFrom)
                XCTAssertTrue(result.twse.pendingCalculationStockIDs.isEmpty)
                XCTAssertNil(try MarketDay.fetchSameDay(as: date("2026/10/23 00:00"), in: container.mainContext))
                if !yahooMarketAvailable {
                    XCTAssertEqual(try Trade.last(in: container.mainContext, for: stock)?.simMarketSourceDate, date("2026/10/22 13:30"))
                }
            }
        }
    }

    func testFailedMarketCheckStillSavesYahooRawWithoutClaimingCalculation() async throws {
        let now = date("2026/10/27 10:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session,
            lastStockDay: "2026/10/22 13:30")
        defer { sim.tech.invalidateTimer(); withExtendedLifetime(container) {} }
        UpdateURLProtocol.configure([
            "/exchangeReport/STOCK_DAY": (200, "{\"stat\":\"OK\",\"data\":[[\"115/10/22\",\"1000000\",\"0\",\"100\",\"101\",\"99\",\"100\",\"0\",\"1\"]]}"),
            "/indicesReport/MI_5MINS_HIST": (503, "unavailable"),
            "/quote/TEST": (200, quote("2026/10/27 10:00")),
            "/quote/^TWII": (200, quote("2026/10/27 10:00", market: true))])
        let result = await sim.updateDailyPrices(stocks: [stock], clock: { now })
        XCTAssertGreaterThan(result.twse.market.failedMonths, 0)
        XCTAssertFalse(result.yahoo.marketFailed, "Yahoo succeeded independently of TWSE")
        XCTAssertTrue(result.yahoo.marketCalculationDeferred)
        XCTAssertTrue(result.yahoo.marketUpdated)
        let raw = try XCTUnwrap(MarketDay.fetchSameDay(as: now, in: container.mainContext))
        XCTAssertFalse(raw.hasCurrentTechnicalValues)
        XCTAssertNotNil(stock.simulationDirtyFrom)
        XCTAssertNil(stock.technicalDirtyFrom)
    }

    func testAvailableSequenceRequiresCompletedScopedSourceAfterPublication() async throws {
        let now = date("2027/01/04 10:00"), session = session()
        let (calendar, file) = try calendar(now: now, year: 2027, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        defer { sim.tech.invalidateTimer(); withExtendedLifetime(container) {} }
        let reads = OfficialPriceReadSession(context: container.mainContext)
        let ledger = reads.ledger
        let segment = date("2026/12/31 00:00")
        let floor = try XCTUnwrap(MarketDataStore.requiredStartMonth(for: [stock]))
        ledger.rememberStockQuery(stock, segment: segment, checkedAt: now)
        XCTAssertTrue(ledger.hasCheckedStockSequence(stock, through: segment, asOf: now))
        XCTAssertFalse(ledger.hasCheckedMarketSequence(floor: floor, through: segment, asOf: now))
        for time in ["2026/12/31 15:34", "2027/01/04 10:01"] {
            ledger.rememberMarketQuery(floor: floor, segment: segment, checkedAt: date(time))
            XCTAssertFalse(ledger.hasCheckedMarketSequence(floor: floor, through: segment, asOf: now))
        }
        ledger.rememberMarketQuery(floor: floor, segment: segment, checkedAt: date("2026/12/31 15:35"))
        XCTAssertTrue(ledger.hasCheckedMarketSequence(floor: floor, through: segment, asOf: now))
        XCTAssertFalse(ledger.hasCheckedMarketSequence(floor: twDateTime.addMonths(-1, to: floor), through: segment, asOf: now))
        XCTAssertFalse(ledger.hasCheckedMarketSequence(floor: floor, through: date("2027/01/04 00:00"), asOf: now))
        ledger.beginMarketQuery(floor: floor, segment: segment, at: now)
        XCTAssertFalse(ledger.hasCheckedMarketSequence(floor: floor, through: segment, asOf: now))
        XCTAssertTrue(ledger.hasCheckedStockSequence(stock, through: segment, asOf: now))
    }

    func testIndexFailureDoesNotRepeatCompletedStocksAndUsesPreviousTradingDay() async throws {
        let now = date("2026/10/05 10:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        UpdateURLProtocol.configure(["/quote/TEST": (200, quote("2026/10/05 10:00"))])
        let first = await sim.updateDailyPrices(stocks: [stock], clock: { now })
        let latest = try XCTUnwrap(Trade.last(in: container.mainContext, for: stock))
        XCTAssertEqual(first.twse.requestedMonths, 0)
        XCTAssertEqual(first.yahoo.updatedStocks, 1)
        XCTAssertTrue(first.yahoo.marketFailed)
        XCTAssertTrue(latest.simMarketIsProvisional)
        XCTAssertEqual(latest.simMarketSourceDate, date("2026/10/02 13:30"))
        XCTAssertEqual(latest.provisionalMarketText, "暫算 · 沿用 2026/10/02 大盤")
        XCTAssertTrue(first.statusText.contains("1 檔暫算（沿用前一交易日大盤）"))
        XCTAssertNil(try MarketDay.fetchSameDay(as: now, in: container.mainContext))
        XCTAssertEqual(UpdateURLProtocol.requestedPaths.first, "/quote/TEST")
        UpdateURLProtocol.configure([:])
        let second = await sim.updateDailyPrices(stocks: [stock], clock: { now.addingTimeInterval(30) })
        XCTAssertEqual(second.twse.requestedMonths, 0)
        XCTAssertEqual(second.yahoo.requestedStocks, 0)
        XCTAssertFalse(UpdateURLProtocol.requestedPaths.contains("/exchangeReport/STOCK_DAY"))
        XCTAssertFalse(UpdateURLProtocol.requestedPaths.contains("/quote/TEST"))
        XCTAssertTrue(latest.simMarketIsProvisional)
        sim.tech.invalidateTimer()
    }

    func testColdResumeKeepsStockAndYahooCheckpointsAfterIndexFailure() async throws {
        let now = date("2026/10/05 10:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: file); try? FileManager.default.removeItem(at: folder); session.invalidateAndCancel() }
        let store = folder.appendingPathComponent("fixture.store")
        do {
            let (container, sim, stock) = try fixture(calendar: calendar, session: session, storeURL: store)
            UpdateURLProtocol.configure(["/quote/TEST": (200, quote("2026/10/05 10:00"))])
            let first = await sim.updateDailyPrices(stocks: [stock], clock: { now })
            XCTAssertEqual(first.yahoo.updatedStocks, 1)
            sim.tech.invalidateTimer()
            withExtendedLifetime(container) {}
        }
        let schema = Schema([Stock.self, Trade.self, MarketDay.self])
        let reopened = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: store))
        let stock = try XCTUnwrap(Stock.fetchGrouped(in: reopened.mainContext).first)
        let sim = simObject(modelContext: reopened.mainContext, tradingCalendar: calendar, marketSession: session, marketRetryDelays: [])
        UpdateURLProtocol.configure([:])
        let second = await sim.updateDailyPrices(stocks: [stock], clock: { now.addingTimeInterval(30) })
        XCTAssertEqual(second.twse.requestedMonths, 0)
        XCTAssertEqual(second.yahoo.requestedStocks, 0)
        XCTAssertEqual(stock.yahooCheckedAt, now)
        XCTAssertFalse(UpdateURLProtocol.requestedPaths.contains("/exchangeReport/STOCK_DAY"))
        XCTAssertTrue(try XCTUnwrap(Trade.last(in: reopened.mainContext, for: stock)).simMarketIsProvisional)
        sim.tech.invalidateTimer()
    }

    func testBothYahooFailuresKeepCompletedTWSEAndDoNotInventToday() async throws {
        let now = date("2026/10/05 10:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        for pass in 0..<2 {
            UpdateURLProtocol.configure([:])
            let result = await sim.updateDailyPrices(stocks: [stock], clock: { now })
            XCTAssertEqual(result.twse.requestedMonths, 0)
            XCTAssertEqual(result.yahoo.requestedStocks, pass == 0 ? 1 : 0)
            XCTAssertTrue(result.yahoo.successfulStockIDs.isEmpty)
            XCTAssertFalse(UpdateURLProtocol.requestedPaths.contains("/exchangeReport/STOCK_DAY"))
            XCTAssertEqual(try Trade.last(in: container.mainContext, for: stock)?.dateTime, date("2026/10/02 13:30"))
        }
        sim.tech.invalidateTimer()
    }

    func testTodayOfficialStockDoesNotRefetchWhenOfficialMarketAndYahooMarketFail() async throws {
        let now = date("2026/10/05 16:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session, lastStockDay: "2026/10/05 13:30")
        for _ in 0..<2 {
            UpdateURLProtocol.configure([:])
            let result = await sim.updateDailyPrices(stocks: [stock], clock: { now })
            XCTAssertEqual(result.twse.requestedMonths, 0)
            XCTAssertEqual(result.twse.market.failedMonths, 1)
            XCTAssertFalse(UpdateURLProtocol.requestedPaths.contains("/exchangeReport/STOCK_DAY"))
            XCTAssertFalse(UpdateURLProtocol.requestedPaths.contains("/quote/TEST"))
            XCTAssertTrue(try XCTUnwrap(Trade.last(in: container.mainContext, for: stock)).simMarketIsProvisional)
        }
        XCTAssertNil(try MarketDay.fetchSameDay(as: now, in: container.mainContext))
    }

    func testStockTWSEAndYahooSaveBeforeFailedMarketHistory() async throws {
        let now = date("2026/10/05 10:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session, lastStockDay: "2026/10/01 13:30")
        let context = container.mainContext
        let market = try XCTUnwrap(MarketDay.fetchSameDay(as: date("2026/10/02 13:30"), in: context))
        context.delete(market); try context.save()
        UpdateURLProtocol.configure([
            "/exchangeReport/STOCK_DAY": (200, "{\"stat\":\"OK\",\"data\":[[\"115/10/02\",\"1000000\",\"0\",\"100\",\"101\",\"99\",\"100\",\"0\",\"1\"]]}"),
            "/quote/TEST": (200, quote("2026/10/05 10:00"))])
        let first = await sim.updateDailyPrices(stocks: [stock], clock: { now })
        XCTAssertEqual(first.twse.requestedMonths, 1)
        XCTAssertEqual(first.yahoo.updatedStocks, 1)
        XCTAssertEqual(Array(UpdateURLProtocol.requestedPaths.prefix(3)),
                       ["/exchangeReport/STOCK_DAY", "/quote/TEST", "/indicesReport/MI_5MINS_HIST"])
        XCTAssertTrue(first.twse.realtimeBlockedStockIDs.contains(stock.sId))
        XCTAssertTrue(first.hasIncompleteWork)
        XCTAssertEqual(first.twse.market.failedMonths, 1)
        XCTAssertTrue(first.twse.pendingCalculationStockIDs.contains(stock.sId))
        XCTAssertTrue(first.statusText.contains("模擬待重算"))
        UpdateURLProtocol.configure([:])
        let second = await sim.updateDailyPrices(stocks: [stock], clock: { now })
        XCTAssertEqual(second.twse.requestedMonths, 0)
        XCTAssertFalse(UpdateURLProtocol.requestedPaths.contains("/exchangeReport/STOCK_DAY"))
        sim.tech.invalidateTimer()
    }

    func testPendingReplayRemainsInStatusBarWithoutTradeWarning() async throws {
        let now = date("2026/10/05 10:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        defer { withExtendedLifetime(container) {} }
        let context = container.mainContext
        let market = try XCTUnwrap(MarketDay.fetchSameDay(as: date("2026/10/02 13:30"), in: context))
        context.delete(market); try context.save()
        UpdateURLProtocol.configure(["/quote/TEST": (200, quote("2026/10/05 10:00"))])
        let ui = uiObject(modelContext: context, priceCheckSimulation: sim,
                          priceCheckClock: { now })
        ui.startDailyPriceUpdate(stocks: [stock])
        try await waitUntil { !ui.isUpdatingPrices }
        XCTAssertTrue(ui.priceUpdateMessage.contains("資料尚待補齊或重算；請按更新股價繼續。"))
        XCTAssertTrue(sim.tech.hasPendingDataRecalculation(in: [stock]))
        let latest = try XCTUnwrap(Trade.last(in: context, for: stock))
        XCTAssertEqual(twDateTime.startOfDay(latest.dateTime), twDateTime.startOfDay(now))
        XCTAssertNil(latest.provisionalMarketText)
        XCTAssertTrue(ui.simulationStatusMessage.isEmpty)
        XCTAssertFalse(ui.isTradeOperationLocked)
        sim.tech.invalidateTimer()
    }

    func testStockReplayWaitsForFinalMarketInputAndStillRunsAfterFailure() async throws {
        let now = date("2026/10/05 10:00")
        for marketStatus in [200, 503, URLError.timedOut.rawValue] {
            let marketAvailable = marketStatus == 200
            let session = session()
            let (calendar, file) = try calendar(now: now, session: session)
            defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
            let (container, sim, stock) = try fixture(calendar: calendar, session: session)
            defer { sim.tech.invalidateTimer(); withExtendedLifetime(container) {} }
            UpdateURLProtocol.configure([
                "/quote/TEST": (200, quote("2026/10/05 10:00")),
                "/quote/^TWII": (marketStatus, quote("2026/10/05 10:00", market: true))])
            var reachedMarket = false
            let result = await sim.updateTWSEPrices(stocks: [stock], asOf: now, clock: { now },
                allowsLiveFallback: true,
                onStockInputsSaved: { _ in
                    _ = await sim.tech.updateYahooPrices(stocks: [stock], updateMarket: false,
                        asOf: now, rawPricesOnly: true)
                }, onMarketInputsSaved: { ready in
                    reachedMarket = true
                    XCTAssertTrue(ready, "Market preparation must not depend on a preliminary stock replay")
                    XCTAssertNotNil(stock.technicalDirtyFrom, "Raw stock inputs must remain pending until the market phase")
                    XCTAssertNotNil(stock.simulationDirtyFrom)
                    XCTAssertNil(try? Trade.last(in: container.mainContext, for: stock)?.simMarketSourceDate,
                        "No provisional S should run between the two source phases")
                    let market = await sim.tech.updateYahooPrices(stocks: [], updateMarket: true,
                        asOf: now, rawPricesOnly: true, calculateMarketTechnical: ready)
                    return market.marketUpdated
                })
            XCTAssertTrue(reachedMarket)
            XCTAssertTrue(result.pendingCalculationStockIDs.isEmpty)
            XCTAssertNil(stock.technicalDirtyFrom)
            XCTAssertNil(stock.simulationDirtyFrom)
            XCTAssertEqual(sim.tech.lastRecalculationTrace.technicalDates.count, 1)
            XCTAssertEqual(sim.tech.lastRecalculationTrace.simulationDates.count, 1)
            let latest = try XCTUnwrap(Trade.last(in: container.mainContext, for: stock))
            XCTAssertEqual(latest.priceClose, 100, "P10 must restore the real quote")
            XCTAssertTrue(latest.simMarketIsProvisional, "Yahoo stock input remains provisional in either case")
            XCTAssertEqual(latest.simMarketSourceDate, date(marketAvailable ? "2026/10/05 13:30" : "2026/10/02 13:30"))
            XCTAssertEqual(sim.tech.p10ExecutionCount, 1)
        }
    }

    func testImmediateForegroundResumeReusesUnchangedInputsAndReplaysChangedMarket() async throws {
        let now = date("2026/10/05 10:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        defer { sim.tech.invalidateTimer(); withExtendedLifetime(container) {} }
        UpdateURLProtocol.configure([
            "/quote/TEST": (200, quote("2026/10/05 10:00")),
            "/quote/^TWII": (200, quote("2026/10/05 10:00", market: true))])
        _ = await sim.updateDailyPrices(stocks: [stock], clock: { now })
        let p10Before = sim.tech.p10ExecutionCount
        let latest = try XCTUnwrap(Trade.last(in: container.mainContext, for: stock))
        let values = [latest.rollAmtProfit, latest.simAmtBalance, latest.simQtyInventory, latest.tKdJ]
        for elapsed in [1.0, 30, 60, 90] {
            UpdateURLProtocol.configure(["/quote/^TWII": (elapsed == 90 ? 503 : 200, quote("2026/10/05 10:00", market: true))])
            var progress: [String] = []
            let result = await sim.updateDailyPrices(stocks: [stock], clock: { now.addingTimeInterval(elapsed) },
                onRecalculationProgress: { progress.append($0) })
            XCTAssertEqual(result.yahoo.requestedStocks, 0)
            XCTAssertFalse(result.yahoo.marketUpdated)
            XCTAssertFalse(result.yahoo.marketFailed)
            XCTAssertTrue(UpdateURLProtocol.requestedPaths.isEmpty)
            XCTAssertTrue(result.twse.calculatedStockIDs.isEmpty)
            XCTAssertTrue(progress.isEmpty)
            XCTAssertEqual(sim.tech.p10ExecutionCount, p10Before)
            XCTAssertEqual(values, [latest.rollAmtProfit, latest.simAmtBalance, latest.simQtyInventory, latest.tKdJ])
            XCTAssertTrue(sim.tech.hasScheduledPriceUpdate)
        }
        UpdateURLProtocol.configure(["/quote/TEST": (200, quote("2026/10/05 10:00")), "/quote/^TWII": (200, quote("2026/10/05 10:00", market: true, close: 110))])
        let changed = await sim.updateDailyPrices(stocks: [stock], clock: { now.addingTimeInterval(120) })
        XCTAssertEqual(changed.yahoo.requestedStocks, 1)
        XCTAssertTrue(changed.twse.calculatedStockIDs.contains(stock.sId))
        XCTAssertTrue(sim.tech.lastRecalculationTrace.technicalDates.isEmpty)
        XCTAssertEqual(sim.tech.lastRecalculationTrace.simulationDates, [latest.dateTime])
    }

    func testDeduplicatedForegroundStillRecoversManualSettingAndPendingInputs() async throws {
        let now = date("2026/10/05 10:00")
        for reason in ["manual", "settings", "pending", "twse", "market-time"] {
            let session = session()
            let (calendar, file) = try calendar(now: now, session: session)
            defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
            let (container, sim, stock) = try fixture(calendar: calendar, session: session)
            defer { sim.tech.invalidateTimer(); withExtendedLifetime(container) {} }
            UpdateURLProtocol.configure([
                "/quote/TEST": (200, quote("2026/10/05 10:00")),
                "/quote/^TWII": (200, quote("2026/10/05 10:00", market: true))])
            _ = await sim.updateDailyPrices(stocks: [stock], clock: { now })
            let latest = try XCTUnwrap(Trade.last(in: container.mainContext, for: stock))
            let writer = SimulationInputWriter(context: container.mainContext, technical: sim.tech)
            switch reason {
            case "manual": XCTAssertTrue(try writer.toggleReversal(latest))
            case "settings":
                _ = try writer.applySettings([stock], start: stock.dateStart,
                    money: stock.simMoneyBase + 1, investments: stock.simInvestAuto)
            case "pending":
                RecalculationInvalidation.simulation(stock, from: latest.dateTime)
                try container.mainContext.save()
            default: break
            }
            UpdateURLProtocol.configure([
                "/quote/TEST": (200, quote("2026/10/05 10:00")),
                "/quote/^TWII": (200, quote(reason == "market-time" ? "2026/10/05 10:01" : "2026/10/05 10:00", market: true)),
                "/exchangeReport/STOCK_DAY": (200, "{\"stat\":\"OK\",\"data\":[[\"115/10/02\",\"1000000\",\"0\",\"100\",\"110\",\"90\",\"105\",\"0\",\"1\"]]}")])
            let result = await sim.updateDailyPrices(stocks: [stock], clock: { now.addingTimeInterval(reason == "market-time" ? 120 : 61) },
                forceTWSECheck: reason == "twse")
            XCTAssertEqual(result.yahoo.requestedStocks, reason == "market-time" ? 1 : 0, reason)
            XCTAssertTrue(result.twse.calculatedStockIDs.contains(stock.sId), reason)
            XCTAssertFalse(sim.tech.lastRecalculationTrace.simulationDates.isEmpty, reason)
            XCTAssertNil(stock.simulationDirtyFrom, reason)
            if reason == "twse" {
                XCTAssertFalse(sim.tech.lastRecalculationTrace.technicalDates.isEmpty)
                XCTAssertTrue(UpdateURLProtocol.requestedPaths.contains("/exchangeReport/STOCK_DAY"))
            } else {
                XCTAssertTrue(sim.tech.lastRecalculationTrace.technicalDates.isEmpty, reason)
            }
        }
    }

    func testLateMarketQuoteRecalculatesUnchangedStockAndPreservesOriginalSourceDate() async throws {
        let now = date("2026/10/05 10:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        UpdateURLProtocol.configure(["/quote/TEST": (200, quote("2026/10/05 10:00"))])
        _ = await sim.updateDailyPrices(stocks: [stock], clock: { now })
        let latest = try XCTUnwrap(Trade.last(in: container.mainContext, for: stock))
        XCTAssertEqual(latest.simMarketSourceDate, date("2026/10/02 13:30"))
        UpdateURLProtocol.configure(["/quote/TEST": (200, quote("2026/10/05 10:00")), "/quote/^TWII": (200, quote("2026/10/05 10:01", market: true, close: 110))])
        let result = await sim.updateDailyPrices(stocks: [stock], clock: { now.addingTimeInterval(120) })
        XCTAssertTrue(result.yahoo.marketUpdated)
        XCTAssertEqual(result.yahoo.requestedStocks, 1)
        XCTAssertEqual(latest.simMarketSourceDate, date("2026/10/05 13:30"))
        XCTAssertEqual(latest.simMarketQuoteTime, date("2026/10/05 10:01"))
        XCTAssertNil(stock.simulationDirtyFrom)
        XCTAssertTrue(sim.tech.lastRecalculationTrace.simulationDates.contains(latest.dateTime))
        XCTAssertTrue(sim.tech.lastRecalculationTrace.technicalDates.isEmpty,
            "A market-only tick must not rewrite stock technical values")
        let expected = [latest.rollAmtProfit, latest.simAmtBalance, latest.simQtyInventory, latest.tKdJ]
        sim.tech.liveMarketContext = .init(asOf: now, previousTradingDay: date("2026/10/02 00:00"))
        _ = try sim.tech.recalculate(stock: stock, plan: RecalculationPlan(technical: .all, simulation: .all, resetDerivedSimulationState: true))
        sim.tech.liveMarketContext = nil
        XCTAssertEqual(expected, [latest.rollAmtProfit, latest.simAmtBalance, latest.simQtyInventory, latest.tKdJ])
        sim.tech.invalidateTimer()
    }

    func testOrdinaryIntradayPublishesFastStockBeforeSlowStockAndUsesNewMarket() async throws {
        try await verifyProgressiveNavigation(denseHistory: false)
    }

    func testDenseHistoryIntradayNavigationAndPresentationCache() async throws {
        try await verifyProgressiveNavigation(denseHistory: true)
    }

    private func verifyProgressiveNavigation(denseHistory: Bool) async throws {
        let now = date("2026/10/05 10:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Persistent synthetic store allows the same SwiftData journal-backed
        // historical-tail cache used in production to be exercised.
        let (container, sim, slow) = try fixture(calendar: calendar, session: session,
            storeURL: dir.appendingPathComponent("progressive.store"), denseHistory: denseHistory)
        defer { sim.tech.invalidateTimer(); withExtendedLifetime(container) {} }
        let context = container.mainContext
        func copyStock(_ id: String) throws -> Stock {
            let stock = Stock(sId: id, sName: id, group: "A", dateFirst: slow.dateFirst, dateStart: slow.dateStart)
            context.insert(stock)
            stock.twseHistoryCoverage = slow.twseHistoryCoverage
            stock.technicalStateVersion = slow.technicalStateVersion
            stock.simulationStateVersion = slow.simulationStateVersion
            for original in try Trade.fetch(in: context, for: slow, ascending: true) {
                let trade = Trade(stock: stock, dateTime: original.dateTime)
                trade.priceOpen = 100; trade.priceHigh = 101; trade.priceLow = 99; trade.priceClose = 100
                trade.dataSource = "TWSE"; context.insert(trade)
            }
            try context.save()
            if denseHistory {
                _ = try Technical(modelContext: context).recalculate(stock: stock,
                    plan: .init(technical: .all, simulation: .all))
            }
            return stock
        }
        let fast = try copyStock("FAST")
        let unchanged = try copyStock("SAME")
        let stocks = [slow, fast, unchanged]
        if denseHistory {
            let count = try Trade.fetch(in: context, for: slow).count
            XCTAssertGreaterThan(count, 2_300)
            print("PROGRESSIVE_DENSE_HISTORY perStockRows=\(count)")
        }
        UpdateURLProtocol.configure([
            "/quote/TEST": (200, quote("2026/10/05 10:00")),
            "/quote/FAST": (200, quote("2026/10/05 10:00")),
            "/quote/SAME": (200, quote("2026/10/05 10:00")),
            "/quote/^TWII": (200, quote("2026/10/05 10:00", market: true))])
        let initial = await sim.updateDailyPrices(stocks: stocks, clock: { now })
        XCTAssertEqual(initial.yahoo.requestedStocks, 3)
        XCTAssertTrue(initial.twse.pendingCalculationStockIDs.isEmpty)
        let ledger = UpdateWorkLedger.shared(in: context)
        let tailReads = ledger.scenarioTailReads
        let tailHits = ledger.scenarioTailHits
        let p10Count = sim.tech.p10ExecutionCount
        let workerCount = sim.tech.backgroundIntradayReplayCount
        let checkpointCount = sim.tech.ordinaryQuoteCheckpointCount
        let oldMarketTime = try XCTUnwrap(try Trade.last(in: context, for: unchanged)?.simMarketQuoteTime)
        let next = now.addingTimeInterval(130)
        UpdateURLProtocol.configure([
            "/quote/TEST": (200, quote("2026/10/05 10:02", close: 104)),
            "/quote/FAST": (200, quote("2026/10/05 10:02", close: 105)),
            "/quote/SAME": (200, quote("2026/10/05 10:00")),
            "/quote/^TWII": (200, quote("2026/10/05 10:02", market: true, close: 102))],
            delays: ["/quote/TEST": 2.8, "/quote/FAST": 0.05, "/quote/SAME": 0.1])
        let ui = uiObject(modelContext: context, priceCheckSimulation: sim, priceCheckClock: { next })
        NotificationCenter.default.removeObserver(ui)
        let navigation = StockListNavigation()
        navigation.selectStock(slow.sId)
        let heartbeat = Task { @MainActor in
            var largestGap: TimeInterval = 0
            var samples = 0
            var last = ProcessInfo.processInfo.systemUptime
            while ui.isUpdatingPrices && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(16))
                let now = ProcessInfo.processInfo.systemUptime
                largestGap = max(largestGap, now - last)
                if now - last > 0.08 {
                    print("PROGRESSIVE_GAP ms=\((now-last)*1000) progress=\(ui.priceUpdateMessage) sim=\(ui.simulationStatusMessage)")
                }
                last = now
                samples += 1
            }
            return (samples, largestGap)
        }
        ui.startDailyPriceUpdate(stocks: stocks)
        defer { heartbeat.cancel() }
        try await waitUntil { ui.hasRetainedPresentation(for: slow) && ui.hasRetainedPresentation(for: fast) }
        let fixtureReadStart = ProcessInfo.processInfo.systemUptime
        ui.storeOrderedTrades(try Trade.fetchCalculationWindow(in: context, for: slow), for: slow)
        ui.storeOrderedTrades(try Trade.fetchCalculationWindow(in: context, for: fast), for: fast)
        print("PROGRESSIVE_FIXTURE_READS ms=\((ProcessInfo.processInfo.systemUptime-fixtureReadStart)*1000)")

        let slowRevision = ui.orderedTradeCacheRevision(for: slow.sId)
        let fastRevision = ui.orderedTradeCacheRevision(for: fast.sId)
        try await waitUntil { !ui.hasRetainedPresentation(for: fast) && UpdateURLProtocol.requestedPaths.contains("/quote/FAST") }
        XCTAssertTrue(ui.isUpdatingPrices, "A fast stock must be published before the round finishes")
        XCTAssertEqual(ui.orderedTradeCacheRevision(for: slow.sId), slowRevision,
                       "Other stocks' publication must not trigger a full reload of the stock being viewed")
        XCTAssertNotNil(ui.cachedOrderedTrades(for: slow))
        XCTAssertGreaterThan(ui.orderedTradeCacheRevision(for: fast.sId), fastRevision)
        XCTAssertNil(ui.cachedOrderedTrades(for: fast))
        XCTAssertTrue(ui.hasRetainedPresentation(for: slow), "Slow stock must still show its old result")
        XCTAssertEqual(ui.latestVisibleTrade(for: fast)?.priceClose, 105)
        XCTAssertEqual(ui.latestVisibleTrade(for: slow)?.priceClose, 100)
        XCTAssertEqual(try Trade.last(in: context, for: fast)?.priceClose, 105)
        XCTAssertNil(fast.technicalDirtyFrom)
        XCTAssertNil(fast.simulationDirtyFrom)
        XCTAssertEqual(UpdateURLProtocol.requestedPaths.first, "/quote/^TWII")
        XCTAssertTrue(UpdateURLProtocol.requestedPaths.contains("/quote/TEST"), "HTTP requests remain parallel")
        // Invoke the same selection action used by the sidebar while the
        // slow stock is still downloading, and browse the completed result.
        navigation.selectStock(fast.sId)
        XCTAssertEqual(navigation.selectedStockID, fast.sId)
        XCTAssertEqual(navigation.singleColumnPath, [fast.sId])
        let fixtureRead2 = ProcessInfo.processInfo.systemUptime
        ui.storeOrderedTrades(try Trade.fetchCalculationWindow(in: context, for: fast), for: fast)
        print("PROGRESSIVE_FIXTURE_READ2 ms=\((ProcessInfo.processInfo.systemUptime-fixtureRead2)*1000)")
        let completedFastRevision = ui.orderedTradeCacheRevision(for: fast.sId)
        navigation.selectStock(slow.sId)
        XCTAssertEqual(navigation.selectedStockID, slow.sId)
        navigation.selectStock(fast.sId)
        XCTAssertEqual(navigation.selectedStockID, fast.sId)
        try await waitUntil { !ui.isUpdatingPrices }
        let (samples, largestGap) = await heartbeat.value
        print("PROGRESSIVE_MAIN_ACTOR_HEARTBEAT denseHistory=\(denseHistory) samples=\(samples) maxGapMs=\(largestGap * 1000)")
        XCTAssertGreaterThan(samples, 0)
        XCTAssertEqual(ui.orderedTradeCacheRevision(for: fast.sId), completedFastRevision,
                       "A completed stock must not reload at an unrelated publication or group completion")
        XCTAssertNotNil(ui.cachedOrderedTrades(for: fast))
        XCTAssertFalse(ui.hasRetainedPresentation(for: slow))
        XCTAssertFalse(ui.hasRetainedPresentation(for: unchanged))
        XCTAssertEqual(try Trade.last(in: context, for: slow)?.priceClose, 104)
        let same = try XCTUnwrap(Trade.last(in: context, for: unchanged))
        XCTAssertEqual(same.priceClose, 100)
        XCTAssertNotEqual(same.simMarketQuoteTime, oldMarketTime, "Changed market must replay unchanged stock")
        XCTAssertNil(unchanged.simulationDirtyFrom)
        XCTAssertEqual(sim.tech.yahooBatchSchedule.completedAt, next)
        XCTAssertEqual(sim.tech.p10ExecutionCount - p10Count, 3)
        print("PROGRESSIVE_BACKGROUND_REPLAYS \(sim.tech.backgroundIntradayReplayCount - workerCount)")
        print("PROGRESSIVE_NARROW_CHECKPOINTS \(sim.tech.ordinaryQuoteCheckpointCount - checkpointCount)")
        if denseHistory { XCTAssertEqual(sim.tech.backgroundIntradayReplayCount - workerCount, 3) }
        XCTAssertEqual(ledger.scenarioTailReads, tailReads, "The progressive round must not reread the saved historical tail")
        XCTAssertEqual(ledger.scenarioTailHits - tailHits, 3, "Every stock reuses its same-day tail")

        // A later interrupted round must keep its earlier published stock
        // coherent and never apply the outstanding slow replies.
        let third = next.addingTimeInterval(130)
        UpdateURLProtocol.configure([
            "/quote/TEST": (200, quote("2026/10/05 10:04", close: 107)),
            "/quote/FAST": (200, quote("2026/10/05 10:04", close: 106)),
            "/quote/SAME": (200, quote("2026/10/05 10:04", close: 108)),
            "/quote/^TWII": (200, quote("2026/10/05 10:04", market: true, close: 103))],
            delays: ["/quote/TEST": 2.8, "/quote/FAST": 0.05, "/quote/SAME": 2.8])
        XCTAssertTrue(ui.retainPriceUpdatePresentation(generation: 999))
        var completed: [String] = []
        let cancelled = await Task { @MainActor in
            await sim.updateDailyPrices(stocks: stocks, clock: { third }, onStockPublished: { stock in
                completed.append(stock.sId)
                ui.publishProgressiveStock(stock, generation: 999)
                withUnsafeCurrentTask { $0?.cancel() }
            })
        }.value
        XCTAssertTrue(cancelled.twse.wasInterrupted)
        XCTAssertEqual(completed, ["FAST"])
        XCTAssertEqual(ui.latestVisibleTrade(for: fast)?.priceClose, 106)
        XCTAssertFalse(ui.hasRetainedPresentation(for: fast))
        XCTAssertTrue(ui.hasRetainedPresentation(for: slow))
        XCTAssertEqual(try Trade.last(in: context, for: slow)?.priceClose, 104)
        XCTAssertNil(fast.simulationDirtyFrom)
        XCTAssertNotNil(slow.simulationDirtyFrom, "Unprocessed stock must retain shared-market recalculation debt.")
        XCTAssertTrue(cancelled.twse.pendingCalculationStockIDs.contains(slow.sId))
    }

    func testIndividualButtonAfterYahooBatchKeepsOtherStockAndNextRoundIntact() async throws {
        let now = date("2026/10/05 10:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, first) = try fixture(calendar: calendar, session: session)
        defer { sim.tech.invalidateTimer() }
        let context = container.mainContext
        let second = Stock(sId: "SECOND", sName: "第二檔", group: "A", dateFirst: first.dateFirst, dateStart: first.dateStart)
        context.insert(second)
        second.twseHistoryCoverage = first.twseHistoryCoverage
        second.technicalStateVersion = first.technicalStateVersion
        second.simulationStateVersion = first.simulationStateVersion
        for original in try Trade.fetch(in: context, for: first, ascending: true) {
            let trade = Trade(stock: second, dateTime: original.dateTime)
            trade.priceOpen = 100; trade.priceHigh = 101; trade.priceLow = 99; trade.priceClose = 100
            trade.dataSource = "TWSE"
            context.insert(trade)
        }
        try context.save()
        UpdateURLProtocol.configure([
            "/quote/TEST": (200, quote("2026/10/05 10:00")),
            "/quote/SECOND": (200, quote("2026/10/05 10:00")),
            "/quote/^TWII": (200, quote("2026/10/05 10:00", market: true))])
        let initial = await sim.updateDailyPrices(stocks: [first, second], clock: { now })
        XCTAssertEqual(initial.yahoo.requestedStocks, 2)
        let batchTime = sim.tech.yahooBatchSchedule.completedAt
        let hadTimer = sim.tech.hasScheduledPriceUpdate
        let dirtyDate = date("2026/10/05 00:00")
        second.simulationDirtyFrom = dirtyDate
        try context.save()
        let secondTrade = try XCTUnwrap(Trade.last(in: context, for: second))
        let before = secondTrade.priceClose
        UpdateURLProtocol.configure([
            "/exchangeReport/STOCK_DAY": (200, #"{"stat":"OK","data":[["115/10/02","1000000","0","100","101","99","100","0","1"]]}"#),
            "/quote/TEST": (200, quote("2026/10/05 10:01", close: 104))])
        let ui = uiObject(modelContext: context, priceCheckSimulation: sim,
                          priceCheckClock: { now.addingTimeInterval(60) })
        NotificationCenter.default.removeObserver(ui)
        ui.startIndividualPriceUpdate(stock: first)
        XCTAssertTrue(ui.isUpdatingPrices)
        try await waitUntil { !ui.isUpdatingPrices }
        XCTAssertEqual(UpdateURLProtocol.requestedPaths, ["/exchangeReport/STOCK_DAY", "/quote/TEST"])
        XCTAssertEqual(try Trade.last(in: context, for: first)?.priceClose, 104)
        XCTAssertNil(first.technicalDirtyFrom)
        XCTAssertNil(first.simulationDirtyFrom)
        XCTAssertEqual(secondTrade.priceClose, before)
        XCTAssertEqual(second.simulationDirtyFrom, dirtyDate)
        XCTAssertEqual(sim.tech.yahooBatchSchedule.completedAt, batchTime)
        XCTAssertEqual(sim.tech.hasScheduledPriceUpdate, hadTimer)
        XCTAssertTrue(ui.priceUpdateMessage.hasPrefix("TEST 測試："))
        XCTAssertFalse(ui.priceUpdateMessage.contains("第二檔"))

        UpdateURLProtocol.configure([
            "/quote/TEST": (200, quote("2026/10/05 10:02")),
            "/quote/SECOND": (200, quote("2026/10/05 10:02")),
            "/quote/^TWII": (200, quote("2026/10/05 10:02", market: true))])
        let next = await sim.updateDailyPrices(stocks: [first, second], clock: { now.addingTimeInterval(120) })
        XCTAssertEqual(next.yahoo.requestedStocks, 2)
        XCTAssertTrue(UpdateURLProtocol.requestedPaths.contains("/quote/SECOND"))
        XCTAssertNil(second.simulationDirtyFrom)
    }

    func testIndividualRefreshUsesPriorMarketWithoutFetchingAgain() async throws {
        let now = date("2026/10/05 10:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        UpdateURLProtocol.configure([
            "/exchangeReport/STOCK_DAY": (200, #"{"stat":"OK","data":[["115/10/02","1000000","0","100","101","99","100","0","1"]]}"#),
            "/quote/TEST": (200, quote("2026/10/05 10:00"))])
        let result = await sim.updateDailyPrices(stocks: [stock], clock: { now }, forceTWSECheck: true,
                                               confinesStockScope: true)
        XCTAssertEqual(UpdateURLProtocol.requestedPaths, ["/exchangeReport/STOCK_DAY", "/quote/TEST"])
        XCTAssertEqual(result.twse.previousMarketStockIDs, [stock.sId])
        XCTAssertEqual(try Trade.last(in: container.mainContext, for: stock)?.simMarketSourceDate,
                       date("2026/10/02 13:30"))
        XCTAssertNil(stock.simulationDirtyFrom)
    }

    func testIndividualRefreshCompletesAvailableWorkWithMissingMarket() async throws {
        let now = date("2026/10/05 10:00")
        for marketAvailable in [true, false] {
            let session = session()
            let (calendar, file) = try calendar(now: now, session: session)
            defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
            let (container, sim, stock) = try fixture(calendar: calendar, session: session)
            try lagMarket(container.mainContext)
            // Keep a real opening day for October so the recovery only needs
            // this month; a different-month payload is rejected by design.
            let market = MarketDataStore(modelContext: container.mainContext)
            _ = try market.applyOfficialRecords([
                .init(date: date("2026/10/01 13:30"), open: 100, high: 101, low: 99, close: 100)
            ])
            try market.rebuildPricePath()
            var responses: [String: (Int, String)] = [
                "/exchangeReport/STOCK_DAY": (200, #"{"stat":"OK","data":[["115/10/02","1000000","0","100","101","99","100","0","1"]]}"#),
                "/quote/TEST": (200, quote("2026/10/05 10:00", close: 104))]
            if marketAvailable {
                responses["/indicesReport/MI_5MINS_HIST"] = (200,
                    segmentMarketResponse.replacingOccurrences(of: "115/10/01", with: "115/10/02"))
            } else {
                responses["/indicesReport/MI_5MINS_HIST"] = (503, "unavailable")
                responses["/quote/^TWII"] = (503, "unavailable")
            }
            UpdateURLProtocol.configure(responses)
            let result = await sim.updateDailyPrices(stocks: [stock], clock: { now },
                recheckYahooTradingDay: true, forceTWSECheck: true, confinesStockScope: true)
            XCTAssertEqual(result.twse.market.requestedMonths, 1)
            XCTAssertEqual(try Trade.last(in: container.mainContext, for: stock)?.priceClose, 104)
            XCTAssertNil(stock.technicalDirtyFrom)
            if marketAvailable {
                XCTAssertFalse(UpdateURLProtocol.requestedPaths.contains("/quote/^TWII"))
                XCTAssertNil(stock.simulationDirtyFrom)
                XCTAssertTrue(result.twse.provisionalStockIDs.contains(stock.sId))
            } else {
                XCTAssertTrue(result.yahoo.marketFailed)
                XCTAssertNotNil(stock.simulationDirtyFrom)
                XCTAssertTrue(result.hasIncompleteWork)
            }
            XCTAssertNil(sim.tech.yahooBatchSchedule.completedAt)
        }
    }

    func testSingleStockUpdateRecalculatesOtherStocksWhenSharedMarketArrives() async throws {
        let now = date("2026/10/05 10:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, first) = try fixture(calendar: calendar, session: session)
        let context = container.mainContext
        let second = Stock(sId: "SECOND", sName: "第二檔", group: "A", dateFirst: first.dateFirst, dateStart: first.dateStart)
        context.insert(second)
        second.twseHistoryCoverage = first.twseHistoryCoverage
        second.technicalStateVersion = first.technicalStateVersion
        second.simulationStateVersion = first.simulationStateVersion
        for original in try Trade.fetch(in: context, for: first, ascending: true) {
            let trade = Trade(stock: second, dateTime: original.dateTime)
            trade.priceOpen = 100; trade.priceHigh = 101; trade.priceLow = 99; trade.priceClose = 100
            context.insert(trade)
        }
        try context.save()
        UpdateURLProtocol.configure([
            "/quote/TEST": (200, quote("2026/10/05 10:00")),
            "/quote/SECOND": (200, quote("2026/10/05 10:00"))])
        _ = await sim.updateDailyPrices(stocks: [first, second], clock: { now })
        let secondTrade = try XCTUnwrap(Trade.last(in: context, for: second))
        XCTAssertEqual(secondTrade.simMarketSourceDate, date("2026/10/02 13:30"))
        UpdateURLProtocol.configure(["/quote/TEST": (200, quote("2026/10/05 10:00")), "/quote/SECOND": (200, quote("2026/10/05 10:00")), "/quote/^TWII": (200, quote("2026/10/05 10:01", market: true, close: 110))])
        let ui = uiObject(modelContext: context)
        NotificationCenter.default.removeObserver(ui)
        ui.retainPriceUpdatePresentation(generation: 1)
        let previousSource = ui.latestVisibleTrade(for: second)?.simMarketSourceDate
        var replayMessages: [String] = []
        let result = await sim.updateDailyPrices(stocks: [first], clock: { now.addingTimeInterval(120) },
            onRecalculationProgress: {
                replayMessages.append($0)
                XCTAssertEqual(ui.latestVisibleTrade(for: second)?.simMarketSourceDate, previousSource)
                XCTAssertFalse(ui.canEditTrade(ui.latestVisibleTrade(for: second)!))
            })
        ui.publishPriceUpdatePresentation(generation: 1, interrupted: result.twse.wasInterrupted,
            failedStockIDs: result.twse.pendingCalculationStockIDs)
        XCTAssertFalse(ui.hasRetainedPresentation(for: second))
        XCTAssertTrue(replayMessages.contains { $0.hasPrefix("1/2 ") })
        XCTAssertTrue(replayMessages.contains { $0.hasPrefix("2/2 ") })
        XCTAssertTrue(replayMessages.allSatisfy { $0.hasPrefix("1/2 ") || $0.hasPrefix("2/2 ") },
            "The late shared input must use the actual two-stock replay denominator")
        XCTAssertTrue(result.yahoo.marketUpdated)
        XCTAssertEqual(result.twse.requestedMonths, 0)
        XCTAssertEqual(result.yahoo.requestedStocks, 2)
        XCTAssertEqual(secondTrade.simMarketSourceDate, date("2026/10/05 13:30"))
        XCTAssertEqual(secondTrade.simMarketQuoteTime, date("2026/10/05 10:01"))
        XCTAssertNil(second.simulationDirtyFrom)
        XCTAssertFalse(UpdateURLProtocol.requestedPaths.contains("/exchangeReport/STOCK_DAY"))
        sim.tech.invalidateTimer()
    }

    func testUnpublishedTodayOfficialCloseStillAllowsProvisionalUsingCompletePriorInputs() async throws {
        let now = date("2026/10/05 16:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        UpdateURLProtocol.configure(["/quote/TEST": (200, quote("2026/10/05 13:30", close: 110))])
        let result = await sim.updateDailyPrices(stocks: [stock], clock: { now }, recheckYahooTradingDay: true)
        XCTAssertEqual(result.twse.requestedMonths, 1)
        XCTAssertEqual(result.twse.failedMonths, 1)
        XCTAssertTrue(result.twse.forwardFailedStockIDs.contains(stock.sId))
        XCTAssertTrue(result.twse.realtimeBlockedStockIDs.isEmpty)
        let latest = try XCTUnwrap(Trade.last(in: container.mainContext, for: stock))
        XCTAssertTrue(latest.simMarketIsProvisional)
        XCTAssertEqual(latest.simMarketSourceDate, date("2026/10/02 13:30"))
        XCTAssertEqual(latest.priceClose, 110)
        XCTAssertNil(stock.simulationDirtyFrom)
        XCTAssertNil(try MarketDay.fetchSameDay(as: now, in: container.mainContext))
        sim.tech.invalidateTimer()
    }

    func testOldQuoteCannotMarkCloseCompleteOrOverwriteNewerPrice() async throws {
        let now = date("2026/10/05 13:40"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        UpdateURLProtocol.configure(["/quote/TEST": (200, quote("2026/10/05 13:20"))])
        _ = await sim.updateDailyPrices(stocks: [stock], clock: { now }, recheckYahooTradingDay: true)
        let latest = try XCTUnwrap(Trade.last(in: container.mainContext, for: stock))
        XCTAssertFalse(latest.isYahooClosePrice)
        UpdateURLProtocol.configure(["/quote/TEST": (200, quote("2026/10/05 13:30", close: 110))])
        let second = await sim.updateDailyPrices(stocks: [stock], clock: { now.addingTimeInterval(30) }, recheckYahooTradingDay: true)
        XCTAssertEqual(second.yahoo.requestedStocks, 1)
        XCTAssertTrue(latest.isYahooClosePrice)
        UpdateURLProtocol.configure(["/quote/TEST": (200, quote("2026/10/05 13:20", close: 95))])
        let stale = await sim.tech.fetchYahooPrice(stock, asOf: now)
        XCTAssertFalse(stale.succeeded)
        XCTAssertEqual(latest.priceClose, 110)
        sim.tech.invalidateTimer()
    }

    func testProvisionalManualIntentIsPreservedWithoutAddingToAccounting() async throws {
        let now = date("2026/10/05 10:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        UpdateURLProtocol.configure(["/quote/TEST": (200, quote("2026/10/05 10:00"))])
        _ = await sim.updateDailyPrices(stocks: [stock], clock: { now })
        let latest = try XCTUnwrap(Trade.last(in: container.mainContext, for: stock))
        latest.simInvestByUser = 1
        latest.simReversed = "S+"
        stock.simulationDirtyFrom = twDateTime.startOfDay(now)
        _ = await sim.updateDailyPrices(stocks: [stock], clock: { now })
        XCTAssertEqual(latest.simInvestByUser, 1)
        XCTAssertEqual(latest.simReversed, "S+")
        XCTAssertNotNil(latest.simProvisionalEffectiveInvestment)
        XCTAssertEqual(latest.invested, (latest.simProvisionalEffectiveInvestment ?? 0) + latest.simInvestAdded)
        sim.tech.invalidateTimer()
    }


    func testUnrecordedBatchRestartsWholeRoundWithoutPerStockClocks() async throws {
        let now = date("2026/10/05 10:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, first) = try fixture(calendar: calendar, session: session)
        let context = container.mainContext
        let second = Stock(sId: "SECOND", sName: "第二檔", group: "A", dateFirst: first.dateFirst, dateStart: first.dateStart)
        context.insert(second)
        second.twseHistoryCoverage = first.twseHistoryCoverage
        second.technicalStateVersion = first.technicalStateVersion
        second.simulationStateVersion = first.simulationStateVersion
        for original in try Trade.fetch(in: context, for: first, ascending: true) {
            let trade = Trade(stock: second, dateTime: original.dateTime)
            trade.priceOpen = 100; trade.priceHigh = 101; trade.priceLow = 99; trade.priceClose = 100
            context.insert(trade)
        }
        try context.save()
        UpdateURLProtocol.configure(["/quote/TEST": (200, quote("2026/10/05 10:00"))])
        let saved = await sim.tech.fetchYahooPrice(first, asOf: now)
        XCTAssertTrue(saved.succeeded) // Simulate interruption before the next source.
        let freshContext = ModelContext(container)
        let reopened = simObject(modelContext: freshContext, tradingCalendar: calendar, marketSession: session, marketRetryDelays: [])
        let stocks = try Stock.fetchGrouped(in: freshContext)
        UpdateURLProtocol.configure(["/quote/SECOND": (200, quote("2026/10/05 10:00"))])
        let result = await reopened.updateDailyPrices(stocks: stocks, clock: { now.addingTimeInterval(30) })
        XCTAssertEqual(result.twse.requestedMonths, 0)
        XCTAssertEqual(result.yahoo.requestedStocks, 2)
        XCTAssertEqual(result.yahoo.successfulStockIDs, ["SECOND"])
        XCTAssertFalse(UpdateURLProtocol.requestedPaths.contains("/exchangeReport/STOCK_DAY"))
        XCTAssertTrue(UpdateURLProtocol.requestedPaths.contains("/quote/TEST"))
        reopened.tech.invalidateTimer()
        withExtendedLifetime(container) {}
    }

    func testInvalidOrWrongDayYahooQuoteDoesNotCreateToday() async throws {
        let now = date("2026/10/05 10:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        for html in [quote("2026/10/02 13:30"), quote("2026/10/05 10:06"), quote("2026/10/05 10:00", close: 130)] {
            UpdateURLProtocol.configure(["/quote/TEST": (200, html)])
            let result = await sim.tech.fetchYahooPrice(stock, asOf: now)
            XCTAssertFalse(result.succeeded)
            XCTAssertNil(stock.yahooCheckedAt)
            XCTAssertEqual(try Trade.fetch(in: container.mainContext, for: stock, ascending: true).count, 2)
        }
    }

    private var segmentStockResponse: String {
        "{\"stat\":\"OK\",\"data\":[[\"115/10/01\",\"0\",\"0\",\"100\",\"101\",\"99\",\"100\",\"0\",\"1\"]]}"
    }
    private var segmentMarketResponse: String {
        "{\"stat\":\"OK\",\"fields\":[\"日期\",\"開盤指數\",\"最高指數\",\"最低指數\",\"收盤指數\"],\"data\":[[\"115/10/01\",\"100\",\"101\",\"99\",\"100\"]]}"
    }
    private func lagMarket(_ context: ModelContext) throws {
        if let day = try MarketDay.fetchSameDay(as: date("2026/10/02 13:30"), in: context) { context.delete(day) }
        try context.save()
    }

    func testSegmentSuccessWithoutNewPricesSurvivesWeekendReopenAndNextBoundary() async throws {
        let now = date("2026/10/02 16:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: file); try? FileManager.default.removeItem(at: folder); session.invalidateAndCancel() }
        let url = folder.appendingPathComponent("segment.store")
        let (container, sim, stock) = try fixture(calendar: calendar, session: session, lastStockDay: "2026/10/01 13:30", storeURL: url)
        try lagMarket(container.mainContext)
        UpdateURLProtocol.configure(["/exchangeReport/STOCK_DAY": (200, segmentStockResponse),
            "/indicesReport/MI_5MINS_HIST": (200, segmentMarketResponse)])
        let first = await sim.updateTWSEPrices(stocks: [stock], asOf: now, clock: { now })
        XCTAssertEqual(first.requestedMonths, 1)
        XCTAssertEqual(first.market.requestedMonths, 1)
        XCTAssertEqual(first.failedMonths, 0)
        XCTAssertTrue(first.forwardFailedStockIDs.isEmpty)
        XCTAssertFalse(first.hasIncompleteWork)
        XCTAssertTrue(first.statusText.contains("本盤段已查詢完成"))
        XCTAssertFalse(first.realtimeBlockedStockIDs.contains(stock.sId), "Completed sources accept their available sequence")
        XCTAssertTrue(first.market.isInputComplete, "Successful completion accepts returned inputs without inventing dates")
        let schema = Schema([Stock.self, Trade.self, MarketDay.self])
        let reopened = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url))
        let resumed = simObject(modelContext: reopened.mainContext, tradingCalendar: calendar, marketSession: session, marketRetryDelays: [])
        for time in ["2026/10/03 06:42", "2026/10/03 09:00", "2026/10/03 13:30", "2026/10/03 15:35", "2026/10/04 16:00", "2026/10/05 08:59", "2026/10/05 15:34"] {
            UpdateURLProtocol.configure([:])
            let next = await resumed.updateTWSEPrices(asOf: date(time), clock: { self.date(time) })
            XCTAssertEqual(next.requestedMonths, 0, time)
            XCTAssertEqual(next.market.requestedMonths, 0, time)
            XCTAssertTrue(UpdateURLProtocol.requestedPaths.isEmpty, time)
            XCTAssertFalse(next.hasIncompleteWork, time)
            if time.contains("10/03") {
                XCTAssertFalse(DailyPriceUpdatePolicy.shouldRequestYahoo(marketStatus: next.marketDayStatus,
                    asOf: date(time), hasOfficialDataForToday: false, lastSuccessfulCloseRefresh: nil))
            }
        }
        let boundary = date("2026/10/05 15:35")
        let beforeBoundary = boundary.addingTimeInterval(-1)
        let oldSegment = await calendar.latestCompletedTradingDay(asOf: beforeBoundary)
        let newSegment = await calendar.latestCompletedTradingDay(asOf: boundary)
        XCTAssertEqual(oldSegment, date("2026/10/02 00:00"))
        XCTAssertEqual(newSegment, date("2026/10/05 00:00"))
        UpdateURLProtocol.configure(["/exchangeReport/STOCK_DAY": (200, segmentStockResponse),
            "/indicesReport/MI_5MINS_HIST": (200, segmentMarketResponse)])
        let nextSegment = await resumed.updateTWSEPrices(asOf: boundary, clock: { boundary })
        XCTAssertEqual(nextSegment.requestedMonths, 1)
        XCTAssertEqual(nextSegment.market.requestedMonths, 1)
        withExtendedLifetime((container, reopened)) {}
    }

    func testSegmentPartialMarketFailureKeepsSuccessfulStockAndManualRechecksBoth() async throws {
        let now = date("2026/10/03 06:42"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session, lastStockDay: "2026/10/01 13:30")
        try lagMarket(container.mainContext)
        UpdateURLProtocol.configure(["/exchangeReport/STOCK_DAY": (200, segmentStockResponse)])
        let first = await sim.updateTWSEPrices(stocks: [stock], asOf: now)
        XCTAssertEqual(first.failedMonths, 0)
        XCTAssertEqual(first.market.failedMonths, 1)
        XCTAssertTrue(first.hasIncompleteWork)
        UpdateURLProtocol.configure(["/indicesReport/MI_5MINS_HIST": (200, segmentMarketResponse)])
        let resumed = await sim.updateTWSEPrices(stocks: [stock], asOf: now)
        XCTAssertEqual(resumed.requestedMonths, 0)
        XCTAssertEqual(resumed.market.requestedMonths, 1)
        XCTAssertFalse(resumed.hasIncompleteWork)
        UpdateURLProtocol.configure(["/exchangeReport/STOCK_DAY": (200, segmentStockResponse),
            "/indicesReport/MI_5MINS_HIST": (200, segmentMarketResponse)])
        let manual = await sim.updateDailyPrices(stocks: [stock], clock: { now }, forceTWSECheck: true)
        XCTAssertEqual(manual.twse.requestedMonths, 1)
        XCTAssertEqual(manual.twse.market.requestedMonths, 1)
        XCTAssertEqual(manual.yahoo.requestedStocks, 0)
        XCTAssertFalse(manual.hasIncompleteWork)
    }

    func testSegmentSaveFailureCannotCertifyAndRetries() async throws {
        let now = date("2026/10/03 06:42"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session, lastStockDay: "2026/10/01 13:30")
        UpdateURLProtocol.configure(["/exchangeReport/STOCK_DAY": (200, segmentStockResponse)])
        sim.tech.recalculationSave = { throw CocoaError(.fileWriteUnknown) }
        let failed = await sim.updateTWSEPrices(stocks: [stock], asOf: now)
        XCTAssertEqual(failed.failedMonths, 1)
        XCTAssertTrue(failed.hasIncompleteWork)
        XCTAssertFalse(UpdateWorkLedger.shared(in: container.mainContext).hasStockQuery(stock, segment: date("2026/10/02 00:00")))
        sim.tech.recalculationSave = nil
        UpdateURLProtocol.configure(["/exchangeReport/STOCK_DAY": (200, segmentStockResponse)])
        let recovered = await sim.updateTWSEPrices(stocks: [stock], asOf: now)
        XCTAssertEqual(recovered.requestedMonths, 1)
        XCTAssertEqual(recovered.failedMonths, 0)
    }

    func testSegmentCalculationChangesDoNotDownloadButOlderMissingMonthDoes() async throws {
        let now = date("2026/10/03 06:42"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session, lastStockDay: "2026/10/01 13:30")
        UpdateURLProtocol.configure(["/exchangeReport/STOCK_DAY": (200, segmentStockResponse)])
        _ = await sim.updateTWSEPrices(stocks: [stock], asOf: now)
        stock.simMoneyBase += 1000
        stock.simulationDirtyFrom = stock.dateStart
        try container.mainContext.save()
        UpdateURLProtocol.configure([:])
        let computed = await sim.updateTWSEPrices(stocks: [stock], asOf: now)
        XCTAssertEqual(computed.requestedMonths, 0)
        XCTAssertFalse(UpdateURLProtocol.requestedPaths.contains("/exchangeReport/STOCK_DAY"))
        XCTAssertNil(stock.simulationDirtyFrom)
        try stock.forgetHistoryMonths(containing: [date("2025/10/01 13:30")])
        try container.mainContext.save()
        UpdateURLProtocol.configure(["/exchangeReport/STOCK_DAY": (200, segmentStockResponse)])
        let missing = await sim.updateTWSEPrices(stocks: [stock], asOf: now)
        XCTAssertGreaterThan(missing.requestedMonths, 0)
        XCTAssertGreaterThan(missing.remainingHistoryMonths, 0)
        XCTAssertTrue(missing.hasIncompleteWork)
    }

    func testSegmentCancelledRequestDoesNotAcquireReceipt() async throws {
        let now = date("2026/10/03 06:42"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session, lastStockDay: "2026/10/01 13:30")
        UpdateURLProtocol.configure(["/exchangeReport/STOCK_DAY": (200, segmentStockResponse)], delay: 0.2)
        let task = Task { await sim.updateTWSEPrices(stocks: [stock], asOf: now) }
        try await waitUntil { UpdateURLProtocol.requestedPaths.contains("/exchangeReport/STOCK_DAY") }
        task.cancel()
        let result = await task.value
        XCTAssertTrue(result.wasInterrupted)
        XCTAssertTrue(result.hasIncompleteWork)
        XCTAssertFalse(UpdateWorkLedger.shared(in: container.mainContext).hasStockQuery(stock, segment: date("2026/10/02 00:00")))
    }


    func testSegmentCheckAcceptsAvailablePreviousMarketInput() async throws {
        let now = date("2026/10/03 06:42"), session = session()
        let (calendar, file) = try calendar(now: now, age: 25 * 3600, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        let completePreflight = await sim.provisionalNoPriceWork(asOf: now)
        XCTAssertNotNil(completePreflight)
        try lagMarket(container.mainContext)
        let reads = OfficialPriceReadSession(context: container.mainContext)
        let floor = try XCTUnwrap(MarketDataStore.requiredStartMonth(for: [stock]))
        let segment = date("2026/10/02 00:00")
        reads.ledger.rememberMarketQuery(floor: floor, segment: segment, checkedAt: now)
        let plan = try XCTUnwrap(MarketDataStore(modelContext: container.mainContext).inputPlan(stocks: [stock], through: segment, readSession: reads))
        XCTAssertFalse(plan.hasWork, "Network check is complete")
        XCTAssertTrue(plan.isInputComplete, "Completed source check accepts the available sequence")
        XCTAssertNil(reads.ledger.marketProof(floor: floor, cutoff: segment))
        let missingPreflight = await sim.provisionalNoPriceWork(asOf: now)
        XCTAssertNotNil(missingPreflight, "Completed source check with valid available state needs no repeated download")
    }

    func testSegmentFailedManualCheckRetriesEvenWhenStoredPricesWereComplete() async throws {
        let now = date("2026/10/03 06:42"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        defer { withExtendedLifetime(container) {} }
        UpdateURLProtocol.configure([:])
        let ready = await sim.updateTWSEPrices(stocks: [stock], asOf: now)
        XCTAssertEqual(ready.requestedMonths, 0)
        XCTAssertEqual(ready.market.requestedMonths, 0)
        let failed = await sim.updateTWSEPrices(stocks: [stock], asOf: now, forceQuery: true)
        XCTAssertEqual(failed.failedMonths, 1)
        XCTAssertEqual(failed.market.failedMonths, 1)
        XCTAssertTrue(failed.hasIncompleteWork)
        UpdateURLProtocol.configure(["/exchangeReport/STOCK_DAY": (200, segmentStockResponse.replacingOccurrences(of: "115/10/01", with: "115/10/02")),
            "/indicesReport/MI_5MINS_HIST": (200, segmentMarketResponse.replacingOccurrences(of: "115/10/01", with: "115/10/02"))])
        let retry = await sim.updateTWSEPrices(stocks: [stock], asOf: now)
        XCTAssertEqual(retry.requestedMonths, 1)
        XCTAssertEqual(retry.market.requestedMonths, 1)
        XCTAssertFalse(retry.hasIncompleteWork)
    }

    func testSegmentKnownMondayHolidayAndTradingMondayHaveIndependentYahooEligibility() {
        let snapshot = TWSETradingCalendarSnapshot(version: 1, sourceURL: "fixture", fetchedAt: date("2026/10/24 06:42"), year: 2026,
            entries: [.init(name: "補假", date: "1151026", weekday: "", description: "休市")])
        for time in ["2026/10/24 08:59", "2026/10/24 09:00", "2026/10/24 13:30", "2026/10/24 15:35", "2026/10/26 08:59", "2026/10/26 10:00", "2026/10/26 15:35"] {
            let day = date(time), status = TWSETradingCalendar.status(for: day, snapshot: snapshot)
            XCTAssertEqual(status, .closed)
            XCTAssertFalse(DailyPriceUpdatePolicy.shouldRequestYahoo(marketStatus: status, asOf: day,
                hasOfficialDataForToday: false, lastSuccessfulCloseRefresh: nil))
            XCTAssertEqual(TWSETradingCalendar.latestCompletedTradingDay(asOf: day, snapshot: snapshot), date("2026/10/23 00:00"))
        }
        XCTAssertFalse(DailyPriceUpdatePolicy.shouldRequestYahoo(marketStatus: .tradingDay, asOf: date("2026/10/05 08:59"), hasOfficialDataForToday: false, lastSuccessfulCloseRefresh: nil))
        XCTAssertTrue(DailyPriceUpdatePolicy.shouldRequestYahoo(marketStatus: .tradingDay, asOf: date("2026/10/05 09:00"), hasOfficialDataForToday: false, lastSuccessfulCloseRefresh: nil))
    }

    func testRoutinePriceCompletionIsSilentWithNoOrRetainedManualIntentAcrossRounds() async throws {
        let container = try ModelContainer(for: Stock.self, Trade.self, MarketDay.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let ui = uiObject(modelContext: container.mainContext)
        defer { withExtendedLifetime(container) {} }
        for retained in [0, 2, 2, 2, 0] {
            var summary = simObject.TWSEUpdateSummary()
            summary.userActions.retained = retained
            ui.presentPriceUpdateResult(summary)
            XCTAssertNil(ui.simulationMigrationAlert)
        }
    }

    func testRoutinePriceCompletionStillReportsActualManualIntentRemoval() async throws {
        let container = try ModelContainer(for: Stock.self, Trade.self, MarketDay.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let ui = uiObject(modelContext: container.mainContext)
        defer { withExtendedLifetime(container) {} }
        for counts in [(1, 0), (0, 1), (2, 3)] {
            var summary = simObject.TWSEUpdateSummary()
            summary.userActions = .init(retained: 4, clearedRedundant: counts.0, clearedInvalid: counts.1)
            ui.presentPriceUpdateResult(summary)
            let alert = try XCTUnwrap(ui.simulationMigrationAlert)
            XCTAssertEqual(alert.kind, .result)
            XCTAssertEqual(alert.title, "人工操作變更")
            XCTAssertEqual(alert.message, summary.userActions.resultMessage)
            XCTAssertFalse(alert.message.contains("資料規則更新"))
            ui.simulationMigrationAlert = nil
        }
    }

    func testActualMigrationCompletionReportsVersionWithAndWithoutManualIntent() async throws {
        let container = try ModelContainer(for: Stock.self, Trade.self, MarketDay.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let ui = uiObject(modelContext: container.mainContext)
        defer { withExtendedLifetime(container) {} }
        for actions in [UserActionRecalculationSummary(), .init(retained: 2),
                        .init(retained: 1, clearedRedundant: 1, clearedInvalid: 1)] {
            var summary = simObject.TWSEUpdateSummary()
            summary.migratedDataRuleStocks = 3
            summary.userActions = actions
            ui.presentPriceUpdateResult(summary)
            let alert = try XCTUnwrap(ui.simulationMigrationAlert)
            XCTAssertEqual(alert.kind, .result)
            XCTAssertEqual(alert.title ?? "資料規則更新結果", "資料規則更新結果")
            XCTAssertTrue(alert.message.contains("3 檔已套用 \(Technical.dataRuleVersion)"))
            XCTAssertTrue(alert.message.contains(actions.resultMessage))
            ui.simulationMigrationAlert = nil
        }
    }

    func testSilentPriceCompletionDoesNotEraseExistingWarningOrRemovalNotice() async throws {
        let container = try ModelContainer(for: Stock.self, Trade.self, MarketDay.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let ui = uiObject(modelContext: container.mainContext)
        defer { withExtendedLifetime(container) {} }
        for kind in [SimulationMigrationAlert.Kind.warning, .result] {
            let previous = SimulationMigrationAlert(kind: kind, message: "既有重要提示", title: "人工操作變更")
            ui.simulationMigrationAlert = previous
            var summary = simObject.TWSEUpdateSummary()
            summary.userActions.retained = 2
            ui.presentPriceUpdateResult(summary)
            XCTAssertEqual(ui.simulationMigrationAlert?.id, previous.id)
        }
    }

    func testAutomaticAndRepeatedUpdatesPreserveStoredCompanyInfoAndNeverStartSupplementaryHTTP() async throws {
        RemovedCompanyInfoNetworkGuard.reset()
        XCTAssertTrue(URLProtocol.registerClass(RemovedCompanyInfoNetworkGuard.self))
        let previousDate = UserDefaults.standard.object(forKey: "timeCompanyInfoUpdated")
        let staleDate = date("2020/01/01 00:00")
        UserDefaults.standard.set(staleDate, forKey: "timeCompanyInfoUpdated")
        defer {
            URLProtocol.unregisterClass(RemovedCompanyInfoNetworkGuard.self)
            if let previousDate { UserDefaults.standard.set(previousDate, forKey: "timeCompanyInfoUpdated") }
            else { UserDefaults.standard.removeObject(forKey: "timeCompanyInfoUpdated") }
        }
        let now = date("2026/10/04 10:00"), session = session()
        UpdateURLProtocol.configure([:])
        let (calendar, file) = try calendar(now: now, session: session)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: file); try? FileManager.default.removeItem(at: folder); session.invalidateAndCancel() }
        let url = folder.appendingPathComponent("company-info.store")
        let (container, sim, stock) = try fixture(calendar: calendar, session: session, storeURL: url)
        defer { sim.invalidateTimer(); withExtendedLifetime(container) {} }
        let values: [String?] = ["既有營業項目60%、其他40% (2025年)", nil, ""]
        for value in values {
            stock.proport = value
            try container.mainContext.save()
            let displayBefore = stock.proport1
            let ui = uiObject(modelContext: container.mainContext, priceCheckSimulation: sim, priceCheckClock: { now })
            for _ in 0..<2 {
                ui.startDailyPriceUpdate(stocks: [stock])
                try await waitUntil { !ui.isUpdatingPrices }
                XCTAssertEqual(stock.proport, value)
                XCTAssertEqual(stock.proport1, displayBefore)
                XCTAssertEqual(defaults.timeCompanyInfoUpdated, staleDate)
            }
            let schema = Schema([Stock.self, Trade.self, MarketDay.self])
            let reopened = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url))
            let saved = try XCTUnwrap(Stock.fetch(in: reopened.mainContext, sId: [stock.sId]).first)
            XCTAssertEqual(saved.proport, value)
            XCTAssertEqual(saved.proport1, displayBefore)
            XCTAssertEqual(try Trade.fetch(in: reopened.mainContext, for: saved, ascending: true).count, 2)
            withExtendedLifetime(reopened) {}
        }
        XCTAssertTrue(RemovedCompanyInfoNetworkGuard.urls.isEmpty, "Unexpected shared-session request: \(RemovedCompanyInfoNetworkGuard.urls)")
        XCTAssertTrue(UpdateURLProtocol.requestedPaths.isEmpty)
    }

}


extension ForegroundPriceUpdateTests {
    func testBackgroundStandardPipelineRefreshesExpiredCalendarExactlyOnce() async throws {
        let now = date("2026/10/02 16:00"), session = session()
        let (calendar, file) = try calendar(now: now, age: 2 * 86400, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        defer { withExtendedLifetime(container) {} }
        UpdateURLProtocol.configure([calendarPath: (200, ordinaryCalendar)])
        // Both scheduling and the pre-launch eligibility read only the local snapshot.
        let snapshot = await calendar.cachedSnapshot()
        _ = BackgroundCloseSchedule.next(after: now, snapshot: snapshot, attemptedDay: nil)
        _ = TWSETradingCalendar.status(for: now, snapshot: snapshot)
        XCTAssertTrue(UpdateURLProtocol.requestedPaths.isEmpty)
        sim.tech.yahooSchedulingIsForeground = false
        let result = await sim.updateDailyPrices(clock: { now })
        XCTAssertEqual(result.twse.marketDayStatus, .tradingDay)
        XCTAssertFalse(result.hasIncompleteWork)
        XCTAssertEqual(UpdateURLProtocol.requestedPaths, [calendarPath])
        XCTAssertEqual(try Trade.fetch(in: container.mainContext, for: stock).count, 2)
    }

    func testBackgroundCalendarRefreshFailurePreservesStandardUnknownAndRetryGate() async throws {
        let now = date("2026/10/02 16:00"), session = session()
        let (calendar, file) = try calendar(now: now, age: 2 * 86400, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session)
        defer { withExtendedLifetime(container) {} }
        UpdateURLProtocol.configure([calendarPath: (503, "unavailable")])
        sim.tech.yahooSchedulingIsForeground = false
        let evidenceURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("evidence.json")
        defer { try? FileManager.default.removeItem(at: evidenceURL.deletingLastPathComponent()) }
        let journal = try BackgroundCloseJournal(url: evidenceURL)
        let background = await BackgroundCloseJob(journal: journal).run(at: now, status: .unknown, targetDay: nil,
            isBusy: false, clock: { now }) { _ in
                let result = await sim.updateDailyPrices(clock: { now })
                return BackgroundCloseRuntime.evidence(summary: result, sim: sim, context: container.mainContext)
            }
        XCTAssertFalse(background); XCTAssertFalse(journal.state.requiresForeground)
        for _ in 0..<2 {
            let result = await sim.updateDailyPrices(clock: { now })
            XCTAssertEqual(result.twse.marketDayStatus, .unknown)
            XCTAssertTrue(result.hasIncompleteWork)
            XCTAssertNil(result.twse.expectedCompletedTradingDay)
        }
        XCTAssertEqual(UpdateURLProtocol.requestedPaths, [calendarPath], "Keep the existing failed-refresh cooldown")
        XCTAssertEqual(try Trade.fetch(in: container.mainContext, for: stock).count, 2)
    }

    func testBackgroundStandardDownloadSavesOfficialInputsThenCompletesRecalculation() async throws {
        let now = date("2026/10/02 16:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let storeURL = folder.appendingPathComponent("prices.store")
        let (container, sim, stock) = try fixture(calendar: calendar, session: session, lastStockDay: "2026/10/01 13:30", storeURL: storeURL)
        defer { withExtendedLifetime(container) {} }
        try lagMarket(container.mainContext)
        UpdateURLProtocol.configure(["/exchangeReport/STOCK_DAY": (200, segmentStockResponse.replacingOccurrences(of: "115/10/01", with: "115/10/02")),
            "/indicesReport/MI_5MINS_HIST": (200, segmentMarketResponse.replacingOccurrences(of: "115/10/01", with: "115/10/02"))])
        sim.tech.yahooSchedulingIsForeground = false
        let evidenceURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("evidence.json")
        defer { try? FileManager.default.removeItem(at: evidenceURL.deletingLastPathComponent()) }
        let journal = try BackgroundCloseJournal(url: evidenceURL)
        var summary: simObject.DailyPriceUpdateSummary?
        let success = await BackgroundCloseJob(journal: journal).run(at: now, status: .tradingDay,
            targetDay: twDateTime.startOfDay(now), isBusy: false, clock: { now }) { decline in
                let result = await sim.updateDailyPrices(clock: { now },
                    onBatchCompletion: { _ in decline(); return nil })
                summary = result
                return BackgroundCloseRuntime.evidence(summary: result, sim: sim, context: container.mainContext)
            }
        XCTAssertTrue(success)
        let result = try XCTUnwrap(summary)
        let reopened = try BackgroundCloseJournal(url: evidenceURL)
        XCTAssertEqual(reopened.state.attempts.last?.outcome, "success")
        XCTAssertTrue(reopened.state.attempts.last?.evidence.isComplete == true)
        XCTAssertEqual(UpdateURLProtocol.requestedPaths, ["/exchangeReport/STOCK_DAY", "/indicesReport/MI_5MINS_HIST"])
        XCTAssertFalse(result.hasIncompleteWork)
        XCTAssertEqual(result.twse.calculatedStockIDs, [stock.sId])
        let evidence = BackgroundCloseRuntime.evidence(summary: result, sim: sim, context: container.mainContext)
        XCTAssertTrue(evidence.isComplete)
        XCTAssertNil(stock.technicalDirtyFrom); XCTAssertNil(stock.simulationDirtyFrom)
        let schema = Schema([Stock.self, Trade.self, MarketDay.self])
        let diskReadback = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: storeURL))
        defer { withExtendedLifetime(diskReadback) {} }
        let context = diskReadback.mainContext
        let saved = try XCTUnwrap(Stock.fetchAll(in: context).first)
        XCTAssertEqual(try Trade.fetch(in: context, for: saved, on: now)?.dataSource, "TWSE")
        XCTAssertNil(saved.technicalDirtyFrom); XCTAssertNil(saved.simulationDirtyFrom)
    }

    func testBackgroundSuccessfulSourceWithoutTargetPriceIsNotCompletionEvidence() async throws {
        let now = date("2026/10/02 16:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, _) = try fixture(calendar: calendar, session: session, lastStockDay: "2026/10/01 13:30")
        defer { withExtendedLifetime(container) {} }
        UpdateURLProtocol.configure(["/exchangeReport/STOCK_DAY": (200, segmentStockResponse)])
        sim.tech.yahooSchedulingIsForeground = false
        let result = await sim.updateDailyPrices(clock: { now })
        XCTAssertEqual(result.twse.failedMonths, 0)
        let evidence = BackgroundCloseRuntime.evidence(summary: result, sim: sim, context: container.mainContext)
        XCTAssertFalse(evidence.isComplete)
        XCTAssertTrue(evidence.officialStockIDs.isEmpty)
        XCTAssertFalse(UpdateURLProtocol.requestedPaths.contains(calendarPath))
    }
}

extension ForegroundPriceUpdateTests {
    func testBackgroundCancelledAfterSourceCommitRetainsDirtyAndForegroundResumesWithoutRedownload() async throws {
        let now = date("2026/10/02 16:00"), session = session()
        let (calendar, file) = try calendar(now: now, session: session)
        defer { try? FileManager.default.removeItem(at: file); session.invalidateAndCancel() }
        let (container, sim, stock) = try fixture(calendar: calendar, session: session, lastStockDay: "2026/10/01 13:30")
        defer { withExtendedLifetime(container) {} }
        UpdateURLProtocol.configure(["/exchangeReport/STOCK_DAY": (200,
            segmentStockResponse.replacingOccurrences(of: "115/10/01", with: "115/10/02"))])
        let attempt = Task { @MainActor in
            await sim.updateTWSEPrices(asOf: now, clock: { now },
                onStockInputsSaved: { _ in withUnsafeCurrentTask { $0?.cancel() } })
        }
        let interrupted = await attempt.value
        XCTAssertTrue(interrupted.wasInterrupted)
        XCTAssertEqual(try Trade.fetch(in: container.mainContext, for: stock, on: now)?.dataSource, "TWSE")
        XCTAssertNotNil(stock.technicalDirtyFrom); XCTAssertNotNil(stock.simulationDirtyFrom)
        UpdateURLProtocol.configure([:])
        sim.tech.yahooSchedulingIsForeground = false
        let resumed = await sim.updateDailyPrices(clock: { now })
        XCTAssertTrue(UpdateURLProtocol.requestedPaths.isEmpty)
        XCTAssertFalse(resumed.hasIncompleteWork)
        XCTAssertNil(stock.technicalDirtyFrom); XCTAssertNil(stock.simulationDirtyFrom)
        XCTAssertTrue(BackgroundCloseRuntime.evidence(summary: resumed, sim: sim, context: container.mainContext).isComplete)
    }
}
