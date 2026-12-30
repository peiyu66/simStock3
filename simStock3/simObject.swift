//
//  simStock.swift
//  simStock21
//
//  Created by peiyu on 2020/6/24.
//  Copyright © 2020 peiyu. All rights reserved.
//

import Foundation 
import SwiftData

/// One cadence for the whole Yahoo batch. Quote timestamps never own this clock.
nonisolated struct YahooBatchSchedule: Codable {
    var completedAt: Date?
    var closingPassDay: Date?
    var newlyAddedStockIDs: Set<String> = []

    static func closingTrigger(_ now: Date) -> Date { twDateTime.time1330(now).addingTimeInterval(30) }
    static func automaticEnd(_ now: Date) -> Date { twDateTime.time1330(now).addingTimeInterval(300) }
    func isDue(at now: Date, manual: Bool, allowsPostCloseCatchUp: Bool = false) -> Bool {
        if manual { return true }
        guard now >= twDateTime.time0900(now),
              allowsPostCloseCatchUp || now < Self.automaticEnd(now) else { return false }
        if now >= Self.closingTrigger(now), closingPassDay != twDateTime.startOfDay(now) { return true }
        guard let completedAt, twDateTime.isSameDay(completedAt, now), completedAt <= now else { return true }
        return now.timeIntervalSince(completedAt) >= 120
    }
    mutating func finish(startedAt: Date, endedAt: Date) {
        completedAt = endedAt
        if startedAt >= Self.closingTrigger(startedAt) {
            closingPassDay = twDateTime.startOfDay(startedAt)
        }
    }
    func nextDate(asOf now: Date) -> Date? {
        guard now >= twDateTime.time0900(now), now < Self.automaticEnd(now) else { return nil }
        let ordinary: Date
        if let completedAt, twDateTime.isSameDay(completedAt, now), completedAt <= now {
            ordinary = max(now, completedAt.addingTimeInterval(120))
        } else { ordinary = now.addingTimeInterval(120) }
        let next = closingPassDay == twDateTime.startOfDay(now)
            ? ordinary : min(ordinary, max(now, Self.closingTrigger(now)))
        return next < Self.automaticEnd(now) ? next : nil
    }
}

nonisolated enum DailyPriceUpdatePolicy {
    static func shouldRequestYahoo(
        marketStatus: TWSEMarketDayStatus,
        asOf date: Date,
        hasOfficialDataForToday: Bool,
        lastSuccessfulCloseRefresh: Date?,
        calendar _: Calendar = twDateTime.calendar
    ) -> Bool {
        switch marketStatus {
        case .closed:
            return false
        case .unknown:
            // Without a reliable calendar, retain the conservative one-shot check.
            return true
        case .tradingDay:
            if twDateTime.isInSession(date) { return true }
            let marketCloseTime = twDateTime.time1330(date)
            if date >= marketCloseTime {
                guard !hasOfficialDataForToday else { return false }
                if let lastSuccessfulCloseRefresh,
                   twDateTime.isSameDay(lastSuccessfulCloseRefresh, date),
                   lastSuccessfulCloseRefresh <= date,
                   lastSuccessfulCloseRefresh >= marketCloseTime {
                    return false
                }
                return true
            }
            return false
        }
    }
}

class simObject {

    static func unifiedUpdateScope(
        requestedStocks: [Stock],
        allGroupedStocks: [Stock],
        requiresGroupCompletion: Bool
    ) -> [Stock] {
        requiresGroupCompletion ? allGroupedStocks : requestedStocks
    }

    func unifiedUpdateScope(for requestedStocks: [Stock]) -> [Stock] {
        let allGroupedStocks = (try? Stock.fetchGrouped(in: context)) ?? requestedStocks
        return Self.unifiedUpdateScope(
            requestedStocks: requestedStocks,
            allGroupedStocks: allGroupedStocks,
            requiresGroupCompletion: tech.hasPendingDataRecalculation(in: allGroupedStocks)
        )
    }

    struct DailyPriceUpdateSummary {
        let twse: TWSEUpdateSummary
        let yahoo: Technical.YahooUpdateSummary
        var pendingClosingStocks = 0
        var pendingClosingMarket = false

        var hasIncompleteWork: Bool {
            pendingClosingStocks > 0 || pendingClosingMarket || twse.hasIncompleteWork || yahoo.marketFailed || yahoo.marketCalculationDeferred
                || (!yahoo.pausedForDay && yahoo.requestedStocks > yahoo.successfulStockIDs.count)
        }

        var statusText: String {
            if yahoo.pausedForDay {
                return "\(twse.statusText)；\(twse.market.statusText)；今日未見交易，暫停自動查價"
            }
            let skippedYahooStocks = yahoo.requestedStocks - yahoo.successfulStockIDs.count
            let yahooText: String
            if skippedYahooStocks > 0 {
                yahooText = yahoo.updatedStocks > 0
                    ? "Yahoo 更新 \(yahoo.updatedStocks) 檔，略過 \(skippedYahooStocks) 檔"
                    : "Yahoo 略過 \(skippedYahooStocks) 檔"
            } else {
                if yahoo.updatedStocks > 0 {
                    yahooText = "Yahoo 更新 \(yahoo.updatedStocks) 檔"
                } else if yahoo.requestedStocks > 0 {
                    yahooText = "Yahoo 已檢查"
                } else if twse.marketDayStatus == .unknown {
                    yahooText = "Yahoo 尚未查詢（交易日待確認）"
                } else {
                    yahooText = pendingClosingStocks > 0 ? "Yahoo 尚待取得收盤行情" : "Yahoo 無需查詢"
                }
            }
            let marketText = pendingClosingMarket && !yahoo.marketFailed ? "大盤收盤行情尚待確認"
                : yahoo.marketCalculationDeferred ? "大盤當日行情已保存，前態尚待確認或計算"
                : yahoo.marketUpdated ? "大盤當日指數已更新"
                : (yahoo.marketFailed ? "大盤當日指數查詢失敗" : twse.market.statusText)
            let provisional = twse.previousMarketStockIDs.isEmpty ? "" : "；\(twse.previousMarketStockIDs.count) 檔暫算（沿用前一交易日大盤）"
            let stockText = pendingClosingStocks > 0
                ? twse.statusText.replacingOccurrences(of: "股價已是最新，歷史資料也已補齊", with: "歷史資料已補齊")
                    .replacingOccurrences(of: "近期股價已是最新", with: "近期正式資料已檢查")
                    + "；\(pendingClosingStocks) 檔收盤行情尚待確認"
                : twse.statusText
            return "\(stockText)；\(yahooText)；\(marketText)\(provisional)"
        }
    }

    struct TWSEUpdateSummary {
        var timings = PriceUpdateTimings()
        var requestedMonths = 0
        var failedMonths = 0
        var remainingHistoryMonths = 0
        var remainingRecentMonths = 0
        var reachedBatchLimit = false
        var incompleteHistoryStockIDs: Set<String> = []
        var forwardFailedStockIDs: Set<String> = []
        var officialDataTodayStockIDs: Set<String> = []
        var marketDayStatus: TWSEMarketDayStatus = .unknown
        var expectedCompletedTradingDay: Date?
        var userActions = UserActionRecalculationSummary()
        var migratedDataRuleStocks = 0
        var market = MarketDataStore.UpdateSummary()
        var realtimeBlockedStockIDs: Set<String> = []
        var provisionalStockIDs: Set<String> = []
        var previousMarketStockIDs: Set<String> = []
        var calculatedStockIDs: Set<String> = []
        var technicalOnlyStockIDs: Set<String> = []
        var historyCoverageSaveFailed = false
        var wasInterrupted = false
        var pendingCalculationStockIDs: Set<String> = []
        var checkedWithoutNewPriceStockIDs: Set<String> = []
        var latestOfficialDate: Date?

        var hasIncompleteWork: Bool {
            historyCoverageSaveFailed || wasInterrupted || marketDayStatus == .unknown
                || failedMonths > 0 || remainingHistoryMonths > 0 || remainingRecentMonths > 0
                || !forwardFailedStockIDs.isEmpty || !pendingCalculationStockIDs.isEmpty || market.hasIncompleteWork
        }

        var continuationProgress: TWSEBatchProgress? {
            TWSEBatchProgress.make(
                stockHistoryMonths: remainingHistoryMonths,
                stockRecentMonths: remainingRecentMonths,
                marketMonths: market.remainingHistoryMonths + market.remainingRecentMonths,
                requestedMonths: requestedMonths + market.requestedMonths,
                failedMonths: failedMonths + market.failedMonths,
                reachedBatchLimit: reachedBatchLimit || market.reachedBatchLimit
            )
        }

        func permitsRealtimeSimulation(for stockID: String) -> Bool {
            !forwardFailedStockIDs.contains(stockID)
                && !realtimeBlockedStockIDs.contains(stockID)
        }

        var statusText: String {
            let source: String
            if historyCoverageSaveFailed {
                source = "歷史完整性紀錄保存失敗，保留待辦，請重新更新"
            } else if wasInterrupted {
                source = "更新已中斷，已保存行情與待重算範圍"
            } else if marketDayStatus == .unknown {
                source = "交易日尚未確認，保留已保存行情"
            } else if !checkedWithoutNewPriceStockIDs.isEmpty && failedMonths == 0 {
                source = "本盤段已查詢完成" + (latestOfficialDate.map {
                    "；最新正式行情\(twDateTime.stringFromDate($0, format: "MM/dd"))"
                } ?? "；來源尚無新行情")
            } else if requestedMonths == 0 {
                source = remainingRecentMonths > 0 || !forwardFailedStockIDs.isEmpty
                    ? "近期正式股價尚未補齊"
                    : (remainingHistoryMonths > 0 ? "近期股價已是最新" : "股價已是最新，歷史資料也已補齊")
            } else if failedMonths == 0 {
                source = "股價下載完成（共 \(requestedMonths) 個月份）"
            } else {
                source = "部分下載完成：\(requestedMonths - failedMonths)/\(requestedMonths) 個月份成功"
            }
            var parts = [source]
            if remainingHistoryMonths > 0 { parts.append("歷史尚待補 \(remainingHistoryMonths) 個月份") }
            if remainingRecentMonths > 0 { parts.append("近期尚待補 \(remainingRecentMonths) 個月份") }
            if !calculatedStockIDs.isEmpty { parts.append("已依現有資料計算 \(calculatedStockIDs.count) 檔") }
            if !technicalOnlyStockIDs.isEmpty { parts.append("\(technicalOnlyStockIDs.count) 檔尚未滿一年，僅計算技術值") }
            if !pendingCalculationStockIDs.isEmpty { parts.append("模擬待重算（\(pendingCalculationStockIDs.count) 檔）") }
            return parts.joined(separator: "；")
        }
    }

    private var context: ModelContext
    private let marketStore: MarketDataStore

    var stocks:[Stock] = []


    let tech:Technical
    let simulationInputs: SimulationInputWriter

    init(modelContext: ModelContext, tradingCalendar: TWSETradingCalendar = .shared,
         marketSession: URLSession = .shared, marketRetryDelays: [TimeInterval] = [15, 30, 60]) {
        self.context = modelContext
        self.marketStore = MarketDataStore(modelContext: modelContext, session: marketSession, retryDelays: marketRetryDelays)
        let technical = Technical(modelContext: modelContext, tradingCalendar: tradingCalendar, priceSession: marketSession)
        self.tech = technical
        self.simulationInputs = SimulationInputWriter(context: modelContext, technical: technical)

        defaults.bootstrapIfNeeded()
        self.stocks =  getStocks()
        if self.stocks.count == 0 {
            let group1:[(sId:String,sName:String)] = [
//                (sId:"3653", sName:"健策"),
                (sId:"3017", sName:"奇鋐"),
//                (sId:"2368", sName:"金像電"),
                (sId:"2330", sName:"台積電")]
            self.newStock(stocks: group1, group: "股群_1")
            
            let group2:[(sId:String,sName:String)] = [
//                (sId:"2324", sName:"仁寶"),
//                (sId:"1301", sName:"台塑"),
                (sId:"1216", sName:"統一"),
                (sId:"2317", sName:"鴻海")]
            self.newStock(stocks: group2, group: "股群_2")

            self.stocks =  getStocks()
        }
        if let repairedCount = try? Stock.repairUserActionSummaries(for: self.stocks, in: context),
           repairedCount > 0 {
            NSLog("已修復 \(repairedCount) 檔股票的人工操作摘要。")
        }
        UpdateWorkLedger.shared(in: context).refresh()
    }
        
    func getStocks(_ searchText:[String]?=nil) -> [Stock] {
        guard let searchText, !searchText.isEmpty else {
            return (try? Stock.fetchGrouped(in: context)) ?? []
        }
        return ((try? Stock.fetch(
            in: context,
            sId: searchText,
            sName: searchText
        )) ?? []).filter { !$0.group.isEmpty }
    }
        
    private func needsForwardUpdate(for stock: Stock, through completedDay: Date?,
                                    readSession: OfficialPriceReadSession? = nil, endpointOnly: Bool = false) -> Bool {
        guard let completedDay else { return false }
        if let proof = readSession?.ledger.proof(for: stock) {
            return proof.latestOfficial.map { twDateTime.startOfDay($0) < completedDay } ?? true
        }
        let latest: Trade?
        if endpointOnly {
            latest = try? Trade.latestUsableOfficial(in: context, for: stock)
        } else if let readSession {
            latest = (try? readSession.stockTrades(stock))?.last { $0.hasUsableOfficialPrice }
        } else {
            latest = try? Trade.fetch(in: context, for: stock, start: stock.dateRequestStart, TWSE: true, ascending: false)
                .first(where: \.hasUsableOfficialPrice)
        }
        guard let latest else { return true }
        return twDateTime.startOfDay(latest.dateTime) < completedDay
    }

    /// Freeze actual work subjects before downloading; reuse through continued
    /// batches and replay phases. Merely inspecting current data isn't work.
    func officialUpdateProgress(stocks: [Stock], allGroupedStocks: [Stock],
                                through completedDay: Date?,
                                readSession: OfficialPriceReadSession? = nil) -> OperationProgress {
        let pendingIDs = Set(tech.stocksRequiringRecalculation(in: stocks, readSession: readSession).map(\.sId))
        let inputStocks = stocks.filter { stock in
            if needsForwardUpdate(for: stock, through: completedDay, readSession: readSession) || pendingIDs.contains(stock.sId) {
                return true
            }
            if readSession?.ledger.sourceIsComplete(stock, through: completedDay) == true { return false }
            return completedDay.map { !stock.unconfirmedHistoryMonths(through: $0).isEmpty } ?? false
        }
        let needsMarketWork = marketStore.inputPlan(stocks: allGroupedStocks,
            through: completedDay, readSession: readSession)?.hasWork == true
        return OperationProgress(subjects:
            inputStocks.map { .stock($0.sId) } + (needsMarketWork ? [.market] : []))
    }

    struct ProvisionalNoPriceWork {
        let expectedCompletedTradingDay: Date
        let stockHistoryReads: Int
        let marketHistoryReads: Int
    }

    /// Read-only preflight for automatic foreground checks. Always checks the
    /// whole current group; no rows or completion timestamps are changed.
    func provisionalNoPriceWork(asOf date: Date) async -> ProvisionalNoPriceWork? {
        guard let snapshot = await tech.provisionalTradingCalendar(for: date) else { return nil }
        let status = TWSETradingCalendar.status(for: date, snapshot: snapshot)
        let calendar = twDateTime.calendar
        let minutes = calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date)
        guard status == .closed || (status == .tradingDay && (minutes < 9 * 60 || minutes >= 15 * 60 + 35)),
              let cutoff = TWSETradingCalendar.latestCompletedTradingDay(asOf: date, snapshot: snapshot),
              let stocks = try? Stock.fetchGrouped(in: context), !stocks.isEmpty else { return nil }
        let reads = OfficialPriceReadSession(context: context)
        guard tech.stocksRequiringRecalculation(in: stocks, readSession: reads).isEmpty else { return nil }
        for stock in stocks {
            if reads.ledger.stockQueryNeedsRetry(stock, segment: cutoff) { return nil }
            if reads.ledger.sourceIsComplete(stock, through: cutoff) { continue }
            guard let trades = try? reads.stockTrades(stock),
                  trades.contains(where: { $0.hasUsableOfficialPrice }),
                  stock.unconfirmedHistoryMonths(through: cutoff).isEmpty,
                  !needsForwardUpdate(for: stock, through: cutoff, readSession: reads) else { return nil }
        }
        // Explicitly require authoritative market history at both ends. A
        // Yahoo row must not make a missing official history month look covered.
        if let floor = MarketDataStore.requiredStartMonth(for: stocks),
           reads.ledger.marketProof(floor: floor, cutoff: cutoff) != nil {
            return ProvisionalNoPriceWork(expectedCompletedTradingDay: cutoff,
                stockHistoryReads: reads.stockHistoryReads, marketHistoryReads: reads.marketHistoryReads)
        }
        guard let floor = MarketDataStore.requiredStartMonth(for: stocks),
              let days = try? reads.marketDays(from: floor),
              let first = days.first(where: \.isOfficial),
              twDateTime.startOfMonth(first.dateTime) <= floor,
              let plan = marketStore.inputPlan(stocks: stocks, through: cutoff, readSession: reads),
              !plan.hasWork, plan.isInputComplete else { return nil }
        return ProvisionalNoPriceWork(expectedCompletedTradingDay: cutoff,
            stockHistoryReads: reads.stockHistoryReads, marketHistoryReads: reads.marketHistoryReads)
    }

    @MainActor
    func updateTWSEPrices(
        stocks sourceStocks: [Stock]? = nil,
        asOf: Date = twDateTime.now(),
        clock: @escaping () -> Date = twDateTime.now,
        onProgress: ((String) -> Void)? = nil,
        onRecalculationProgress: ((String) -> Void)? = nil,
        onBatchCompletion: ((TWSEBatchProgress) async -> Int?)? = nil,
        allowsLiveFallback: Bool = false,
        forceQuery: Bool = false,
        confinesStockScope: Bool = false,
        onStockInputsSaved: ((TWSEMarketDayStatus) async -> Void)? = nil,
        onMarketInputsSaved: ((Bool) async -> Bool)? = nil,
        protectBackgroundHistory: (() -> Bool)? = nil,
        prepareProgressiveYahoo: ((TWSEMarketDayStatus) -> Bool)? = nil,
        runProgressiveYahoo: ((@escaping (Stock) async -> Void) async -> Void)? = nil,
        onStockPublished: ((Stock) -> Void)? = nil
    ) async -> TWSEUpdateSummary {
        let requestedStocks = (sourceStocks ?? self.stocks).filter { !$0.group.isEmpty }
        let allGroupedStocks = confinesStockScope ? requestedStocks
            : ((try? Stock.fetchGrouped(in: context)) ?? requestedStocks)
        var targetStocks = confinesStockScope ? requestedStocks : unifiedUpdateScope(for: requestedStocks)
        guard !targetStocks.isEmpty else { return TWSEUpdateSummary() }

        tech.countTWSE = targetStocks.count
        tech.progressTWSE = 0
        tech.errorTWSE = 0
        defer {
            tech.progressTWSE = nil
            tech.countTWSE = nil
        }

        // Each source saves independently. Available stock T and market T run
        // independently; the shared executor settles only the safe S prefix.
        let started = ProcessInfo.processInfo.systemUptime
        let windowsBefore = Stock.calculationWindowBuildCount
        let windowScansBefore = Stock.calculationWindowInputScanCount
        let observedBefore = Stock.calculationWindowObservedRowCount
        let p10Before = tech.p10ExecutionCount
        let ledger = UpdateWorkLedger.shared(in: context)
        let journalBefore = ledger.journalReads
        let changesBefore = ledger.changedTransactions
        if await tech.needsTradingCalendarRefreshWait(for: asOf) {
            onProgress?("正在確認交易日曆…")
        } else {
            onProgress?("正在檢查本機股價完整性…")
        }
        let calendarDecision = await tech.refreshTradingCalendar(for: asOf)
        let calendarFinished = ProcessInfo.processInfo.systemUptime
        var expectedCompletedTradingDay = await tech.latestCompletedTWSETradingDay(asOf: asOf)
        // Yahoo's day-only pause does not change the TWSE query segment.
        let querySegment = expectedCompletedTradingDay
        let previousTradingDay = await tech.latestCompletedTWSETradingDay(asOf: twDateTime.startOfDay(asOf))
        if allowsLiveFallback, !confinesStockScope, await tech.isYahooPaused(asOf: asOf) {
            expectedCompletedTradingDay = previousTradingDay
        }
        if allowsLiveFallback, calendarDecision.status == .tradingDay, let previousTradingDay {
            tech.liveMarketContext = .init(asOf: asOf, previousTradingDay: previousTradingDay)
        }
        defer { tech.liveMarketContext = nil }
        var didRunStockQuotePhase = false
        var progressiveYahoo = false
        // Do not plan from an expired snapshot while its refresh is suspended.
        let reads = OfficialPriceReadSession(context: context)
        let lookupReloadsBefore = tech.marketLookupReloadCount
        onProgress?("正在檢查本機股價完整性…")
        if !confinesStockScope,
           marketStore.inputPlan(stocks: allGroupedStocks, through: expectedCompletedTradingDay, readSession: reads)?.hasWork == true {
            targetStocks = allGroupedStocks
            tech.countTWSE = targetStocks.count
        }
        do {
            try reads.prepareSourceEvidence(for: targetStocks)
            let legacyStocks = targetStocks.filter { $0.confirmedHistory.legacyAdoptionCompleted != true }
            if !legacyStocks.isEmpty {
                let marketDays = try reads.marketDays(from: MarketDataStore.requiredStartMonth(for: legacyStocks) ?? .distantFuture)
                for stock in legacyStocks {
                    try tech.adoptLegacyHistoryCoverage(for: stock, trades: reads.stockTrades(stock), marketDays: marketDays)
                }
            }
        } catch {
            // A failed source checkpoint is not a successful update. Previously
            // saved receipts remain intact; retry the uncommitted adoption later.
            var failed = TWSEUpdateSummary(marketDayStatus: calendarDecision.status,
                expectedCompletedTradingDay: expectedCompletedTradingDay)
            failed.historyCoverageSaveFailed = true
            failed.realtimeBlockedStockIDs = Set(targetStocks.map(\.sId))
            failed.remainingHistoryMonths = targetStocks.reduce(0) { total, stock in
                let last = (try? reads.stockTrades(stock))?.last(where: \.hasUsableOfficialPrice)?.dateTime
                return total + stock.unconfirmedHistoryMonths(through: last ?? expectedCompletedTradingDay ?? asOf).count
            }
            return failed
        }
        var marketSummary = MarketDataStore.UpdateSummary()
        var summary = TWSEUpdateSummary()
        let currentMonth = twDateTime.startOfMonth(querySegment ?? asOf)
        var maximumMonthsPerSource = 6
        // In-session cursors avoid repeating a completed batch. Across restarts,
        // saved authoritative coverage is the checkpoint for every stock.
        var nextForwardMonths: [String: Date] = [:]
        var nextMarketForwardMonth: Date?
        var totalRequestedMonths = 0
        var totalMarketRequestedMonths = 0
        var totalMarketDays = 0
        var totalUserActions = UserActionRecalculationSummary()
        var totalMigratedStocks = 0
        var previousRemainingMonths: Int?

        func months(from firstMonth: Date, through lastMonth: Date) -> [Date] {
            guard firstMonth <= lastMonth else { return [] }
            var result: [Date] = []
            var month = firstMonth
            while month <= lastMonth {
                result.append(month)
                guard let next = twDateTime.calendar.date(byAdding: .month, value: 1, to: month) else {
                    break
                }
                month = twDateTime.startOfMonth(next)
            }
            return result
        }

        func requestMonth(_ month: Date, for stock: Stock, phase: String) async -> Bool {
            summary.requestedMonths += 1
            let monthText = twDateTime.stringFromDate(month, format: "yyyy/MM")
            onProgress?(operationProgress.message(for: .stock(stock.sId),
                "\(stock.sId) \(stock.sName) \(phase) \(monthText)"))
            let previousRevision = tech.officialPriceRevision
            let succeeded = await tech.twseRequestAsync(
                stock: stock,
                dateStart: month,
                recalculate: false,
                clock: clock
            )
            if tech.officialPriceRevision != previousRevision { reads.invalidateStock(stock) }
            reads.refreshChanges()
            if !succeeded {
                summary.failedMonths += 1
            }
            try? await Task.sleep(for: .seconds(1.5))
            return succeeded
        }

        func latestOfficialTrade(for stock: Stock) -> Trade? {
            if let date = reads.ledger.proof(for: stock)?.latestOfficial {
                return try? Trade.fetch(in: context, for: stock, start: date, TWSE: true, fetchLimit: 1, ascending: true).first
            }
            return (try? reads.stockTrades(stock))?.last { $0.hasUsableOfficialPrice }
        }

        func hasOfficialDataForToday(for stock: Stock) -> Bool {
            guard let latestOfficialTrade = latestOfficialTrade(for: stock) else {
                return false
            }
            return twDateTime.startOfDay(latestOfficialTrade.dateTime) >= twDateTime.startOfDay(asOf)
        }

        func remainingHistoryMonthCount(for stock: Stock) -> Int {
            if reads.ledger.sourceIsComplete(stock, through: expectedCompletedTradingDay) { return 0 }
            // Recent catch-up has a separate count; historical confirmation
            // ends at the last actually saved official day.
            return stock.unconfirmedHistoryMonths(through:
                latestOfficialTrade(for: stock)?.dateTime ?? expectedCompletedTradingDay ?? asOf).count
        }

        func stockInputsReady(for stock: Stock, endpointOnly: Bool = false) -> Bool {
            guard !Task.isCancelled, let expected = expectedCompletedTradingDay,
                  (reads.ledger.proof(for: stock)?.window ?? stock.calculationWindow).hasSimulationDates else { return false }
            // Today's unpublished official close must not block a provisional
            // calculation. Older missing official inputs still block replay.
            // Keep each source's own expected boundary. Resolving the market
            // to an older available date must not excuse a failed stock check.
            let requiredDay = tech.liveMarketContext != nil ? min(expected, previousTradingDay ?? expected) : expected
            return !needsForwardUpdate(for: stock, through: requiredDay, readSession: reads, endpointOnly: endpointOnly)
                || reads.ledger.hasCheckedStockSequence(stock, through: requiredDay, asOf: clock())
        }

        var marketCutoff = querySegment

        func refreshCheckedMarketSequence() {
            tech.checkedMarketSequence = nil
            guard let floor = MarketDataStore.requiredStartMonth(for: allGroupedStocks),
                  let through = confinesStockScope ? marketCutoff : expectedCompletedTradingDay, floor <= through,
                  reads.ledger.hasCheckedMarketSequence(floor: floor, through: through, asOf: clock()),
                  let plan = marketStore.inputPlan(stocks: allGroupedStocks, through: through, readSession: reads),
                  plan.months.isEmpty else { return }
            // A completed update accepts the saved source sequence, including
            // missing dates. Unfinished requests remain work; absent rows do not.
            tech.checkedMarketSequence = floor...through
        }
        let originalCheckedSequence = tech.checkedMarketSequence
        defer { tech.checkedMarketSequence = originalCheckedSequence }

        func resolveAvailableLiveMarket() -> Bool {
            guard let live = tech.liveMarketContext, let previousTradingDay else { return false }
            if tech.marketReadinessObservation(on: previousTradingDay).map({
                $0.isOfficial && $0.hasSimulationValues && twDateTime.isSameDay($0.date, previousTradingDay)
            }) == true { return true }
            guard let available = marketStore.checkedPreviousMarketDate(stocks: allGroupedStocks,
                through: previousTradingDay, asOf: clock(), readSession: reads),
                  tech.marketReadinessObservation(on: available)?.hasSimulationValues == true else { return false }
            tech.liveMarketContext = .init(asOf: live.asOf, previousTradingDay: available)
            return true
        }
        var liveMarketInputsReady = false

        let operationProgress = officialUpdateProgress(stocks: targetStocks,
            allGroupedStocks: allGroupedStocks, through: expectedCompletedTradingDay, readSession: reads)
        tech.countTWSE = operationProgress.subjects.count

        while true {
            if Task.isCancelled { break }
            summary = TWSEUpdateSummary(
                marketDayStatus: calendarDecision.status,
                expectedCompletedTradingDay: expectedCompletedTradingDay,
                market: marketSummary
            )

            for stock in targetStocks {
                if Task.isCancelled { break }
                guard querySegment != nil else { continue }
                tech.progressTWSE = operationProgress.position(of: .stock(stock.sId)) ?? 0
                if !forceQuery, !reads.ledger.stockQueryNeedsRetry(stock, segment: querySegment),
                   reads.ledger.sourceIsComplete(stock, through: querySegment) {
                    if hasOfficialDataForToday(for: stock) { summary.officialDataTodayStockIDs.insert(stock.sId) }
                    continue
                }

                // Recent work uses the official endpoint plus this segment's
                // query receipt. Manual/failed checks remain retryable; Yahoo
                // intraday prices cannot complete a TWSE source check.
                let latestTWSETrade = latestOfficialTrade(for: stock)
                let firstForwardMonth = nextForwardMonths[stock.sId] ?? latestTWSETrade.map {
                    twDateTime.startOfMonth($0.dateTime)
                } ?? currentMonth
                var didCompleteForwardUpdate = true
                var requestedStockMonths = 0
                let queryScope = (stock.group, stock.dateRequestStart)
                let needsQuery = forceQuery || reads.ledger.stockQueryNeedsRetry(stock, segment: querySegment)
                    || (!reads.ledger.hasStockQuery(stock, segment: querySegment)
                    && needsForwardUpdate(for: stock, through: querySegment, readSession: reads))
                if needsQuery {
                    // A failed explicit recheck must remain retryable rather
                    // than fall back to an earlier successful receipt.
                    reads.ledger.beginStockQuery(stock, segment: querySegment, at: clock())
                    try? reads.ledger.persist()
                    let forwardMonths = months(from: firstForwardMonth, through: currentMonth)
                    for month in forwardMonths.prefix(maximumMonthsPerSource) {
                        if Task.isCancelled { didCompleteForwardUpdate = false; break }
                        if (forwardMonths.count > 1 || month < currentMonth),
                           let protectBackgroundHistory, !protectBackgroundHistory() {
                            summary.historyCoverageSaveFailed = true
                            didCompleteForwardUpdate = false
                            break
                        }
                        requestedStockMonths += 1
                        if !(await requestMonth(month, for: stock, phase: "補齊近期股價")) {
                            didCompleteForwardUpdate = false
                            summary.forwardFailedStockIDs.insert(stock.sId)
                            break
                        }
                        nextForwardMonths[stock.sId] = twDateTime.calendar.date(byAdding: .month, value: 1, to: month)
                    }
                    let deferredMonths = max(0, forwardMonths.count - requestedStockMonths)
                    if deferredMonths > 0 {
                        summary.remainingRecentMonths += deferredMonths
                        summary.reachedBatchLimit = requestedStockMonths == maximumMonthsPerSource
                            || summary.reachedBatchLimit
                        didCompleteForwardUpdate = false
                    }
                }

                // A fully parsed/saved response may legitimately contain no
                // new day. That is a successful check, not a source failure.
                func rememberSuccessfulQuery() {
                    guard needsQuery, didCompleteForwardUpdate, !Task.isCancelled,
                          queryScope.0 == stock.group, queryScope.1 == stock.dateRequestStart else { return }
                    reads.refreshChanges()
                    reads.ledger.rememberStockQuery(stock, segment: querySegment, checkedAt: clock())
                    do { try reads.ledger.persist() }
                    catch { simLog.addLog("\(stock.sId) 查詢完成紀錄未保存：\(error)") }
                }
                // Keep this successful source checkpoint even if a later
                // stock or historical batch fails or the user cancels.
                rememberSuccessfulQuery()
                if needsQuery && (!didCompleteForwardUpdate || Task.isCancelled) {
                    // A preceding month may have saved new raw inputs and
                    // invalidated the original in-flight marker. Preserve the
                    // unfinished query against that newly saved scope too.
                    reads.refreshChanges()
                    reads.ledger.beginStockQuery(stock, segment: querySegment, at: clock())
                    try? reads.ledger.persist()
                }
                if hasOfficialDataForToday(for: stock) {
                    summary.officialDataTodayStockIDs.insert(stock.sId)
                }

                // Fill older missing history first, then confirm retained
                // legacy months whose source receipts are unknown. Checkpoints
                // survive cancellation/restart, including unchanged responses.
                guard didCompleteForwardUpdate,
                      let latestTrade = latestOfficialTrade(for: stock) else {
                    continue
                }
                let unconfirmed = stock.unconfirmedHistoryMonths(through: latestTrade.dateTime).reversed()
                // Saved month receipts already answer whether there is older
                // work. A successful unchanged segment needs no history scan.
                guard !unconfirmed.isEmpty,
                      let earliestTrade = (try? reads.stockTrades(stock))?.first(where: { $0.hasUsableOfficialPrice }) else { continue }
                let earliestMonth = twDateTime.startOfMonth(earliestTrade.dateTime)
                let historyMonths = unconfirmed.filter { $0 < earliestMonth }
                    + unconfirmed.filter { $0 >= earliestMonth }
                for historyMonth in historyMonths.prefix(max(0, maximumMonthsPerSource - requestedStockMonths)) {
                    if Task.isCancelled { break }
                    if let protectBackgroundHistory, !protectBackgroundHistory() {
                        summary.historyCoverageSaveFailed = true
                        break
                    }
                    requestedStockMonths += 1
                    if !(await requestMonth(historyMonth, for: stock, phase: "補齊歷史股價")) {
                        break
                    }
                }
                if remainingHistoryMonthCount(for: stock) > 0 && requestedStockMonths == maximumMonthsPerSource {
                    summary.reachedBatchLimit = true
                }
                rememberSuccessfulQuery()
            }

            try? context.save()
            for stock in targetStocks {
                let remaining = remainingHistoryMonthCount(for: stock)
                if remaining > 0 {
                    summary.remainingHistoryMonths += remaining
                    summary.incompleteHistoryStockIDs.insert(stock.sId)
                }
            }

            if !didRunStockQuotePhase && !Task.isCancelled {
                didRunStockQuotePhase = true
                if calendarDecision.status == .tradingDay {
                    // Do not move Yahoo ahead of a historical continuation or a
                    // data-rule migration. Normal intraday rounds wait for all
                    // official sources and the shared market quote first.
                    if let prepareProgressiveYahoo, runProgressiveYahoo != nil,
                       !confinesStockScope, onStockPublished != nil,
                       asOf >= twDateTime.time0900(asOf), asOf < twDateTime.time1330(asOf),
                       summary.remainingHistoryMonths == 0, summary.remainingRecentMonths == 0,
                       !summary.reachedBatchLimit, !summary.historyCoverageSaveFailed,
                       !targetStocks.contains(where: \.requiresHistoryRebuild),
                       !tech.hasPendingDataRuleMigration(in: targetStocks),
                       let marketPlan = marketStore.inputPlan(stocks: allGroupedStocks,
                           through: marketCutoff, readSession: reads),
                       !marketPlan.requiresTechnicalRebuild,
                       marketPlan.months.allSatisfy({ $0 == marketPlan.targetMonth }) {
                        progressiveYahoo = prepareProgressiveYahoo(calendarDecision.status)
                    }
                    if !progressiveYahoo, let onStockInputsSaved {
                        await onStockInputsSaved(calendarDecision.status)
                        reads.refreshChanges()
                    }
                }
                // Keep saved stock inputs pending until the final market input.
                // The common tail also calculates available data after source
                // failure or declined continuation; Task cancellation keeps dirty work.
            }
            // When today's stock input is provisional, an already usable
            // prior market state is sufficient. Official stock input still
            // requires the official market history through its own date.
            if confinesStockScope, let stock = requestedStocks.first,
               let previousTradingDay, let querySegment, querySegment > previousTradingDay,
               let latest = try? Trade.last(in: context, for: stock),
               !latest.hasUsableOfficialPrice || twDateTime.startOfDay(latest.dateTime) < querySegment {
                marketCutoff = previousTradingDay
            }
            marketSummary = await marketStore.update(
                stocks: allGroupedStocks,
                through: marketCutoff,
                maximumHistoryMonths: maximumMonthsPerSource,
                forwardStartMonth: nextMarketForwardMonth,
                readSession: reads,
                forceQuery: forceQuery && !confinesStockScope,
                checkedAt: clock(),
                protectBackgroundHistory: protectBackgroundHistory,
                onProgress: { message in
                    onProgress?(operationProgress.message(for: .market, message))
                }
            )
            if marketSummary.insertedOrUpdatedDays > 0 || marketSummary.requiresTechnicalRebuild {
                tech.invalidateMarketPricePathLookup()
            }
            nextMarketForwardMonth = marketSummary.nextForwardMonth ?? nextMarketForwardMonth
            summary.market = marketSummary

            totalUserActions.merge(summary.userActions)
            totalMigratedStocks += summary.migratedDataRuleStocks
            totalRequestedMonths += summary.requestedMonths
            totalMarketRequestedMonths += marketSummary.requestedMonths
            totalMarketDays += marketSummary.insertedOrUpdatedDays
            let progress = summary.continuationProgress
            // A successful response that does not advance coverage must not
            // generate an endless series of continuation prompts.
            if let progress,
               progress.remainingMonths < (previousRemainingMonths ?? Int.max),
               !Task.isCancelled,
               let onBatchCompletion,
               let months = await onBatchCompletion(progress),
               TWSEBatchProgress.monthChoices.contains(months) {
                previousRemainingMonths = progress.remainingMonths
                maximumMonthsPerSource = months
                // User confirmation suspends this pass; another operation may have changed inputs.
                reads.invalidateAll()
                reads.refreshChanges()
                continue
            }
            break
        }
        summary.userActions = totalUserActions
        summary.migratedDataRuleStocks = totalMigratedStocks
        summary.requestedMonths = totalRequestedMonths
        marketSummary.requestedMonths = totalMarketRequestedMonths
        marketSummary.insertedOrUpdatedDays = totalMarketDays

        // Raw source success is durable. Recalculation readiness is evaluated
        // per stock after the last market input, independently of source failures.
        if !Task.isCancelled, marketSummary.requiresTechnicalRebuild {
            do {
                (onRecalculationProgress ?? onProgress)?(operationProgress.message(for: .market,
                    "大盤 正在重算技術數值"))
                if onStockPublished != nil { try await marketStore.rebuildPricePathInBackground() }
                else { try marketStore.rebuildPricePath() }
                reads.invalidateMarket(source: false)
                marketSummary.requiresTechnicalRebuild = (try? reads.marketDays(
                    from: MarketDataStore.requiredStartMonth(for: allGroupedStocks) ?? .distantFuture))?.contains {
                    !$0.hasCurrentTechnicalValues
                } ?? true
                marketSummary.isReadyForSimulation = marketSummary.isInputComplete
                    && !marketSummary.requiresTechnicalRebuild
            } catch {
                simLog.addLog("大盤技術數值統一重算失敗：\(error)")
                marketSummary.isReadyForSimulation = false
            }
        }
        refreshCheckedMarketSequence()
        if !Task.isCancelled, let onMarketInputsSaved {
            // Missing early months do not erase a usable bounded prior window.
            // This is source/technical readiness, not a claim of complete history.
            liveMarketInputsReady = resolveAvailableLiveMarket()
            let needsMarketQuote = !confinesStockScope || (!liveMarketInputsReady
                && tech.marketReadinessObservation(on: asOf)?.hasSimulationValues != true)
            let changed = needsMarketQuote
                ? await onMarketInputsSaved(liveMarketInputsReady || marketSummary.isReadyForSimulation) : false
            if changed {
                reads.refreshChanges()
                tech.invalidateMarketPricePathLookup()
                // A shared market revision affects every grouped stock, even
                // when the user requested a single stock's price update.
                if !confinesStockScope { targetStocks = allGroupedStocks }
            }
        }
        summary.market = marketSummary

        var recalculationFailedStockIDs: Set<String> = []
        var progressiveHandledIDs: Set<String> = []

        func markMarketDependency(_ stock: Stock) {
            guard tech.liveMarketContext != nil,
                  let latest = try? Trade.last(in: context, for: stock),
                  twDateTime.startOfDay(latest.dateTime) == twDateTime.startOfDay(asOf) else { return }
            let market = tech.marketReadinessObservation(on: latest.dateTime)
            if latest.simMarketSourceDate == nil
                || latest.simMarketSourceDate != market?.date
                || latest.simMarketQuoteTime != market?.quoteTime {
                let today = twDateTime.startOfDay(asOf)
                stock.simulationDirtyFrom = min(stock.simulationDirtyFrom ?? today, today)
            }
        }

        func settleRecalculation(_ stock: Stock, canUseLiveInputs: Bool,
                                 progress: OperationProgress) async {
            guard !Task.isCancelled else { return }
            let live = tech.liveMarketContext
            if live != nil && !canUseLiveInputs { tech.liveMarketContext = nil }
            defer { tech.liveMarketContext = live }
            tech.progressTWSE = progress.position(of: .stock(stock.sId)) ?? 0
            let neededDataRuleMigration = tech.hasPendingDataRuleMigration(in: [stock])
            do {
                let actions = try await tech.recoverOrMigrateRecalculationState(for: stock, readSession: reads,
                    foregroundAsOf: onStockPublished != nil ? asOf : nil) { message in
                    (onRecalculationProgress ?? onProgress)?(progress.message(for: .stock(stock.sId),
                        "\(stock.sId) \(stock.sName) \(message)"))
                }
                summary.userActions.merge(actions)
                let trace = tech.lastRecalculationTrace
                if !trace.technicalDates.isEmpty || !trace.simulationDates.isEmpty {
                    summary.calculatedStockIDs.insert(stock.sId)
                }
                if !stock.calculationWindow.hasSimulationDates {
                    summary.technicalOnlyStockIDs.insert(stock.sId)
                }
                if neededDataRuleMigration, !tech.hasPendingDataRuleMigration(in: [stock]) {
                    summary.migratedDataRuleStocks += 1
                }
            } catch {
                tech.errorTWSE += 1
                recalculationFailedStockIDs.insert(stock.sId)
                (onRecalculationProgress ?? onProgress)?(progress.message(for: .stock(stock.sId),
                    "\(stock.sId) \(stock.sName) 重算恢復失敗"))
                simLog.addLog("\(stock.sId)\(stock.sName) 重算恢復失敗：\(error)")
            }
        }

        func stockReady(_ stock: Stock) -> Bool {
            guard stockInputsReady(for: stock), !tech.hasPendingDataRecalculation(in: [stock]),
                  let last = try? Trade.last(in: context, for: stock) else { return false }
            return tech.marketReadinessObservation(on: last.dateTime)?.hasSimulationValues == true
        }

        func recordProvisional(_ stocks: [Stock]) {
            for stock in stocks {
                if let latest = try? Trade.last(in: context, for: stock), latest.simMarketIsProvisional {
                    summary.provisionalStockIDs.insert(stock.sId)
                    if latest.isUsingPreviousMarketInput { summary.previousMarketStockIDs.insert(stock.sId) }
                }
            }
        }

        func refreshScenarios(_ stocks: [Stock]) {
            guard tech.liveMarketContext != nil, !stocks.isEmpty else { return }
            tech.refreshLivePriceScenarios(stocks, readSession: reads)
            recordProvisional(stocks)
        }

        // Only the ordinary foreground mode reaches this hook, after every
        // official source and the shared Yahoo market phase has finished.
        if progressiveYahoo, !Task.isCancelled, let runProgressiveYahoo {
            // A market revision invalidates every already-existing live stock,
            // even one that has not received its Yahoo reply yet. Save those
            // retry boundaries before publishing a different stock; cancellation
            // must not leave a stale shared-market result looking authoritative.
            for stock in targetStocks { markMarketDependency(stock) }
            var canPublishProgressively = true
            do {
                if context.hasChanges { try context.save() }
                reads.refreshChanges()
            } catch {
                canPublishProgressively = false
                simLog.addLog("盤中大盤相依待算保存失敗，改由整批重算恢復：\(error)")
            }
            let progress = OperationProgress(subjects: targetStocks.map { .stock($0.sId) })
            tech.countTWSE = progress.subjects.count
            await runProgressiveYahoo { stock in
                guard canPublishProgressively, !Task.isCancelled,
                      !progressiveHandledIDs.contains(stock.sId) else { return }
                reads.refreshChanges()
                let canUseLiveInputs = liveMarketInputsReady && stockInputsReady(for: stock, endpointOnly: true)
                markMarketDependency(stock)
                var workerScenarios: Bool? = nil
                do {
                    (onRecalculationProgress ?? onProgress)?(progress.message(for: .stock(stock.sId),
                        "\(stock.sId) \(stock.sName) 正在重算"))
                    workerScenarios = try await self.tech.settleOrdinaryIntradayInBackground(
                        stock, asOf: asOf, readSession: reads, canUseLiveInputs: canUseLiveInputs,
                        sourceCutoff: expectedCompletedTradingDay)
                    if workerScenarios != nil {
                        let trace = self.tech.lastRecalculationTrace
                        summary.userActions.merge(trace.userActions)
                        if !trace.technicalDates.isEmpty || !trace.simulationDates.isEmpty {
                            summary.calculatedStockIDs.insert(stock.sId)
                        }
                        if !stock.calculationWindow.hasSimulationDates {
                            summary.technicalOnlyStockIDs.insert(stock.sId)
                        }
                    } else if !self.tech.stocksRequiringRecalculation(in: [stock], readSession: reads).isEmpty {
                        await settleRecalculation(stock, canUseLiveInputs: canUseLiveInputs, progress: progress)
                    }
                } catch {
                    self.tech.errorTWSE += 1
                    recalculationFailedStockIDs.insert(stock.sId)
                    simLog.addLog("\(stock.sId) 背景重算失敗，保留待算：\(error)")
                }
                guard !Task.isCancelled else { return }
                progressiveHandledIDs.insert(stock.sId)
                if !recalculationFailedStockIDs.contains(stock.sId), stockReady(stock) {
                    if workerScenarios == true { recordProvisional([stock]) }
                    else { refreshScenarios([stock]) }
                    if !self.context.hasChanges { onStockPublished?(stock) }
                }
                // Let SwiftUI present the completed stock while other HTTP
                // requests are still in flight; no later raw quote has been applied.
                await Task.yield()
            }
            reads.refreshChanges()
        }

        // Skip completed progressive inputs; unrequested stocks can still be
        // affected by a market revision and need the same ordinary replay.
        let calculationStocks = Task.isCancelled ? [] : targetStocks.filter { !progressiveHandledIDs.contains($0.sId) }
        let liveReadyStockIDs = Set(calculationStocks.filter { stockInputsReady(for: $0) }.map(\.sId))
        if !calculationStocks.isEmpty {
            for stock in calculationStocks { markMarketDependency(stock) }
            let recalculationStocks = tech.stocksRequiringRecalculation(in: calculationStocks, readSession: reads)
            let recalculationProgress = OperationProgress(subjects: recalculationStocks.map { .stock($0.sId) })
            tech.countTWSE = recalculationStocks.count
            tech.progressTWSE = 0
            for stock in recalculationStocks {
                if Task.isCancelled { break }
                await settleRecalculation(stock,
                    canUseLiveInputs: liveMarketInputsReady && liveReadyStockIDs.contains(stock.sId),
                    progress: recalculationProgress)
            }
        } else if Task.isCancelled {
            summary.realtimeBlockedStockIDs.formUnion(targetStocks.map(\.sId))
            (onRecalculationProgress ?? onProgress)?("更新已中斷，已保存行情與待重算範圍")
        }
        summary.realtimeBlockedStockIDs.formUnion(recalculationFailedStockIDs)
        summary.pendingCalculationStockIDs.formUnion(recalculationFailedStockIDs)
        summary.pendingCalculationStockIDs.formUnion(targetStocks.filter {
            tech.hasPendingDataRecalculation(in: [$0])
        }.map(\.sId))
        summary.realtimeBlockedStockIDs.formUnion(summary.pendingCalculationStockIDs)
        let readyStocks = targetStocks.filter { stock in
            !Task.isCancelled && stockReady(stock)
        }
        let readyIDs = Set(readyStocks.map(\.sId))
        summary.realtimeBlockedStockIDs.formUnion(targetStocks.filter { !readyIDs.contains($0.sId) }.map(\.sId))
        let remainingReadyStocks = readyStocks.filter { !progressiveHandledIDs.contains($0.sId) }
        if onStockPublished != nil && tech.liveMarketContext != nil && !remainingReadyStocks.isEmpty {
            await tech.refreshForegroundPriceScenarios(remainingReadyStocks, readSession: reads)
            recordProvisional(remainingReadyStocks)
        } else { refreshScenarios(remainingReadyStocks) }
        if progressiveYahoo, !context.hasChanges, !Task.isCancelled {
            for stock in remainingReadyStocks where !recalculationFailedStockIDs.contains(stock.sId) {
                onStockPublished?(stock)
            }
        }
        summary.wasInterrupted = Task.isCancelled
        for stock in targetStocks {
            if reads.ledger.hasStockQuery(stock, segment: querySegment),
               needsForwardUpdate(for: stock, through: querySegment, readSession: reads) {
                summary.checkedWithoutNewPriceStockIDs.insert(stock.sId)
                if let date = latestOfficialTrade(for: stock)?.dateTime {
                    summary.latestOfficialDate = max(summary.latestOfficialDate ?? date, date)
                }
            }
        }
        if !summary.wasInterrupted, !summary.historyCoverageSaveFailed {
            do {
                try reads.finish(stocks: targetStocks, through: expectedCompletedTradingDay, technical: tech)
                _ = marketStore.inputPlan(stocks: allGroupedStocks, through: expectedCompletedTradingDay, readSession: reads)
            } catch {
                summary.historyCoverageSaveFailed = true
                simLog.addLog("更新檢查完成紀錄未保存，保留重新確認：\(error)")
            }
            do { try reads.ledger.persist() }
            catch {
                // Cache persistence is optional; source/T/S persistence above
                // remains authoritative. The old token will recheck on reopen.
                simLog.addLog("更新檢查快取未保存，重開後重新確認：\(error)")
            }
        }
        summary.timings.calendarSeconds = calendarFinished - started
        summary.timings.officialSeconds = ProcessInfo.processInfo.systemUptime - calendarFinished
        summary.timings.calendarRequests = calendarDecision.requestCount
        summary.timings.stockHistoryReads = reads.stockHistoryReads
        summary.timings.marketHistoryReads = reads.marketHistoryReads
        summary.timings.marketLookupReloads = tech.marketLookupReloadCount - lookupReloadsBefore
        summary.timings.windowBuilds = Stock.calculationWindowBuildCount - windowsBefore
        summary.timings.windowInputScans = Stock.calculationWindowInputScanCount - windowScansBefore
        summary.timings.windowObservedRows = Stock.calculationWindowObservedRowCount - observedBefore
        summary.timings.p10Executions = tech.p10ExecutionCount - p10Before
        summary.timings.journalReads = ledger.journalReads - journalBefore
        summary.timings.changedTransactions = ledger.changedTransactions - changesBefore
        return summary
    }

    private var dailyPriceUpdateActive = false

    @MainActor
    func updateDailyPrices(
        stocks sourceStocks: [Stock]? = nil,
        clock: @escaping () -> Date = { twDateTime.now() },
        recheckYahooTradingDay: Bool = false,
        allowsPostCloseCatchUp: Bool = false,
        forceTWSECheck: Bool = false,
        confinesStockScope: Bool = false,
        onProgress: ((String) -> Void)? = nil,
        onRecalculationProgress: ((String) -> Void)? = nil,
        onBatchCompletion: ((TWSEBatchProgress) async -> Int?)? = nil,
        protectBackgroundHistory: (() -> Bool)? = nil,
        onStockPublished: ((Stock) -> Void)? = nil
    ) async -> DailyPriceUpdateSummary {
        guard !dailyPriceUpdateActive, PriceUpdateLease.acquire(context) else {
            var interrupted = TWSEUpdateSummary(); interrupted.wasInterrupted = true
            return DailyPriceUpdateSummary(twse: interrupted, yahoo: .init())
        }
        dailyPriceUpdateActive = true
        defer { dailyPriceUpdateActive = false; PriceUpdateLease.release(context) }
        if !confinesStockScope { tech.invalidateTimer() }
        // Scheduled and group-manual rounds retain the group scope. The
        // individual action has its own scope and never owns the group timer.
        let targetStocks = (confinesStockScope ? (sourceStocks ?? [])
            : ((try? Stock.fetchGrouped(in: context)) ?? sourceStocks ?? self.stocks))
            .filter { !$0.group.isEmpty }
        if confinesStockScope && targetStocks.count != 1 {
            return DailyPriceUpdateSummary(twse: .init(), yahoo: .init())
        }
        let started = ProcessInfo.processInfo.systemUptime
        let now = clock()
        if recheckYahooTradingDay && !confinesStockScope { await tech.recheckYahooTradingDay() }
        let updateDay = twDateTime.startOfDay(now)
        var yahooSummary = Technical.YahooUpdateSummary()
        if !confinesStockScope { yahooSummary.pausedForDay = await tech.isYahooPaused(asOf: now) }
        var yahooSeconds: TimeInterval = 0
        var dayStatus = TWSEMarketDayStatus.unknown
        var batchStartedAt: Date?
        var wholeYahooBatch = false
        var plannedYahooStocks: [Stock] = []
        var plannedAdded: Set<String> = []
        func planGroupYahoo(_ status: TWSEMarketDayStatus, at now: Date) {
            wholeYahooBatch = (recheckYahooTradingDay || self.tech.yahooSchedulingIsForeground)
                && self.tech.yahooBatchSchedule.isDue(at: now, manual: recheckYahooTradingDay,
                allowsPostCloseCatchUp: allowsPostCloseCatchUp)
            plannedAdded = self.tech.yahooBatchSchedule.newlyAddedStockIDs
            plannedYahooStocks = targetStocks.filter { stock in
                guard wholeYahooBatch || plannedAdded.contains(stock.sId) else { return false }
                let latest = try? Trade.last(in: self.context, for: stock)
                let officialToday = latest?.dataSource == "TWSE"
                    && latest.map { twDateTime.isSameDay($0.dateTime, now) } == true
                let closeTime = latest?.dataSource == "yahoo" ? latest?.dateTime : nil
                return DailyPriceUpdatePolicy.shouldRequestYahoo(marketStatus: status, asOf: now,
                    hasOfficialDataForToday: officialToday, lastSuccessfulCloseRefresh: closeTime,
                    calendar: twDateTime.calendar)
            }
        }
        func runGroupYahoo(onSaved: ((Stock) async -> Void)? = nil) async {
            let now = clock()
            guard !Task.isCancelled, twDateTime.startOfDay(now) == updateDay else { return }
            if wholeYahooBatch || !plannedYahooStocks.isEmpty { batchStartedAt = batchStartedAt ?? now }
            let yahooStockIDs = Set(plannedYahooStocks.map(\.sId))
            tech.yahooBatchSchedule.newlyAddedStockIDs.subtract(yahooStockIDs)
            let start = ProcessInfo.processInfo.systemUptime
            let result = await tech.updateYahooPrices(stocks: plannedYahooStocks, updateMarket: false,
                asOf: now, rawPricesOnly: true,
                foregroundCheckpoint: onStockPublished != nil,
                permitsNextRequest: {
                    recheckYahooTradingDay || (!wholeYahooBatch && !plannedAdded.isEmpty)
                        || (self.tech.yahooSchedulingIsForeground && (allowsPostCloseCatchUp || clock() < YahooBatchSchedule.automaticEnd(clock())))
                }, onProgress: onProgress, onStockQuoteSaved: onSaved)
            // In the progressive path the market result already exists. Merge
            // stock fields instead of overwriting the shared market phase.
            yahooSummary.requestedStocks = result.requestedStocks
            yahooSummary.successfulStockIDs = result.successfulStockIDs
            yahooSummary.updatedStocks = result.updatedStocks
            yahooSummary.quoteDates = result.quoteDates
            yahooSummary.pausedForDay = yahooSummary.pausedForDay || result.pausedForDay
            yahooSeconds += ProcessInfo.processInfo.systemUptime - start
        }
        var twseSummary = await updateTWSEPrices(
            stocks: targetStocks, asOf: now, clock: clock, onProgress: onProgress,
            onRecalculationProgress: onRecalculationProgress, onBatchCompletion: onBatchCompletion,
            allowsLiveFallback: true,
            forceQuery: forceTWSECheck,
            confinesStockScope: confinesStockScope,
            onStockInputsSaved: { status in
                dayStatus = status
                let now = clock()
                guard status == .tradingDay, twDateTime.startOfDay(now) == updateDay else { return }
                if let live = self.tech.liveMarketContext {
                    self.tech.liveMarketContext = .init(asOf: now, previousTradingDay: live.previousTradingDay)
                }
                if confinesStockScope {
                    guard let stock = targetStocks.first else { return }
                    let latest = try? Trade.last(in: self.context, for: stock)
                    let officialToday = latest?.dataSource == "TWSE"
                        && latest.map { twDateTime.isSameDay($0.dateTime, now) } == true
                    guard !officialToday, DailyPriceUpdatePolicy.shouldRequestYahoo(marketStatus: status,
                        asOf: now, hasOfficialDataForToday: officialToday,
                        lastSuccessfulCloseRefresh: latest?.dataSource == "yahoo" ? latest?.dateTime : nil)
                    else { return }
                    let start = ProcessInfo.processInfo.systemUptime
                    onProgress?("\(stock.sId) \(stock.sName) Yahoo 查詢股價")
                    yahooSummary.requestedStocks = 1
                    let result = await self.tech.fetchYahooPrice(stock, asOf: now,
                        foregroundCheckpoint: onStockPublished != nil)
                    if result.succeeded { yahooSummary.successfulStockIDs.insert(stock.sId) }
                    if result.updated { yahooSummary.updatedStocks = 1 }
                    yahooSeconds += ProcessInfo.processInfo.systemUptime - start
                    return
                }
                planGroupYahoo(status, at: now)
                await runGroupYahoo()
            },
            onMarketInputsSaved: { ready in
                let now = clock()
                guard (confinesStockScope || wholeYahooBatch), dayStatus == .tradingDay, twDateTime.startOfDay(now) == updateDay,
                      recheckYahooTradingDay || (self.tech.yahooSchedulingIsForeground && (allowsPostCloseCatchUp || now < YahooBatchSchedule.automaticEnd(now)))
                else { return false }
                if let live = self.tech.liveMarketContext {
                    self.tech.liveMarketContext = .init(asOf: now, previousTradingDay: live.previousTradingDay)
                }
                let todayMarket = try? MarketDay.fetchSameDay(as: now, in: self.context)
                guard DailyPriceUpdatePolicy.shouldRequestYahoo(marketStatus: dayStatus, asOf: now,
                    hasOfficialDataForToday: todayMarket?.isOfficial == true,
                    lastSuccessfulCloseRefresh: todayMarket?.quoteTime,
                    calendar: twDateTime.calendar) else { return false }
                let start = ProcessInfo.processInfo.systemUptime
                let market = await self.tech.updateYahooPrices(stocks: [], updateMarket: true,
                    asOf: now, rawPricesOnly: true, calculateMarketTechnical: ready,
                    checksMarketHolidayFallback: !confinesStockScope, onProgress: onProgress)
                yahooSummary.marketUpdated = market.marketUpdated
                yahooSummary.marketFailed = market.marketFailed
                yahooSummary.marketCalculationDeferred = market.marketCalculationDeferred
                yahooSummary.previousMarketQuoteDate = market.previousMarketQuoteDate
                yahooSummary.pausedForDay = market.pausedForDay
                yahooSeconds += ProcessInfo.processInfo.systemUptime - start
                return market.marketUpdated
            },
            protectBackgroundHistory: protectBackgroundHistory,
            prepareProgressiveYahoo: { status in
                let now = clock()
                guard onStockPublished != nil, !confinesStockScope,
                      self.tech.yahooSchedulingIsForeground,
                      status == .tradingDay, twDateTime.startOfDay(now) == updateDay,
                      now >= twDateTime.time0900(now), now < twDateTime.time1330(now),
                      !yahooSummary.pausedForDay else { return false }
                dayStatus = status
                planGroupYahoo(status, at: now)
                guard wholeYahooBatch, !plannedYahooStocks.isEmpty else { return false }
                // Capture batch timing before the market request rather than
                // letting the market phase reset the shared schedule.
                batchStartedAt = now
                return true
            },
            runProgressiveYahoo: { completion in await runGroupYahoo(onSaved: completion) },
            onStockPublished: onStockPublished
        )
        if let batchStartedAt {
            tech.yahooBatchSchedule.finish(startedAt: batchStartedAt, endedAt: clock())
            tech.saveYahooBatchSchedule()
        }
        if wholeYahooBatch {
            await tech.finishYahooTradingDayCheck(&yahooSummary, expectedStocks: targetStocks.count, asOf: clock())
        }
        // Rearm once for the entire batch, including stocks deduplicated this
        // round. A market-only source stage must never own this timer.
        if !confinesStockScope, !Task.isCancelled, dayStatus == .tradingDay, !yahooSummary.pausedForDay,
           twDateTime.startOfDay(clock()) == updateDay {
            tech.scheduleIntradayYahooUpdates(targetStocks, asOf: clock())
        }
        try? context.save()
        twseSummary.timings.yahooSeconds = yahooSeconds
        twseSummary.timings.totalSeconds = ProcessInfo.processInfo.systemUptime - started
        var result = DailyPriceUpdateSummary(twse: twseSummary, yahoo: yahooSummary)
        let finishedAt = clock()
        if dayStatus == .tradingDay, twDateTime.isSameDay(finishedAt, now), finishedAt >= twDateTime.time1330(finishedAt) {
            result.pendingClosingStocks = targetStocks.filter { stock in
                let latest = try? Trade.last(in: self.context, for: stock)
                return DailyPriceUpdatePolicy.shouldRequestYahoo(marketStatus: dayStatus, asOf: finishedAt,
                    hasOfficialDataForToday: latest?.dataSource == "TWSE" && latest.map { twDateTime.isSameDay($0.dateTime, finishedAt) } == true,
                    lastSuccessfulCloseRefresh: latest?.dataSource == "yahoo" ? latest?.dateTime : nil,
                    calendar: twDateTime.calendar)
            }.count
            let market = try? MarketDay.fetchSameDay(as: finishedAt, in: context)
            result.pendingClosingMarket = !confinesStockScope && DailyPriceUpdatePolicy.shouldRequestYahoo(marketStatus: dayStatus, asOf: finishedAt,
                hasOfficialDataForToday: market?.isOfficial == true, lastSuccessfulCloseRefresh: market?.quoteTime,
                calendar: twDateTime.calendar)
        }
        return result
    }

    private func newStock(stocks:[(sId:String,sName:String)], group:String?=nil) {
        for stock in stocks {
            _ = try? Stock.ensureStock(in: context, sId: stock.sId, sName: stock.sName, group: group, dateFirst: defaults.first, dateStart: defaults.start, simMoneyBase: defaults.money, simInvestAuto: defaults.invest)
        }
        NSLog("new stocks added: \(stocks)")
    }
    
    func reloadNow(_ stocks: [Stock], action: Technical.simAction) {
        do {
            try simulationInputs.prepareReload(stocks, action: action)
            tech.downloadTrades(stocks, requestAction: action, allStocks: self.stocks)
        } catch {
            simLog.addLog("重新計算要求保存失敗，未啟動重算：\(error.localizedDescription)")
        }
    }
    
    func simUpdateNow(action: Technical.simAction?=nil) {
        tech.downloadStocks()    //更新股票代號和簡稱的對照表   doItNow: true
        DispatchQueue.global().async {
            self.tech.downloadTrades(self.stocks, requestAction: action)
        }

    }
    
    func invalidateTimer() {
        tech.invalidateTimer()
    }
    
    func moveStocksToGroup(
        _ stocks: [Stock],
        group: String = "",
        downloadNewStocks: Bool = true
    ) {
        let newStocks = stocks.filter { $0.group.isEmpty && !group.isEmpty }
        do {
            for stock in stocks {
                try StockHistory.changeGroup(stock, to: group, start: defaults.start,
                    money: defaults.money, investments: defaults.invest, in: context)
            }
            try context.save()
            self.stocks = getStocks()
            if downloadNewStocks && !newStocks.isEmpty {
                tech.downloadTrades(newStocks, requestAction: .newTrades, allStocks: self.stocks)
            }
        } catch {
            do { try ModelRollback.restore(in: context) }
            catch {
                simLog.addLog("股群資料復原失敗：\(error.localizedDescription)")
                return
            }
            for stock in stocks { stock.invalidateCalculationWindow() }
            simLog.addLog("股群更新失敗：\(error.localizedDescription)")
        }
    }

//    func deleteTrades(_ stocks:[Stock], oneMonth:Bool=false) {
//        DispatchQueue.global().async {
//            for stock in stocks {
//                stock.deleteTrades(oneMonth: oneMonth)
//            }
//            DispatchQueue.main.async {
//                let _ = self.technical.downloadTrades(stocks, requestAction: (stocks.count > 1 ? .allTrades : .newTrades), allStocks: self.stocks)    //allTrades才會提示等候訊息
//            }
//        }
//    }

    func addInvest(_ trade: Trade) {
        do {
            guard try simulationInputs.toggleInvestment(trade) else { return }
            tech.recalculateManualInput(trade.stock)
        } catch {
            simLog.addLog("手動加碼保存失敗，未啟動重算：\(error.localizedDescription)")
        }
    }
    
    func setReversed(_ trade: Trade) {
        do {
            guard try simulationInputs.toggleReversal(trade) else { return }
            tech.recalculateManualInput(trade.stock)
        } catch {
            simLog.addLog("反轉買賣保存失敗，未啟動重算：\(error.localizedDescription)")
        }
    }
    
    func settingStocks(_ stocks:[Stock],dateStart:Date,moneyBase:Double,autoInvest:Double) {
        do {
            let change = try simulationInputs.applySettings(stocks, start: dateStart,
                money: moneyBase, investments: autoInvest)
            guard !change.stocks.isEmpty else { return }
            tech.downloadTrades(change.stocks, requestAction: .simUpdateAll, allStocks: self.stocks)
        } catch {
            simLog.addLog("模擬設定保存失敗，未啟動重算：\(error.localizedDescription)")
        }
    }
    

//    var simDefaults:(first:Date,start:Date,money:Double,invest:Double) {
//        let start = defaults.object(forKey: "simDateStart") as? Date ?? Date.distantFuture
//        let money = defaults.double(forKey: "simMoneyBase")
//        let invest = defaults.double(forKey: "simAutoInvest")
//        let first = twDateTime.calendar.date(byAdding: .year, value: -1, to: start) ?? start
//        return (first,start,money,invest)
//    }
//    
//    func setDefaults(start:Date,money:Double,invest:Double) {
//        defaults.set(start, forKey: "simDateStart")
//        defaults.set(money, forKey: "simMoneyBase")
//        defaults.set(invest,forKey: "simAutoInvest")
//    }
//    
//    var t00:Stock? {
//        let t00 = stocks.filter{$0.sId == "t00"}
//        if t00.count > 0 {
//            return t00[0]
//        }
//        return nil
//    }
    
        
    var groupStocks:[[Stock]] {
        Dictionary(grouping: stocks) { (stock:Stock)  in
            stock.group
        }.values
            .map{$0.map{$0}.sorted{$0.sName < $1.sName}}
            .sorted {$0[0].group < $1[0].group}
    }
    
    func stocksSummary(_ stocks:[Stock], date:Date?=nil) -> (count:Double, roi:Double, days:Double) {
        if stocks.count == 0 {
            return (0,0,0)
        }
        var sumRoi:Double = 0
        var sumDays:Double = 0
        for stock in stocks {
            if let trade = try? stock.lastTrade(in:context) {
                sumRoi += (trade.rollAmtRoi / stock.years)
                sumDays += trade.days
            }
        }
        let count = Double(stocks.count)
        let roi = sumRoi / count
        let days = sumDays / count
        return (count, roi, days)
    }
    


//    var stocksJSON: Data? { try? JSONEncoder().encode(stocks) }
//    init?(stocksJSON: Data?) {
//        if let json = stocksJSON, let s = try? JSONDecoder().decode(Array<Stock>.self, from: json) {
//            stocks = s
//        } else {
//            stocks = []
//        }
//    }

    /*
    // RETIRED: This legacy runner changed the live stocks in place and printed
    // ad-hoc CSV-like output. It has been replaced by InternalBacktestDataset
    // and InternalBacktestReport, which operate on isolated database copies.
    // ==============================
    // simTesting
    // ==============================
    let simTesting:Bool = false
    let simTestStart:Date? = twDateTime.dateFromString("2009/09/01")

    func runTest() {
        let start = self.simTestStart ?? (twDateTime.calendar.date(byAdding: .year, value: -15, to: twDateTime.startOfDay()) ?? Date.distantPast)   //測試15年內每年的模擬3年的成績
        NSLog("")
        NSLog("== simTesting \(twDateTime.stringFromDate(start)) ==")
        var groupRoi:String = ""
        var groupDays:String = ""
        for g in 0...(groupStocks.count - 1) {
            let stocks = groupStocks[g]
            let result = testStocks(stocks, start: start)
            groupRoi = groupRoi + (groupRoi.count > 0 ? ",, " : "") + result.roi
            groupDays = groupDays + (groupDays.count > 0 ? ",, " : "") + result.days
        }
        print("\n")
        print(groupRoi)
        print(groupDays)
        print("\n")
        NSLog("== simTesting finished. ==")
        NSLog("")
    }

    private func testStocks(_ stocks:[Stock], start:Date) -> (roi:String, days:String) {
        var roi:String = ""
        var days:String = ""
        let years:Int = Int(round(Date().timeIntervalSince(start) / 86400 / 365))
        print("\n\n\(stocks[0].group)：(\(stocks.count)) 自\(twDateTime.stringFromDate(start,format:"yyyy"))第\(years)年起 ... ", terminator:"")
        var nextYear:Date = start
        while nextYear <= (twDateTime.calendar.date(byAdding: .year, value: -1, to: twDateTime.startOfDay()) ?? Date.distantPast) {
            settingStocks(stocks, dateStart: nextYear, moneyBase: 500, autoInvest: 2)
            for stock in stocks {
                tech.technicalUpdate(stock: stock, action: .simTesting)
            }
            let endYear = (twDateTime.calendar.date(byAdding: .year, value: 3, to: nextYear) ?? Date.distantFuture)
            let summary = stocksSummary(stocks, date: endYear)
            roi = String(format:"%.1f", summary.roi) + (roi.count > 0 ? ", " : "") + roi
            days = String(format:"%.f", summary.days) + (days.count > 0 ? ", " : "") + days
            print("\(twDateTime.stringFromDate(nextYear, format: "yyyy"))" + String(format:"(%.1f/%.f) ",summary.roi,summary.days), terminator:"")
            nextYear = (twDateTime.calendar.date(byAdding: .year, value: 1, to: nextYear) ?? Date.distantPast)
        }
        return (roi,days)
    }
    */

}
