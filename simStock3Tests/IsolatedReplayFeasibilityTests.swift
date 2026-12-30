import Foundation
import SwiftData
import XCTest
import CryptoKit
@testable import simStock3

/// Prototype only: worker uses a new context, tagged and autosave-disabled.
/// Never persists production state; test compares value outputs on the same
/// synthetic source inputs then discards off-main mutations.
private actor FeasibilityReplayWorker {
    nonisolated let queue = DispatchSerialQueue(label: "simStock3.feasibility.replay")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    let container: ModelContainer
    init(container: ModelContainer) { self.container = container }

    struct Result: Sendable {
        let onMainThread: Bool
        let technicalCount: Int
        let simulationCount: Int
        let digest: String
        let fields: [String: Data]
        let elapsed: Double
        let p10Executions: Int
    }

    func run(stockID: PersistentIdentifier, plan: RecalculationPlan,
             lookup: MarketPricePathLookup, calendar: TWSETradingCalendar, withP10: Bool, commit: Bool = false) throws -> Result {
        let c = ModelContext(container)
        c.author = "simStock3.worker-replay"
        c.autosaveEnabled = false
        defer { c.rollback() }
        guard let stock = c.model(for: stockID) as? Stock else {
            throw CocoaError(.fileNoSuchFile)
        }
        let technical = StockCalculationCore(workerContext: c, marketLookup: lookup)
        let start = ProcessInfo.processInfo.systemUptime
        let trace = try technical.recalculate(stock: stock, plan: plan)
        let rows = try Trade.fetchCalculationWindow(in: c, for: stock)
        var p10Executions = 0
        if withP10 {
            let p10 = technical.calculatePriceScenarios(stock, trades: Array(rows.suffix(251))) { p10Executions += 1 }
            if let action = p10.action {
                stock.p10Action = action; stock.p10Date = p10.date
                stock.p10L = p10.L.joined(separator: "|"); stock.p10H = p10.H.joined(separator: "|"); stock.p10Rule = p10.rule
            } else if stock.p10Action != nil { stock.p10Reset() }
        }
        if commit {
            try Task.checkCancellation()
            try c.save()
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        return Result(onMainThread: Thread.isMainThread,
            technicalCount: trace.technicalDates.count, simulationCount: trace.simulationDates.count,
            digest: try digest(stock: stock, rows: rows), fields: try fields(stock: stock, rows: rows), elapsed: elapsed, p10Executions: p10Executions)
    }
}

@MainActor final class IsolatedReplayFeasibilityTests: XCTestCase {
    func testBackgroundReplayUsesIdenticalFormulaAndDoesNotWriteStore() async throws {
        try await verify(withP10: false)
    }

    func testBackgroundReplayAndP10MatchFormalMathWithoutWrites() async throws {
        try await verify(withP10: true)
    }

    func testAtomicWorkerCommitRefreshesExistingMainContextModels() async throws {
        try await verify(withP10: true, commit: true)
    }

    func testProductionWorkerCancellationLeavesSavedQuoteAndRetryBoundary() async throws {
        try await verify(withP10: true, verifyProductionCancellation: true)
    }

    private func verify(withP10: Bool, commit: Bool = false,
                        verifyProductionCancellation: Bool = false) async throws {
        let schema = Schema([Stock.self, Trade.self, MarketDay.self])
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: folder.appendingPathComponent("replay.store")))
        let c = container.mainContext
        c.autosaveEnabled = false
        defer { withExtendedLifetime(container) {} }
        let day = twDateTime.dateFromString("2024/01/02")!
        let first = twDateTime.time1330(day)
        let dates = (0..<420).map { twDateTime.calendar.date(byAdding: .day, value: $0, to: first)! }
        let stock = Stock(sId: "WORKER", sName: "合成測試", group: "A", dateFirst: first,
                          dateStart: dates[366], simInvestAuto: 2, simMoneyBase: 100)
        c.insert(stock)
        for (i, date) in dates.enumerated() {
            let price = 100.0 + 0.03 * Double(i) + 6.0 * sin(Double(i) / 15.0)
            let trade = Trade(stock: stock, dateTime: date)
            trade.priceOpen = price - 0.5; trade.priceHigh = price + 1
            trade.priceLow = price - 1; trade.priceClose = price
            trade.volumeClose = 1_000 + Double(i % 53)
            c.insert(trade)
        }
        let market = MarketDataStore(modelContext: c)
        let marketDates = (1...249).map { twDateTime.calendar.date(byAdding: .day, value: -$0, to: first)! } + dates
        _ = try market.applyOfficialRecords(marketDates.sorted().enumerated().map { i, date in
            let price = 100.0 + 0.02 * Double(i)
            return .init(date: date, open: price, high: price + 1, low: price - 1, close: price)
        })
        try market.rebuildPricePath()
        try c.save()
        let lookup = try MarketPricePathLookup(modelContext: c)
        let plan = RecalculationPlan(technical: .all, simulation: .all, resetDerivedSimulationState: true)
        let initial = try digest(stock: stock, rows: Trade.fetchCalculationWindow(in: c, for: stock))
        let identifier = stock.persistentModelID
        let main = Technical(modelContext: c, marketPricePathLookup: lookup)
        let reads = OfficialPriceReadSession(context: c)
        let retained = try reads.stockTrades(stock)
        if verifyProductionCancellation {
            _ = try main.recalculate(stock: stock, plan: plan)
            let last = try XCTUnwrap(Trade.last(in: c, for: stock))
            let asOf = twDateTime.time0900(last.dateTime, delayMinutes: 61)
            last.dateTime = twDateTime.time0900(last.dateTime, delayMinutes: 60)
            last.dataSource = "yahoo"
            last.priceClose += 0.25
            last.simInvestByUser = 1
            // Deliberately mismatched badges must not trigger an early save
            // from the P10's manual-action summary repair.
            stock.simInvestUser = 0
            let day = twDateTime.startOfDay(asOf)
            let planningCore = StockCalculationCore(mainContext: c, marketLookup: lookup)
            let fast = try planningCore.persistOrdinaryQuoteCheckpoint(stock: stock, quote: last, day: day)
            XCTAssertTrue(fast, "Valid last-day checkpoint must use the narrow plan")
            let fastWork = TechnicalReplayWork.decode(stock.technicalPendingWork,
                version: stock.technicalStateVersion, configuredStart: stock.dateStart)
            let fastTechnical = stock.technicalDirtyFrom
            let fastSimulation = stock.simulationDirtyFrom
            stock.technicalPendingWork = nil
            stock.technicalDirtyFrom = nil
            stock.simulationDirtyFrom = nil
            try main.persistDirtyState(for: stock, plan: .init(technical: .from(day), simulation: .none))
            XCTAssertEqual(TechnicalReplayWork.decode(stock.technicalPendingWork,
                version: stock.technicalStateVersion, configuredStart: stock.dateStart), fastWork)
            XCTAssertEqual(stock.technicalDirtyFrom, fastTechnical)
            XCTAssertEqual(stock.simulationDirtyFrom, fastSimulation)
            try c.save()
            let before = try digest(stock: stock, rows: Trade.fetchCalculationWindow(in: c, for: stock))
            let live = StockCalculationCore.LiveMarketContext(asOf: asOf, previousTradingDay: dates[418])
            let worker = IntradayReplayWorker(container: container)
            let lastID = last.persistentModelID
            let prepared = try await worker.prepare(stockID: identifier, quoteID: lastID, asOf: asOf,
                live: live, checked: nil, listingExclusion: false, lookup: lookup,
                injectedLookup: true, scenarioIDs: nil, skipScenario: false)
            XCTAssertNotNil(prepared, "An ordinary current-day replay must enter the worker")
            XCTAssertEqual(try digest(stock: stock, rows: Trade.fetchCalculationWindow(in: c, for: stock)), before)
            let cancelled = Task { @MainActor in
                withUnsafeCurrentTask { $0?.cancel() }
                do { try await worker.commit(); return false }
                catch is CancellationError { return true }
                catch { return false }
            }
            let cancelledBeforeCommit = await cancelled.value
            XCTAssertTrue(cancelledBeforeCommit)
            _ = try Stock.fetchGrouped(in: c)
            XCTAssertEqual(try digest(stock: stock, rows: Trade.fetchCalculationWindow(in: c, for: stock)), before)
            XCTAssertNotNil(stock.technicalDirtyFrom)
            XCTAssertEqual(last.simInvestByUser, 1)
            return
        }
        let worker = FeasibilityReplayWorker(container: container)
        let result = try await worker.run(stockID: identifier, plan: plan, lookup: lookup, calendar: .shared, withP10: withP10, commit: commit)
        XCTAssertFalse(result.onMainThread)
        XCTAssertGreaterThan(result.technicalCount, 250)
        XCTAssertGreaterThan(result.simulationCount, 0)
        if !commit {
            XCTAssertEqual(try digest(stock: stock, rows: Trade.fetchCalculationWindow(in: c, for: stock)), initial,
                           "Worker must not commit mutations before acceptance")
            let trace = try main.recalculate(stock: stock, plan: plan)
            XCTAssertEqual(result.technicalCount, trace.technicalDates.count)
            XCTAssertEqual(result.simulationCount, trace.simulationDates.count)
            if withP10 {
                main.runP10ForTesting([stock])
                XCTAssertEqual(result.p10Executions, 1)
                XCTAssertEqual(main.p10ExecutionCount, 1)
            }
        } else {
            let refreshed = try Stock.fetchGrouped(in: c)
            XCTAssertTrue(refreshed.first === stock)
            reads.refreshChanges()
        }
        let mainRows = try Trade.fetchCalculationWindow(in: c, for: stock)
        XCTAssertTrue(mainRows.first === retained.first)
        XCTAssertTrue(mainRows.last === retained.last)
        XCTAssertFalse(c.hasChanges)
        let mainFields = try fields(stock: stock, rows: mainRows)
        let rawDifferences = Set(result.fields.keys).union(mainFields.keys).filter { result.fields[$0] != mainFields[$0] }.sorted()
        // The existing rolling-origin writer uses JSONEncoder without sorted
        // keys. Different property order is not a different saved state.
        func decodedOrigin(_ data: Data?) throws -> TechnicalRollingOrigin? {
            guard let data, let payload = try JSONDecoder().decode(Data?.self, from: data) else { return nil }
            return try JSONDecoder().decode(TechnicalRollingOrigin.self, from: payload)
        }
        XCTAssertEqual(try decodedOrigin(result.fields["stock.technicalRollingOrigin"]),
                       try decodedOrigin(mainFields["stock.technicalRollingOrigin"]))
        let differences = rawDifferences.filter { $0 != "stock.technicalRollingOrigin" }
        print("WORKER_DIFF count=\(differences.count) originJSONOrderOnly=\(rawDifferences.contains("stock.technicalRollingOrigin")) first=\(differences.prefix(10))")
        for key in differences.prefix(5) {
            print("WORKER_DIFF_DETAIL \(key) worker=\(String(decoding: result.fields[key] ?? Data(), as: UTF8.self)) main=\(String(decoding: mainFields[key] ?? Data(), as: UTF8.self))")
        }
        XCTAssertEqual(differences, [], "Background and main persisted outputs must match")
        print("WORKER_FEASIBILITY withP10=\(withP10) p10Executions=\(result.p10Executions) offMain=\(!result.onMainThread) rows=\(result.technicalCount) simulation=\(result.simulationCount) elapsed=\(result.elapsed) exactDigest=\(result.digest)")
    }
}

nonisolated private func fields(stock: Stock, rows: [Trade]) throws -> [String: Data] {
    let encoder = JSONEncoder()
    encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "+inf", negativeInfinity: "-inf", nan: "nan")
    var result: [String: Data] = [:]
    func add<T: Encodable>(_ key: String, _ value: T) throws { result[key] = try encoder.encode(value) }
    try add("stock.sId", stock.sId)
    try add("stock.sName", stock.sName)
    try add("stock.group", stock.group)
    try add("stock.p10Action", stock.p10Action)
    try add("stock.p10Date", stock.p10Date)
    try add("stock.p10L", stock.p10L)
    try add("stock.p10H", stock.p10H)
    try add("stock.p10Rule", stock.p10Rule)
    try add("stock.proport", stock.proport)
    try add("stock.dateFirst", stock.dateFirst)
    try add("stock.dateStart", stock.dateStart)
    try add("stock.simInvestAuto", stock.simInvestAuto)
    try add("stock.simInvestExceed", stock.simInvestExceed)
    try add("stock.simInvestUser", stock.simInvestUser)
    try add("stock.simMoneyBase", stock.simMoneyBase)
    try add("stock.simMoneyLacked", stock.simMoneyLacked)
    try add("stock.simReversed", stock.simReversed)
    try add("stock.isListed", stock.isListed)
    try add("stock.technicalStateVersion", stock.technicalStateVersion)
    try add("stock.simulationStateVersion", stock.simulationStateVersion)
    try add("stock.technicalDirtyFrom", stock.technicalDirtyFrom)
    try add("stock.technicalPendingWork", stock.technicalPendingWork)
    try add("stock.twseHistoryCoverage", stock.twseHistoryCoverage)
    try add("stock.twseListingDate", stock.twseListingDate)
    try add("stock.technicalRollingOrigin", stock.technicalRollingOrigin)
    try add("stock.simulationDirtyFrom", stock.simulationDirtyFrom)
    try add("stock.manualIntentValidationFrom", stock.manualIntentValidationFrom)
    try add("stock.yahooCheckedAt", stock.yahooCheckedAt)
    for (index, row) in rows.enumerated() {
        try add("row.\(index).dataSource", row.dataSource)
        try add("row.\(index).dateTime", row.dateTime)
        try add("row.\(index).priceClose", row.priceClose)
        try add("row.\(index).priceHigh", row.priceHigh)
        try add("row.\(index).priceLow", row.priceLow)
        try add("row.\(index).priceOpen", row.priceOpen)
        try add("row.\(index).volumeClose", row.volumeClose)
        try add("row.\(index).rollAmtCost", row.rollAmtCost)
        try add("row.\(index).rollAmtProfit", row.rollAmtProfit)
        try add("row.\(index).rollAmtRoi", row.rollAmtRoi)
        try add("row.\(index).rollDays", row.rollDays)
        try add("row.\(index).rollRounds", row.rollRounds)
        try add("row.\(index).simAmtBalance", row.simAmtBalance)
        try add("row.\(index).simAmtCost", row.simAmtCost)
        try add("row.\(index).simAmtProfit", row.simAmtProfit)
        try add("row.\(index).simAmtRoi", row.simAmtRoi)
        try add("row.\(index).simDays", row.simDays)
        try add("row.\(index).simInvestAdded", row.simInvestAdded)
        try add("row.\(index).simInvestByUser", row.simInvestByUser)
        try add("row.\(index).simInvestTimes", row.simInvestTimes)
        try add("row.\(index).simQtyBuy", row.simQtyBuy)
        try add("row.\(index).simQtyInventory", row.simQtyInventory)
        try add("row.\(index).simQtySell", row.simQtySell)
        try add("row.\(index).simReversed", row.simReversed)
        try add("row.\(index).simRule", row.simRule)
        try add("row.\(index).simRuleBuy", row.simRuleBuy)
        try add("row.\(index).simRuleInvest", row.simRuleInvest)
        try add("row.\(index).simUnitCost", row.simUnitCost)
        try add("row.\(index).simUnitRoi", row.simUnitRoi)
        try add("row.\(index).simUpdated", row.simUpdated)
        try add("row.\(index).simMoneyLackedCumulative", row.simMoneyLackedCumulative)
        try add("row.\(index).simInvestExceedCumulative", row.simInvestExceedCumulative)
        try add("row.\(index).simFitFast", row.simFitFast)
        try add("row.\(index).simFitSlow", row.simFitSlow)
        try add("row.\(index).simFitTrend", row.simFitTrend)
        try add("row.\(index).simFitObservationCount", row.simFitObservationCount)
        try add("row.\(index).simFitTrendPhaseRaw", row.simFitTrendPhaseRaw)
        try add("row.\(index).simFitTrendPhaseExtreme", row.simFitTrendPhaseExtreme)
        try add("row.\(index).simMarketSourceDate", row.simMarketSourceDate)
        try add("row.\(index).simMarketQuoteTime", row.simMarketQuoteTime)
        try add("row.\(index).simMarketIsProvisional", row.simMarketIsProvisional)
        try add("row.\(index).simProvisionalEffectiveInvestment", row.simProvisionalEffectiveInvestment)
        try add("row.\(index).simProvisionalEffectiveReversal", row.simProvisionalEffectiveReversal)
        try add("row.\(index).simAnnualWarningData", row.simAnnualWarningData)
        try add("row.\(index).tPricePathPhaseRaw", row.tPricePathPhaseRaw)
        try add("row.\(index).tPricePathBarrier", row.tPricePathBarrier)
        try add("row.\(index).tPricePathAnchorClose", row.tPricePathAnchorClose)
        try add("row.\(index).tPricePathExtremeClose", row.tPricePathExtremeClose)
        try add("row.\(index).tPricePathDaysSinceExtreme", row.tPricePathDaysSinceExtreme)
        try add("row.\(index).tHighDiff", row.tHighDiff)
        try add("row.\(index).tHighDiff125", row.tHighDiff125)
        try add("row.\(index).tHighDiff250", row.tHighDiff250)
        try add("row.\(index).tHighDiffZ125", row.tHighDiffZ125)
        try add("row.\(index).tHighDiffZ250", row.tHighDiffZ250)
        try add("row.\(index).tHighMax9", row.tHighMax9)
        try add("row.\(index).tLowDiff", row.tLowDiff)
        try add("row.\(index).tLowDiff125", row.tLowDiff125)
        try add("row.\(index).tLowDiff250", row.tLowDiff250)
        try add("row.\(index).tLowDiffZ125", row.tLowDiffZ125)
        try add("row.\(index).tLowDiffZ250", row.tLowDiffZ250)
        try add("row.\(index).tLowMin9", row.tLowMin9)
        try add("row.\(index).tMa20", row.tMa20)
        try add("row.\(index).tMa20Days", row.tMa20Days)
        try add("row.\(index).tMa20Diff", row.tMa20Diff)
        try add("row.\(index).tMa20DiffMax9", row.tMa20DiffMax9)
        try add("row.\(index).tMa20DiffMin9", row.tMa20DiffMin9)
        try add("row.\(index).tMa20DiffZ125", row.tMa20DiffZ125)
        try add("row.\(index).tMa20DiffZ250", row.tMa20DiffZ250)
        try add("row.\(index).tMa60", row.tMa60)
        try add("row.\(index).tMa60Days", row.tMa60Days)
        try add("row.\(index).tMa60Diff", row.tMa60Diff)
        try add("row.\(index).tMa60DiffMax9", row.tMa60DiffMax9)
        try add("row.\(index).tMa60DiffMin9", row.tMa60DiffMin9)
        try add("row.\(index).tMa60DiffZ125", row.tMa60DiffZ125)
        try add("row.\(index).tMa60DiffZ250", row.tMa60DiffZ250)
        try add("row.\(index).tZ125", row.tZ125)
        try add("row.\(index).tZ250", row.tZ250)
        try add("row.\(index).tKdK", row.tKdK)
        try add("row.\(index).tKdKMax9", row.tKdKMax9)
        try add("row.\(index).tKdKMin9", row.tKdKMin9)
        try add("row.\(index).tKdKZ125", row.tKdKZ125)
        try add("row.\(index).tKdKZ250", row.tKdKZ250)
        try add("row.\(index).tKdD", row.tKdD)
        try add("row.\(index).tKdDZ125", row.tKdDZ125)
        try add("row.\(index).tKdDZ250", row.tKdDZ250)
        try add("row.\(index).tKdJ", row.tKdJ)
        try add("row.\(index).tKdJZ125", row.tKdJZ125)
        try add("row.\(index).tKdJZ250", row.tKdJZ250)
        try add("row.\(index).tOsc", row.tOsc)
        try add("row.\(index).tOscEma12", row.tOscEma12)
        try add("row.\(index).tOscEma26", row.tOscEma26)
        try add("row.\(index).tOscMacd9", row.tOscMacd9)
        try add("row.\(index).tOscMax9", row.tOscMax9)
        try add("row.\(index).tOscMin9", row.tOscMin9)
        try add("row.\(index).tOscZ125", row.tOscZ125)
        try add("row.\(index).tOscZ250", row.tOscZ250)
        try add("row.\(index).vMa20", row.vMa20)
        try add("row.\(index).vMa20Days", row.vMa20Days)
        try add("row.\(index).vMa20Diff", row.vMa20Diff)
        try add("row.\(index).vMa20DiffMax9", row.vMa20DiffMax9)
        try add("row.\(index).vMa20DiffMin9", row.vMa20DiffMin9)
        try add("row.\(index).vMa20DiffZ125", row.vMa20DiffZ125)
        try add("row.\(index).vMa20DiffZ250", row.vMa20DiffZ250)
        try add("row.\(index).vMa60", row.vMa60)
        try add("row.\(index).vMa60Days", row.vMa60Days)
        try add("row.\(index).vMa60Diff", row.vMa60Diff)
        try add("row.\(index).vMa60DiffMax9", row.vMa60DiffMax9)
        try add("row.\(index).vMa60DiffMin9", row.vMa60DiffMin9)
        try add("row.\(index).vMa60DiffZ125", row.vMa60DiffZ125)
        try add("row.\(index).vMa60DiffZ250", row.vMa60DiffZ250)
        try add("row.\(index).vMax9", row.vMax9)
        try add("row.\(index).vMin9", row.vMin9)
        try add("row.\(index).vZ125", row.vZ125)
        try add("row.\(index).vZ250", row.vZ250)
        try add("row.\(index).tUpdated", row.tUpdated)
    }
    return result
}

nonisolated private func digest(stock: Stock, rows: [Trade]) throws -> String {
    let values = try fields(stock: stock, rows: rows)
    var hash = SHA256()
    for key in values.keys.sorted() {
        hash.update(data: Data(key.utf8)); hash.update(data: values[key]!); hash.update(data: Data([0]))
    }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
}
