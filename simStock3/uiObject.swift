//
//  simStockList.swift
//  simStock21
//
//  Created by peiyu on 2020/6/24.
//  Copyright © 2020 peiyu. All rights reserved.
//

import Foundation
import SwiftUI
import SwiftData
import MobileCoreServices
import BackgroundTasks
import Combine
import CoreData
import Observation

private enum SimulationDataOperation {
    case deleteAndRecalculate
    case cleanHistory
    case manualInvest
    case reverseTrade
    case recalculate
    case applySettings
    case saveDefaults
    case changeGroup

    var startMessage: String {
        switch self {
        case .cleanHistory:
            return "正在清理歷史資料..."
        case .deleteAndRecalculate:
            return "準備刪除並重算資料..."
        case .manualInvest:
            return "準備套用手動加碼..."
        case .reverseTrade:
            return "準備套用反轉買賣..."
        case .recalculate:
            return "準備重新計算..."
        case .applySettings:
            return "準備套用模擬設定並重算..."
        case .saveDefaults:
            return "準備儲存新股模擬設定..."
        case .changeGroup:
            return "準備更新股群..."
        }
    }

    var completionMessage: String {
        switch self {
        case .cleanHistory:
            return "歷史資料清理完成"
        case .deleteAndRecalculate:
            return "刪除與重算完成"
        case .manualInvest:
            return ""
        case .reverseTrade:
            return ""
        case .recalculate:
            return "重新計算完成"
        case .applySettings:
            return "模擬設定已套用，重算完成"
        case .saveDefaults:
            return "新股模擬預設已儲存"
        case .changeGroup:
            return "股群更新完成"
        }
    }

    func progressMessage(from message: String) -> String {
        switch self {
        case .changeGroup:
            return message
                .replacingOccurrences(
                    of: "請等候股群完成資料的下載...",
                    with: "正在下載新加入股票的歷史資料..."
                )
                .replacingOccurrences(
                    of: "請等候股群完成歷史資料的計算",
                    with: "正在計算新加入股票"
                )
        case .deleteAndRecalculate:
            return message
                .replacingOccurrences(
                    of: "請等候股群完成資料的下載...",
                    with: "正在補回刪除範圍的資料..."
                )
                .replacingOccurrences(
                    of: "請等候股群完成歷史資料的計算",
                    with: "正在重算刪除後的資料"
                )
        default:
            return message
                .replacingOccurrences(
                    of: "請等候股群完成資料的下載...",
                    with: "正在準備模擬重算..."
                )
                .replacingOccurrences(
                    of: "請等候股群完成歷史資料的計算",
                    with: "正在重算模擬"
                )
        }
    }
}

struct SimulationMigrationAlert: Identifiable {
    enum Kind {
        case warning
        case result
    }

    let id = UUID()
    let kind: Kind
    let message: String
    var title: String? = nil


}

nonisolated struct MigrationWarningSession {
    private(set) var isAcknowledged = false

    mutating func acknowledge() {
        isAcknowledged = true
    }

    mutating func finishBatch(hasPendingMigration: Bool) {
        if !hasPendingMigration {
            isAcknowledged = false
        }
    }
}

class uiObject: ObservableObject {
    var objectWillChange = ObservableObjectPublisher()
    
    @Published private var isLandScape: Bool = {
        let o = UIDevice.current.orientation
        if o.isValidInterfaceOrientation {
            return o.isLandscape
        }
        // Fallback when orientation is unknown/flat: prefer trait-based guess if available; default to portrait
        let traits = UITraitCollection.current
        if traits.horizontalSizeClass != .unspecified && traits.verticalSizeClass != .unspecified {
            return traits.horizontalSizeClass == .regular && traits.verticalSizeClass == .compact
        }
        return false
    }()
    @Published var sim:simObject
    @Published var runningMsg: String = ""
    @Published var isUpdatingPrices = false
    @Published private(set) var isChangingSimulation = false
    @Published private(set) var isMigratingSimulationData = false
    @Published var priceUpdateMessage = "" {
        didSet { priceUpdateHasIncompleteWork = nil }
    }
    @Published var priceUpdateHasIncompleteWork: Bool?
    @Published var simulationStatusMessage = ""
    @Published var simulationMigrationAlert: SimulationMigrationAlert?
    private var isSimulationSettingsPresented = false
    private var isHistoryCleanupPresented = false
    private var pendingHistoryCleanup: [StockHistory.Candidate]?
    private var historyCleanupSummary: String?
    private(set) var historyCleanupTask: Task<Void, Never>?
    @Published private(set) var historyCleanupRevision = 0
    private var pendingSimulationSettings: (() -> Void)?
#if DEBUG
    var previewsHistorySettings = false
#endif
    @Published var twseBatchPrompt: TWSEBatchProgress?
    private var twseBatchContinuation: CheckedContinuation<Int?, Never>?
    private var twseBatchStockIDs: Set<String> = []
    private var declinedTWSEBatchStockIDs: Set<String> = []
    @Published private(set) var isCatalogSearchActive = false
    @Published var selected: Date?
    @Published var pageStock: Stock?
    let isReadOnlySnapshot: Bool
    private var priceUpdateTask: Task<Void, Never>?
    private var calendarConfirmationTask: Task<Void, Never>?
    private var priceCheckGeneration = 0
    @Published private(set) var retainedPresentations: [String: RetainedStockPresentation] = [:]
    private var presentationGeneration = 0

    @discardableResult
    func retainPriceUpdatePresentation(generation: Int, confinedStocks: [Stock]? = nil) -> Bool {
        do {
            let stocks = try (confinedStocks ?? Stock.fetchGrouped(in: context)).filter {
                retainedPresentations[$0.sId] == nil && !hasPendingResults(for: $0)
            }
            let marketStart = stocks.map(\.dateRequestStart).min() ?? .distantFuture
            let marketDays = Dictionary(uniqueKeysWithValues:
                try MarketDay.fetch(in: context, from: marketStart).map {
                    (twDateTime.startOfDay($0.dateTime), RetainedStockPresentation.copyMarketDay($0))
                })
            // Complete reads before registering any new snapshot. A read error
            // must not turn an unknown previous result into an empty display.
            let latestRows = try stocks.compactMap { stock -> (Stock, Trade)? in
                try Trade.windowEndpoint(in: context, for: stock, ascending: false).map { (stock, $0) }
            }
            presentationGeneration = generation
            for (stock, latest) in latestRows {
                let retained = RetainedStockPresentation(stock: stock, trades: [latest], marketDays: marketDays)
                retainedPresentations[stock.sId] = retained
                stock.retainedPresentation = retained
            }
            return true
        } catch {
            simLog.addLog("保留上次模擬畫面失敗，尚未開始更新：\(error)")
            return false
        }
    }

    func publishPriceUpdatePresentation(generation: Int, interrupted: Bool,
                                       failedStockIDs: Set<String>, confinedStocks: [Stock]? = nil) {
        guard generation == presentationGeneration, !interrupted,
              !context.hasChanges else { return }
        for stock in (confinedStocks ?? sim.getStocks()) where !failedStockIDs.contains(stock.sId)
            && !hasPendingResults(for: stock) {
            let hadRetainedPresentation = retainedPresentations[stock.sId] != nil
            stock.retainedPresentation = nil
            retainedPresentations.removeValue(forKey: stock.sId)
            // A progressive result already published earlier in this round
            // must not force its page to fetch history again at batch end.
            if hadRetainedPresentation {
                invalidateOrderedTradeCache(for: stock.sId, notifyEvenIfUncached: true)
            }
        }
    }

    // A completed ordinary intraday stock may replace only its own snapshot.
    // The generation, save and dirty checks are identical to final publication.
    func publishProgressiveStock(_ stock: Stock, generation: Int) {
        guard generation == presentationGeneration, !Task.isCancelled,
              !context.hasChanges, !hasPendingResults(for: stock) else { return }
        stock.retainedPresentation = nil
        retainedPresentations.removeValue(forKey: stock.sId)
        invalidateOrderedTradeCache(for: stock.sId, notifyEvenIfUncached: true)
    }

    func presentationMarketDay(for trade: Trade, allowRecordedSource: Bool = false) -> MarketDay? {
        guard let retained = retainedPresentations[trade.stock.sId] else {
            return allowRecordedSource ? (try? trade.marketDayForDisplay(in: context))
                : (try? MarketDay.fetchSameDay(as: trade.date, in: context))
        }
        if let sameDay = retained.marketDays[trade.date] { return sameDay }
        guard allowRecordedSource, trade.isUsingPreviousMarketInput,
              let source = trade.simMarketSourceDate,
              let previous = retained.marketDays[twDateTime.startOfDay(source)],
              previous.isOfficial, previous.indexClose.isFinite, previous.indexClose > 0 else { return nil }
        return previous
    }

    func presentationStock(_ stock: Stock) -> Stock {
        retainedPresentations[stock.sId]?.stock ?? stock
    }

    func hasRetainedPresentation(for stock: Stock) -> Bool {
        retainedPresentations[stock.sId] != nil
    }

    func dimsTradePresentation(_ trade: Trade) -> Bool {
        !hasRetainedPresentation(for: trade.stock) && !canEditTrade(trade)
    }

    func hasPendingDisplayedResults(for stock: Stock) -> Bool {
        !hasRetainedPresentation(for: stock) && hasPendingResults(for: stock)
    }

    private let priceCheckClock: () -> Date
    enum CalendarConfirmation: Equatable { case none, pending, failed }
    @Published private(set) var calendarConfirmation: CalendarConfirmation = .none
    private var pendingPriceUpdateStocks: [Stock]? {
        didSet { if pendingPriceUpdateStocks == nil { pendingPriceUpdateAllowsPostCloseCatchUp = true } }
    }
    private var pendingPriceUpdateAllowsPostCloseCatchUp = true
    private var pendingAutomaticPriceUpdateStocks: [Stock]?
    private var officialCloseUpdateTask: Task<Void, Never>?
    private var stockCatalogUpdateTask: Task<Void, Never>?
    private struct PendingTradeMembership: Equatable {
        let inserted: Set<ObjectIdentifier>
        let deleted: Set<ObjectIdentifier>
    }
    private struct OrderedTradeCacheEntry {
        let requestStart: Date
        let trades: [Trade]
        let pendingMembership: PendingTradeMembership
    }
    private var orderedTradeCache: [String: OrderedTradeCacheEntry] = [:]
    private var orderedTradeCacheOrder: [String] = []
    private var presentationCacheWillSaveSubscription: AnyCancellable?
    private var presentationCacheSaveSubscription: AnyCancellable?
    private var pendingPresentationSaveScope: Set<String>?
    private var globalOrderedTradeCacheRevision = 0
    private var stockOrderedTradeCacheRevisions: [String: Int] = [:]
    @Published private(set) var orderedTradeCacheRevision = 0

    /// A view observes only its stock and genuinely global invalidations.
    /// The published sequence also notifies SwiftUI that the scoped value
    /// may have changed, without forcing an unrelated page to reload.
    func orderedTradeCacheRevision(for stockID: String) -> Int {
        max(globalOrderedTradeCacheRevision, stockOrderedTradeCacheRevisions[stockID] ?? 0)
    }
    private let stockCatalogUpdater: StockCatalogUpdater
    private var simulationOperation: SimulationDataOperation?
    private var pendingMigrationPriceUpdate: (
        stocks: [Stock],
        ensureFollowUpIfBusy: Bool,
        deferWhileSearching: Bool,
        confinesStockScope: Bool
    )?
    private var migrationWarningSession = MigrationWarningSession()

//    @Published private(set) var stocks: [Stock] = []

//    private let tech: technical

    var versionNow: String
    var referenceVersion: String {
        "小確幸 v\(versionNow)\n規則版本 \(Technical.dataRuleVersion)"
    }
    var versionLast: String = ""
    var appJustActivated: Bool = false
    var simTestStart: Date? = nil

    private let buildNo: String = Bundle.main.infoDictionary!["CFBundleVersion"] as! String
    private let versionNo: String = Bundle.main.infoDictionary!["CFBundleShortVersionString"] as! String
    private let isPad = UIDevice.current.userInterfaceIdiom == .pad

    private var context: ModelContext

    var rotated: (d: Double, x: CGFloat, y: CGFloat) {
        let orient = UIDevice.current.orientation
        switch orient {
        case .portraitUpsideDown:
            return (180, 1, 0)
        case .landscapeLeft:
            return (0, 0, 0)
        case .landscapeRight:
            return (180, 0, 1)
        default:
            return (0, 0, 0)
        }
    }

    init(modelContext: ModelContext, isReadOnlySnapshot: Bool = false,
         priceCheckSimulation: simObject? = nil, priceCheckClock: @escaping () -> Date = { twDateTime.now() }) {
        self.context = modelContext
        self.isReadOnlySnapshot = isReadOnlySnapshot

        self.priceCheckClock = priceCheckClock
        self.sim = priceCheckSimulation ?? simObject(modelContext: modelContext)
        self.stockCatalogUpdater = StockCatalogUpdater(modelContext: modelContext)
//        self.tech = technical(modelContext: modelContext)

//        if defaults.money == 0 {
//            let dateStart = twDateTime.calendar.date(byAdding: .year, value: -3, to: twDateTime.startOfDay()) ?? Date.distantFuture
//            setDefaults(start: dateStart, money: 70.0, invest: 2)
//            defaults.set(start: dateStart, money: 70.0, invest: 2)
//        }
//        self.stocks = (try? Stock.fetchAll(in: context)) ?? []
//        if self.stocks.count == 0 {
//            let group1: [(sId: String, sName: String)] = [
//                (sId: "3653", sName: "健策"),
//                (sId: "3017", sName: "奇鋐"),
//                (sId: "2368", sName: "金像電"),
//                (sId: "2330", sName: "台積電")]
//            self.newStock(in: context, stocks: group1, group: "股群_1")
//
//            let group2: [(sId: String, sName: String)] = [
//                (sId: "2324", sName: "仁寶"),
//                (sId: "1301", sName: "台塑"),
//                (sId: "1216", sName: "統一"),
//                (sId: "2317", sName: "鴻海")]
//            self.newStock(in: context, stocks: group2, group: "股群_2")
//        }

        self.versionNow = versionNo + (buildNo == "0" ? "" : " (\(buildNo))")

        self.sim.tech.automaticYahooUpdateRequest = { [weak self] stocks in
            self?.startAutomaticYahooUpdate(stocks: stocks)
        }
        self.sim.tech.requiredDataRuleMigrationRequest = { [weak self] stocks in
            guard let self else { return }
            let groupedStocks = self.sim.stocks.filter { !$0.group.isEmpty }
            self.startDailyPriceUpdate(
                stocks: groupedStocks.isEmpty ? stocks : groupedStocks,
                ensureFollowUpIfBusy: true
            )
        }
        configureObservers()
    }

    func visibleTrades(_ trades: [Trade], for stock: Stock) -> [Trade] {
        let start = twDateTime.startOfDay(stock.dateRequestStart)
        return (retainedPresentations[stock.sId]?.presentedTrades(trades) ?? trades).filter {
            !$0.isDeleted && $0.stock.sId == stock.sId && $0.dateTime >= start
                && $0.priceClose.isFinite && $0.priceClose > 0
        }
    }

    func resolvedTradeDate(for requestedDate: Date?, in trades: [Trade], stock: Stock) -> Date? {
        let visible = visibleTrades(trades, for: stock).sorted { $0.dateTime > $1.dateTime }
        guard let requestedDate else { return visible.first?.date }
        let requestedDay = twDateTime.startOfDay(requestedDate)
        return visible.first(where: { $0.date <= requestedDay })?.date ?? visible.last?.date
    }

    func latestVisibleTrade(for stock: Stock, through date: Date? = nil) -> Trade? {
        if let retained = retainedPresentations[stock.sId] {
            if let latest = retained.latest, latest.dateTime <= (date ?? .distantFuture) { return latest }
            // Date-specific selection keeps the existing bounded query below.
        }
        let stockID = stock.persistentModelID
        let lower = twDateTime.startOfDay(stock.dateRequestStart)
        let upper = date ?? .distantFuture
        let maximumClose = Double.greatestFiniteMagnitude
        var descriptor = FetchDescriptor<Trade>(predicate: #Predicate {
            $0.stock.persistentModelID == stockID && $0.dateTime >= lower && $0.dateTime <= upper
                && $0.priceClose > 0 && $0.priceClose <= maximumClose
        }, sortBy: [SortDescriptor(\.dateTime, order: .reverse)])
        descriptor.fetchLimit = 1
        guard let row = try? context.fetch(descriptor).first else { return nil }
        return retainedPresentations[stock.sId]?.presentedTrades([row]).first(where: { $0.dateTime <= upper }) ?? row
    }

    func cachedOrderedTrades(for stock: Stock) -> [Trade]? {
        let stockID = stock.sId
        guard let entry = orderedTradeCache[stockID],
              entry.requestStart == twDateTime.startOfDay(stock.dateRequestStart) else { return nil }
        // SwiftData does not synchronously notify every inverse relationship
        // insertion. Inspect only pending membership changes, not all history.
        guard entry.pendingMembership == pendingTradeMembership(for: stockID) else {
            invalidateOrderedTradeCache(for: stockID)
            return nil
        }
        orderedTradeCacheOrder.removeAll { $0 == stockID }
        orderedTradeCacheOrder.append(stockID)
        return visibleTrades(entry.trades, for: stock)
    }

    func storeOrderedTrades(_ trades: [Trade], for stock: Stock) {
        let stockID = stock.sId
        // Only observe this stock's input signal and request-window bound.
        // Observing the context's inserted/deleted arrays (even when filtered
        // to stockID) subscribes every cached stock to another stock's save.
        // Membership is checked explicitly on lookup and on save instead.
        let start = withObservationTracking {
            _ = stock.tradeInputChanges.revision
            return twDateTime.startOfDay(stock.dateRequestStart)
        } onChange: { [weak self] in
            MainActor.assumeIsolated { self?.invalidateOrderedTradeCache(for: stockID) }
        }
        let entry = OrderedTradeCacheEntry(requestStart: start,
            trades: visibleTrades(trades, for: stock).sorted { $0.dateTime > $1.dateTime },
            pendingMembership: pendingTradeMembership(for: stockID))
        orderedTradeCache[stockID] = entry
        orderedTradeCacheOrder.removeAll { $0 == stockID }
        orderedTradeCacheOrder.append(stockID)

        while orderedTradeCacheOrder.count > 12 {
            let removedStockID = orderedTradeCacheOrder.removeFirst()
            orderedTradeCache.removeValue(forKey: removedStockID)
        }
    }

    func invalidateOrderedTradeCache() {
        orderedTradeCache.removeAll(keepingCapacity: true)
        orderedTradeCacheOrder.removeAll(keepingCapacity: true)
        let revision = orderedTradeCacheRevision &+ 1
        globalOrderedTradeCacheRevision = revision
        stockOrderedTradeCacheRevisions.removeAll(keepingCapacity: true)
        orderedTradeCacheRevision = revision
    }

    private func invalidateOrderedTradeCache(for stockID: String, notifyEvenIfUncached: Bool = false) {
        let wasCached = orderedTradeCache.removeValue(forKey: stockID) != nil
        guard wasCached || notifyEvenIfUncached else { return }
        orderedTradeCacheOrder.removeAll { $0 == stockID }
        let revision = orderedTradeCacheRevision &+ 1
        stockOrderedTradeCacheRevisions[stockID] = revision
        orderedTradeCacheRevision = revision
    }

    private func pendingTradeMembership(for stockID: String) -> PendingTradeMembership {
        func identities(_ models: [any PersistentModel]) -> Set<ObjectIdentifier> {
            Set(models.compactMap { model in
                guard let trade = model as? Trade, trade.stock.sId == stockID else { return nil }
                return ObjectIdentifier(trade)
            })
        }
        return PendingTradeMembership(inserted: identities(context.insertedModelsArray),
                                      deleted: identities(context.deletedModelsArray))
    }

    func hasPendingResults(for stock: Stock) -> Bool {
        sim.tech.hasPendingDataRecalculation(in: [stock])
    }

    /// Completion flags on an individual row are not a validity guarantee.
    /// Versions and persistent dirty boundaries govern the displayed result.
    func isTradeResultPending(_ trade: Trade) -> Bool { trade.simulationResultPending }

    func isTradeTechnicalResultPending(_ trade: Trade) -> Bool { trade.technicalResultPending }

    func pendingResultsMessage(for stock: Stock) -> String? {
        if hasRetainedPresentation(for: stock) { return "顯示上次模擬結果" }
        guard hasPendingResults(for: stock) else { return nil }
        if stock.calculationWindow.firstPriceDate == nil {
            return "尚無股價"
        }
        if !stock.calculationWindow.hasSimulationDates {
            return "尚無模擬日期"
        }
        return "模擬待算"
    }

    private func isTradeWriteEligible(_ trade: Trade) -> Bool {
        !isReadOnlySnapshot && !hasRetainedPresentation(for: trade.stock)
            && trade.modelContext === context && !visibleTrades([trade], for: trade.stock).isEmpty
            && !trade.isBeforeSimulationStart && !isTradeResultPending(trade)
    }

    func canEditTrade(_ trade: Trade) -> Bool {
        !isTradeOperationLocked && isTradeWriteEligible(trade)
    }

    func canShowIntradaySuggestions(for trade: Trade, asOf: Date = twDateTime.now()) -> Bool {
        IntradayScenarioPolicy.permits(trade, asOf: asOf)
            && !visibleTrades([trade], for: trade.stock).isEmpty
            && !trade.isBeforeSimulationStart && !hasPendingDisplayedResults(for: trade.stock)
    }

    @MainActor
    func updateStockCatalogIfNeeded(force: Bool = false) {
#if DEBUG
        if previewsHistorySettings || ForegroundPriceResponseFixtureData.isEnabled() { return }
#endif
        guard !isReadOnlySnapshot, stockCatalogUpdateTask == nil else { return }
        if BackgroundCloseRuntime.shared.enabled, UIApplication.shared.applicationState != .active { return }
        guard force || StockCatalogUpdater.needsRefresh(
            lastSuccess: defaults.stockCatalogLastUpdated
        ) else {
            return
        }

        stockCatalogUpdateTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { stockCatalogUpdateTask = nil }
            do {
                if let summary = try await stockCatalogUpdater.refreshIfNeeded(force: force) {
                    sim.stocks = sim.getStocks()
                    simLog.addLog(
                        "TWSE 股票名錄完成：\(summary.total) 筆，新增 \(summary.inserted)，"
                        + "改名 \(summary.renamed)，下市標記 \(summary.markedUnlisted)。"
                    )
                }
            } catch {
                simLog.addLog("TWSE 股票名錄更新失敗：\(error.localizedDescription)")
            }
        }
    }

    private func configureObservers() {
        // A save clears inserted/deletedModelsArray; capture affected stock
        // identities before it commits, then invalidate only those entries.
        // A stock field update alone does not alter list membership; changes
        // to its window are already observed by storeOrderedTrades.
        // MarketDay is a shared input, not a Trade list membership change.
        // Its dependent stocks publish their recalculated presentation later.
        presentationCacheWillSaveSubscription = NotificationCenter.default
            .publisher(for: ModelContext.willSave, object: context)
            .sink { [weak self] _ in
                guard let self else { return }
                let models = self.context.insertedModelsArray + self.context.deletedModelsArray
                let changed = self.context.changedModelsArray
                var affected: Set<String> = []
                for model in models + changed {
                    if let trade = model as? Trade {
                        affected.insert(trade.stock.sId)
                    }
                }
                for model in models {
                    if let stock = model as? Stock { affected.insert(stock.sId) }
                }
                self.pendingPresentationSaveScope = affected
            }
        presentationCacheSaveSubscription = NotificationCenter.default
            .publisher(for: ModelContext.didSave, object: context)
            .sink { [weak self] _ in
                guard let self else { return }
                let affected = self.pendingPresentationSaveScope
                self.pendingPresentationSaveScope = nil
                guard !self.orderedTradeCache.isEmpty else { return }
                if let affected {
                    for stockID in affected { self.invalidateOrderedTradeCache(for: stockID) }
                } else {
                    // No observed pre-save identity set: fail closed rather
                    // than risk keeping a deleted/inserted row in the UI.
                    self.invalidateOrderedTradeCache()
                }
            }
        BackgroundCloseRuntime.shared.attach(self)
        backgroundCloseActive = BackgroundCloseRuntime.shared.isRunning
        NotificationCenter.default.addObserver(self, selector: #selector(self.backgroundCloseChanged), name: BackgroundCloseRuntime.stateChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.onViewWillTransition), name: UIDevice.orientationDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.appNotification), name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.appNotification), name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.setRequestStatus), name: NSNotification.Name("requestRunning"), object: nil)
    }

    let classIcon: [String] = ["iphone", "iphone.landscape", "ipad", "ipad.landscape", "ipad"]

    enum WidthClass: Int, Comparable {
        static func < (lhs: WidthClass, rhs: WidthClass) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
        case compact = 0
        case widePhone = 1
        case regular = 2
        case widePad = 3
    }


    var doubleColumn: Bool {
        return isPad && isLandScape && UIApplication.shared.isNotSplitOrSlideOver
    }

    func pageColumn(_ hClass: UserInterfaceSizeClass?) -> Bool {
        return hClass == .regular && doubleColumn
    }

    var currentWidthClass: WidthClass = .compact
    func widthClass(_ hClass: UserInterfaceSizeClass?) -> WidthClass {
        var wClass: WidthClass
        switch hClass {
        case .compact:
            if !isPad && isLandScape && UIApplication.shared.isNotSplitOrSlideOver {
                wClass = .widePhone
            } else {
                wClass = .compact
            }
        case .regular:
            if isPad && isLandScape && UIApplication.shared.isNotSplitOrSlideOver {
                wClass = .widePad
            } else if isPad {
                wClass = .regular
            } else {
                wClass = .widePhone
            }
        default:
            wClass = .compact
        }
        if currentWidthClass != wClass && (!isPad || wClass != .compact) { //排除.compact column的情形
            currentWidthClass = wClass
            NSLog("widthClass: \(wClass)")
        }
        return wClass
    }

    func widthCG(_ hClass: UserInterfaceSizeClass?, CG: [CGFloat]) -> CGFloat {
        let i = widthClass(hClass).rawValue
        if i < CG.count {
            return CG[i]
        } else if let cg = CG.last {
            return cg
        } else {
            return 0
        }
    }

    var searchText: [String]? = nil {    //搜尋String以空格逗號分離為關鍵字Array
        didSet {
            self.fetchStocks(searchText)
        }
    }

    var searchTextInGroup: Bool {    //單詞的搜尋目標已在股群內？
        if let search = searchText, search.count == 1 {
            if self.sim.stocks.map({ $0.sId }).contains(search[0]) || self.sim.stocks.map({ $0.sName }).contains(search[0]) {
                return true
            }
        }
        return false
    }

    private var prefixedStocks: [[Stock]] {
        Dictionary(grouping: self.sim.stocks) { (stock: Stock) in
            stock.prefix
        }.values
            .map { $0.map { $0 }.sorted { $0.sName < $1.sName } }
            .sorted { $0[0].prefix < $1[0].prefix }
    }

    var prefixs: [String] {
        prefixedStocks.map { $0[0].prefix }
    }

    func theGroupStocks(_ stock: Stock) -> [Stock] {
        return self.sim.stocks.filter { $0.group == stock.group }.sorted { $0.sName < $1.sName }
    }

    func theGroupPrefixs(_ stock: Stock) -> [String] {
        var thePrefixs: [String] = []
        let stocks = theGroupStocks(stock)
        for s in stocks {
            if let p = thePrefixs.last, s.prefix == p {
                //首字重複不取
            } else {
                thePrefixs.append(s.prefix)
            }
        }
        return thePrefixs
    }

    func shiftRightStock(_ stock: Stock, groupStocks: [Stock]? = nil) -> Stock {
        let stocks = groupStocks ?? self.sim.stocks
        if let i = stocks.firstIndex(of: stock) {
            if i > 0 {
                return stocks[i - 1]
            } else {
                return stocks[stocks.count - 1]
            }
        }
        return stock
    }

    func shiftLeftStock(_ stock: Stock, groupStocks: [Stock]? = nil) -> Stock {
        let stocks = groupStocks ?? self.sim.stocks
        if let i = stocks.firstIndex(of: stock) {
            if i < stocks.count - 1 {
                return stocks[i + 1]
            } else {
                return stocks[0]
            }
        }
        return stock
    }

    func shiftLeftGroup(_ stock: Stock) -> Stock {
        if let i = groups.firstIndex(of: stock.group) {
            if i < groups.count - 1 {
                return groupStocks[i + 1][0]
            } else {
                return groupStocks[0][0]
            }
        }
        return stock
    }

    func shiftRightGroup(_ stock: Stock) -> Stock {
        if let i = groups.firstIndex(of: stock.group) {
            if i > 0 {
                return groupStocks[i - 1][0]
            } else {
                return groupStocks[groups.count - 1][0]
            }
        }
        return stock
    }


    func prefixStocks(prefix: String, group: String? = nil) -> [Stock] {
        guard let stocks = prefixedStocks.first(where: { $0.first?.prefix == prefix }) else {
            return []
        }

        if let g = group {
            return stocks.filter { $0.group == g }
        }
        return stocks
    }

    var groupStocks: [[Stock]] {
        return self.groupStocksComputed
    }

    private var groupStocksComputed: [[Stock]] {
        Dictionary(grouping: sim.stocks) { (stock: Stock) in
            stock.group
        }.values
            .map { $0.map { $0 }.sorted { $0.sName < $1.sName } }
            .sorted { $0[0].group < $1[0].group }
    }

    var groups: [String] {
        groupStocks.map { $0[0].group }.filter { $0 != "" }
    }

    var newGroupName: String {
        var nameInGroup: String = "股群_"
        var numberInGroup: Int = 0
        for groupName in self.groups {
            if let numbersRange = groupName.rangeOfCharacter(from: .decimalDigits) {
                let n = Int(groupName[numbersRange.lowerBound..<numbersRange.upperBound]) ?? 0
                if n > numberInGroup {
                    nameInGroup = String(groupName[..<numbersRange.lowerBound])
                    numberInGroup = n
                }
            }
        }
        return (nameInGroup + String(numberInGroup + 1))
    }

    var searchGotResults: Bool { //查無搜尋目標？
        if let firstGroup = groupStocks.first?[0].group, firstGroup == "" {
            return true
        }
        return false
    }

    var isRunning: Bool {
        self.runningMsg.count > 0
    }

    /// Any operation that can write Trade prices, technical values, or
    /// simulation results must be serialized with the others.
    var blocksBackgroundCloseUpdate: Bool {
        isTradeOperationLocked || priceUpdateTask != nil || calendarConfirmationTask != nil || stockCatalogUpdateTask != nil
            || isSimulationSettingsPresented || isHistoryCleanupPresented || isCatalogSearchActive
    }

    @Published private(set) var backgroundCloseActive = false

    var isTradeOperationLocked: Bool {
        backgroundCloseActive || isUpdatingPrices || isChangingSimulation || isRunning || sim.tech.isRequestActive
            || pendingMigrationPriceUpdate != nil
    }

    @discardableResult
    private func beginSimulationChange(_ operation: SimulationDataOperation) -> Bool {
        guard !isTradeOperationLocked else { return false }
        invalidateOrderedTradeCache()
        isChangingSimulation = true
        runningMsg = operation.startMessage
        priceUpdateMessage = ""
        simulationStatusMessage = operation.startMessage
        simulationOperation = operation
        return true
    }

    private func finishSimulationChange() {
        isChangingSimulation = false

        if let pendingStocks = pendingPriceUpdateStocks {
            let catchUp = pendingPriceUpdateAllowsPostCloseCatchUp
            pendingPriceUpdateStocks = nil
            startDailyPriceUpdate(stocks: pendingStocks, allowsPostCloseCatchUp: catchUp)
        }
    }

    private func completeSimulationChange(_ message: String? = nil) {
        if !isUpdatingPrices, !retainedPresentations.isEmpty {
            publishPriceUpdatePresentation(generation: presentationGeneration,
                interrupted: Task.isCancelled, failedStockIDs: [])
        }
        runningMsg = ""
        simulationStatusMessage = message
            ?? (sim.tech.hasPendingDataRecalculation(in: sim.getStocks())
                ? "可計算部分已更新，仍有資料待補齊或計算" : nil)
            ?? simulationOperation?.completionMessage
            ?? "模擬資料作業完成"
        finishSimulationChange()
    }

    /// Progress notifications remain useful for presenting intermediate text,
    /// but the operation that started the recalculation owns the final unlock.
    /// This direct completion path prevents a missed notification from leaving
    /// the UI permanently disabled after the calculation has already finished.
    private func simulationRequestDidComplete() {
        guard isChangingSimulation else { return }
        completeSimulationChange()
    }

    @MainActor
    @discardableResult
    func startRequiredDataRuleMigrationIfNeeded() -> Bool {
        guard !isReadOnlySnapshot else { return false }

        let groupedStocks = sim.getStocks()
        guard !groupedStocks.isEmpty,
              sim.tech.hasPendingDataRecalculation(in: groupedStocks) else {
            return false
        }

        // Keep version migration independent from the price-update lifecycle.
        // The root view calls this on first appearance, and UIApplication
        // activation calls it again whenever the app returns to the foreground.
        startDailyPriceUpdate(
            stocks: groupedStocks,
            ensureFollowUpIfBusy: true
        )
        return true
    }

    @MainActor
    func requestTWSEBatchContinuation(_ progress: TWSEBatchProgress, stocks: [Stock],
                                      preservesBatchQueue: Bool = false) async -> Int? {
        guard !Task.isCancelled else { return nil }
        twseBatchStockIDs = Set(stocks.map(\.sId))
        // A foreground/migration request for this same in-flight scope must
        // not silently restart downloading after the user chooses Cancel.
        if !preservesBatchQueue {
            pendingPriceUpdateStocks = pendingPriceUpdateStocks?.filter { !twseBatchStockIDs.contains($0.sId) }
            if pendingPriceUpdateStocks?.isEmpty == true { pendingPriceUpdateStocks = nil }
        }
        priceUpdateMessage = "本批下載完成，尚待補 \(progress.remainingMonths) 個月份"
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                twseBatchContinuation = continuation
                twseBatchPrompt = progress
                if Task.isCancelled { resolveTWSEBatchContinuation(months: nil) }
            }
        } onCancel: { [weak self] in
            Task { @MainActor in self?.resolveTWSEBatchContinuation(months: nil) }
        }
    }

    @MainActor
    func resolveTWSEBatchContinuation(months: Int?) {
        guard let continuation = twseBatchContinuation else { return }
        twseBatchContinuation = nil
        twseBatchPrompt = nil
        if months == nil { declinedTWSEBatchStockIDs.formUnion(twseBatchStockIDs) }
        twseBatchStockIDs = []
        continuation.resume(returning: months)
    }

    private var pendingYahooTradingDayRecheck = false
    private var isConfinedPriceUpdate = false
    private var deferredYahooTimerStocks: [Stock]?

    @MainActor
    func startIndividualPriceUpdate(stock: Stock) {
        guard !isTradeOperationLocked, !stock.group.isEmpty else { return }
        startDailyPriceUpdate(stocks: [stock], confinesStockScope: true)
    }

    @MainActor
    func startManualPriceUpdate(stocks: [Stock]) {
        guard !isReadOnlySnapshot, !stocks.isEmpty else { return }
        pendingYahooTradingDayRecheck = true
        startDailyPriceUpdate(stocks: stocks, ensureFollowUpIfBusy: true)
    }

    @MainActor
    func startDailyPriceUpdate(
        stocks: [Stock],
        ensureFollowUpIfBusy: Bool = false,
        deferWhileSearching: Bool = false,
        bypassMigrationWarning: Bool = false,
        allowProvisionalCalendar: Bool = false,
        isYahooTimerRequest: Bool = false,
        allowsPostCloseCatchUp: Bool = true,
        confinesStockScope: Bool = false
    ) {
        guard !isReadOnlySnapshot else { return }
        guard !stocks.isEmpty else { return }
        // A timer never becomes a deferred foreground catch-up. The active
        // update or dismissal will re-enter the existing lifecycle normally.
        if isYahooTimerRequest {
            if isConfinedPriceUpdate {
                deferredYahooTimerStocks = stocks
                return
            }
            guard sim.tech.yahooSchedulingIsForeground,
                  priceCheckClock() < YahooBatchSchedule.automaticEnd(priceCheckClock()),
                  priceUpdateTask == nil, !isUpdatingPrices,
                  !isSimulationSettingsPresented, !isHistoryCleanupPresented,
                  !isCatalogSearchActive, twseBatchContinuation == nil,
                  !isChangingSimulation, !isRunning, !sim.tech.isRequestActive else { return }
        }
        if confinesStockScope {
            guard stocks.count == 1, priceUpdateTask == nil, !isTradeOperationLocked,
                  !isSimulationSettingsPresented, !isHistoryCleanupPresented,
                  twseBatchContinuation == nil else { return }
        }
        if twseBatchContinuation != nil {
            let otherStocks = isConfinedPriceUpdate ? stocks : stocks.filter { !twseBatchStockIDs.contains($0.sId) }
            if !otherStocks.isEmpty {
                queuePriceUpdate(otherStocks, allowsPostCloseCatchUp: allowsPostCloseCatchUp)
            }
            return
        }

        // Resolve the migration warning in the same scope as the actual update.
        let updateStocks = confinesStockScope ? stocks : sim.unifiedUpdateScope(for: stocks)
        if BackgroundCloseRuntime.shared.enabled {
            // A background-only launch must not indirectly start calendar HTTP through the root view.
            guard UIApplication.shared.applicationState == .active else { return }
            if BackgroundCloseRuntime.shared.isRunning {
                if confinesStockScope {
                    priceUpdateMessage = "正在更新收盤資料，請稍後再更新本股。"
                    return
                }
                queuePriceUpdate(updateStocks, allowsPostCloseCatchUp: allowsPostCloseCatchUp)
                BackgroundCloseRuntime.shared.cancelForForeground()
                return
            }
        }

        // UIKit cannot present the root warning while the settings sheet is
        // still dismissing. Keep the request, then resume from sheet.onDismiss.
        if isSimulationSettingsPresented || isHistoryCleanupPresented {
            queuePriceUpdate(updateStocks, allowsPostCloseCatchUp: allowsPostCloseCatchUp)
            return
        }

        if bypassMigrationWarning {
            migrationWarningSession.acknowledge()
        }
        let requiresDataRuleMigration = sim.tech.hasPendingDataRuleMigration(in: updateStocks)

        if requiresDataRuleMigration, !migrationWarningSession.isAcknowledged {
            let pendingActions = sim.tech.pendingMigrationUserActions(in: updateStocks)
            if pendingActions.actions > 0 {
                pendingMigrationPriceUpdate = (
                    updateStocks,
                    ensureFollowUpIfBusy,
                    deferWhileSearching,
                    confinesStockScope
                )
                let message = "新版資料／模擬規則 \(Technical.dataRuleVersion) 必須完整重算。"
                    + "\(pendingActions.stocks) 檔股票共有 \(pendingActions.actions) 筆人工操作；"
                    + "重算會保留仍有效者，並清除已冗餘或無法成立者。"
                // Root appearance, scene activation and daily refresh can all
                // reach this gate before confirmation. Keep the visible item
                // (and its identity) unchanged for the same warning, while
                // still refreshing the pending request above.
                if let alert = simulationMigrationAlert,
                   case .warning = alert.kind,
                   alert.message == message {
                    return
                }
                simulationMigrationAlert = SimulationMigrationAlert(kind: .warning, message: message)
                return
            }
        }

        let requiresHistoryRebuild = updateStocks.contains(where: \.requiresHistoryRebuild)
        let requiresDataRecalculation = requiresDataRuleMigration || requiresHistoryRebuild

        // Searching may postpone ordinary network refreshes, but it must not
        // hide or defer a required T/S migration. The unified pipeline first
        // completes official inputs, then performs the semantic migration.
        if deferWhileSearching, isCatalogSearchActive, !requiresDataRecalculation {
            pendingAutomaticPriceUpdateStocks = mergedStocks(
                pendingAutomaticPriceUpdateStocks,
                with: updateStocks
            )
            simLog.addLog("搜尋股票中；自動股價更新已延後至離開搜尋後。")
            return
        }

        guard priceUpdateTask == nil, !isUpdatingPrices else {
            // A foreground transition can arrive while the task that was
            // suspended in the background is still finishing. Coalesce any
            // number of such requests into one guaranteed follow-up pass.
            if ensureFollowUpIfBusy || requiresDataRecalculation || !allowProvisionalCalendar {
                queuePriceUpdate(updateStocks, allowsPostCloseCatchUp: allowsPostCloseCatchUp)
                simLog.addLog("App 回到前景；已排定目前更新完成後再更新一次。")
            }
            return
        }

        guard !isChangingSimulation, !isRunning, !sim.tech.isRequestActive else {
            if ensureFollowUpIfBusy || requiresDataRecalculation || !allowProvisionalCalendar {
                queuePriceUpdate(updateStocks, allowsPostCloseCatchUp: allowsPostCloseCatchUp)
                simLog.addLog("目前有資料作業；已優先排定規則遷移與後續更新。")
            }
            return
        }

#if DEBUG
        if previewsHistorySettings {
            if requiresDataRecalculation { previewHistoryInputProgress() }
            return
        }
#endif

        // The legacy real-time timer calls Technical directly, so stop it
        // before the modern daily-price pipeline begins.
        if !confinesStockScope {
            invalidateTimer()
            cancelScheduledOfficialCloseUpdate()
        }

        if confinesStockScope {
            for stock in updateStocks { invalidateOrderedTradeCache(for: stock.sId) }
        } else {
            invalidateOrderedTradeCache()
        }
        isConfinedPriceUpdate = confinesStockScope
        isUpdatingPrices = true
        isMigratingSimulationData = false
        simulationStatusMessage = ""
        priceUpdateMessage = requiresHistoryRebuild ? "正在檢查及補齊歷史股價…" : "準備更新股價..."

        if !confinesStockScope {
            priceCheckGeneration += 1
            calendarConfirmation = .none
        }
        let generation = priceCheckGeneration
        let presentationStocks = confinesStockScope ? updateStocks : nil
        priceUpdateTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if allowProvisionalCalendar,
               let provisional = await sim.provisionalNoPriceWork(asOf: priceCheckClock()) {
                calendarConfirmation = .pending
                priceUpdateMessage = "依已存日曆暫無更新；交易日曆背景確認中。"
                simLog.addLog("暫定無更新（非完成確認）；本機讀取 個股 \(provisional.stockHistoryReads)／大盤 \(provisional.marketHistoryReads)。")
                isUpdatingPrices = false
                priceUpdateTask = nil
                confirmCalendarInBackground(generation: generation)
                if let pending = pendingPriceUpdateStocks {
                    let catchUp = pendingPriceUpdateAllowsPostCloseCatchUp
                    pendingPriceUpdateStocks = nil
                    startDailyPriceUpdate(stocks: pending, ensureFollowUpIfBusy: true, allowsPostCloseCatchUp: catchUp)
                }
                return
            }
            guard retainPriceUpdatePresentation(generation: generation, confinedStocks: presentationStocks) else {
                priceUpdateMessage = "讀取上次模擬結果失敗；請稍後再試。"
                priceUpdateHasIncompleteWork = true
                isUpdatingPrices = false
                priceUpdateTask = nil
                if confinesStockScope { finishConfinedPriceUpdate() }
                return
            }
            let recheckYahoo = confinesStockScope || pendingYahooTradingDayRecheck
            if !confinesStockScope { pendingYahooTradingDayRecheck = false }
            let summary = await sim.updateDailyPrices(
                stocks: updateStocks,
                clock: priceCheckClock,
                recheckYahooTradingDay: recheckYahoo,
                allowsPostCloseCatchUp: allowsPostCloseCatchUp && !isYahooTimerRequest,
                forceTWSECheck: recheckYahoo,
                confinesStockScope: confinesStockScope,
                onProgress: { [weak self] message in
                    guard let self, generation == self.priceCheckGeneration else { return }
                    self.isMigratingSimulationData = false
                    self.simulationStatusMessage = ""
                    self.priceUpdateMessage = message
                },
                onRecalculationProgress: { [weak self] message in
                    guard let self, generation == self.priceCheckGeneration else { return }
                    self.isMigratingSimulationData = true
                    self.priceUpdateMessage = ""
                    self.simulationStatusMessage = message
                },
                onBatchCompletion: { [weak self] progress in
                    guard let self else { return nil }
                    return await self.requestTWSEBatchContinuation(progress, stocks: updateStocks,
                        preservesBatchQueue: confinesStockScope)
                },
                onStockPublished: { [weak self] stock in
                    guard let self, generation == self.priceCheckGeneration else { return }
                    self.publishProgressiveStock(stock, generation: generation)
                }
            )
            guard generation == priceCheckGeneration else { return }
            publishPriceUpdatePresentation(generation: generation,
                interrupted: Task.isCancelled || summary.twse.wasInterrupted,
                failedStockIDs: summary.twse.pendingCalculationStockIDs, confinedStocks: presentationStocks)
            isMigratingSimulationData = false
            simulationStatusMessage = ""

            let marketStatus: String
            switch summary.twse.marketDayStatus {
            case .tradingDay:
                marketStatus = "交易日"
            case .closed:
                marketStatus = "休市"
            case .unknown:
                marketStatus = "尚未確認"
            }
            simLog.recordPriceUpdate(
                PriceUpdateDiagnosticSnapshot(
                    completedAt: priceCheckClock(),
                    statusText: summary.statusText,
                    expectedTradingDate: summary.twse.expectedCompletedTradingDay,
                    marketStatus: marketStatus,
                    twseRequestedMonths: summary.twse.requestedMonths,
                    twseFailedMonths: summary.twse.failedMonths,
                    twsePendingHistoryMonths: summary.twse.remainingHistoryMonths,
                    yahooRequestedStocks: summary.yahoo.requestedStocks,
                    yahooUpdatedStocks: summary.yahoo.updatedStocks,
                    yahooSuccessfulStocks: summary.yahoo.successfulStockIDs.count,
                    yahooSkippedStocks: summary.twse.realtimeBlockedStockIDs.count,
                    timings: summary.twse.timings,
                    marketRequestedMonths: summary.twse.market.requestedMonths,
                    marketFailedMonths: summary.twse.market.failedMonths,
                    yahooMarketFailed: summary.yahoo.marketFailed,
                    provisionalStocks: summary.twse.provisionalStockIDs.count
                )
            )
            simLog.addLog(summary.twse.timings.diagnosticText)
            priceUpdateMessage = summary.statusText
            if confinesStockScope {
                priceUpdateHasIncompleteWork = summary.hasIncompleteWork
                if let stock = updateStocks.first {
                    priceUpdateMessage = "\(stock.sId) \(stock.sName)：\(summary.statusText)"
                }
                isUpdatingPrices = false
                priceUpdateTask = nil
                presentPriceUpdateResult(summary.twse)
                finishConfinedPriceUpdate()
                return
            }
            if let cleanupSummary = historyCleanupSummary {
                priceUpdateMessage = cleanupSummary + " " + priceUpdateMessage
                historyCleanupSummary = nil
            }
            let groupedStocksAfterUpdate = sim.getStocks()
            if groupedStocksAfterUpdate.contains(where: \.requiresHistoryRebuild) {
                priceUpdateMessage = "歷史資料尚待重算；請按更新股價繼續。" + summary.statusText
            } else if sim.tech.hasPendingDataRecalculation(in: groupedStocksAfterUpdate) {
                priceUpdateMessage = "資料尚待補齊或重算；請按更新股價繼續。" + priceUpdateMessage
            }
            BackgroundCloseRuntime.shared.recordForeground(summary, sim: sim, context: context)
            priceUpdateHasIncompleteWork = summary.hasIncompleteWork
                || groupedStocksAfterUpdate.contains(where: \.requiresHistoryRebuild)
                || sim.tech.hasPendingDataRecalculation(in: groupedStocksAfterUpdate)
            isUpdatingPrices = false
            priceUpdateTask = nil

            // A version migration can require several bounded six-month
            // download passes. The user accepted the replay risk for this
            // migration session already; do not ask again after every batch.
            // Reset only after every grouped stock has reached the new T/S.
            migrationWarningSession.finishBatch(
                hasPendingMigration: sim.tech.hasPendingDataRuleMigration(in: sim.getStocks())
                    || sim.getStocks().contains(where: \.requiresHistoryRebuild)
            )

            presentPriceUpdateResult(summary.twse)

            scheduleOfficialCloseUpdateIfNeeded(stocks: updateStocks, summary: summary.twse)

            pendingPriceUpdateStocks = pendingPriceUpdateStocks?.filter {
                !declinedTWSEBatchStockIDs.contains($0.sId)
            }
            if pendingPriceUpdateStocks?.isEmpty == true { pendingPriceUpdateStocks = nil }
            declinedTWSEBatchStockIDs = []
            if let pendingStocks = pendingPriceUpdateStocks {
                let catchUp = pendingPriceUpdateAllowsPostCloseCatchUp
                pendingPriceUpdateStocks = nil
                startDailyPriceUpdate(stocks: pendingStocks, allowsPostCloseCatchUp: catchUp)
            }
        }
    }

    private func finishConfinedPriceUpdate() {
        isConfinedPriceUpdate = false
        declinedTWSEBatchStockIDs = []
        let timerStocks = deferredYahooTimerStocks
        deferredYahooTimerStocks = nil
        if let pending = pendingPriceUpdateStocks {
            let catchUp = pendingPriceUpdateAllowsPostCloseCatchUp
            pendingPriceUpdateStocks = nil
            startDailyPriceUpdate(stocks: pending, allowsPostCloseCatchUp: catchUp)
        } else if let timerStocks {
            startAutomaticYahooUpdate(stocks: timerStocks)
        }
    }

    /// A routine replay may retain manual intent every time. Only actual
    /// version migrations or cleared intent require a result alert.
    func presentPriceUpdateResult(_ summary: simObject.TWSEUpdateSummary) {
        if summary.migratedDataRuleStocks > 0 {
            simulationMigrationAlert = SimulationMigrationAlert(
                kind: .result,
                message: "資料規則更新完成："
                    + "\(summary.migratedDataRuleStocks) 檔已套用 \(Technical.dataRuleVersion)。"
                    + summary.userActions.resultMessage
            )
        } else if summary.userActions.cleared > 0 {
            simulationMigrationAlert = SimulationMigrationAlert(
                kind: .result,
                message: summary.userActions.resultMessage,
                title: "人工操作變更"
            )
        }
    }

    private func confirmCalendarInBackground(generation: Int) {
        // A new foreground pass can share the actor's existing HTTP request.
        // Cancelling the old waiter does not cancel that shared request.
        calendarConfirmationTask?.cancel()
        calendarConfirmationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let decision = await sim.tech.refreshTradingCalendar(for: priceCheckClock())
            guard !Task.isCancelled, generation == priceCheckGeneration else { return }
            calendarConfirmationTask = nil
            if decision.status == .unknown {
                calendarConfirmation = .failed
                priceUpdateMessage = "依已存日曆暫無更新；交易日曆尚未確認，請稍後再試。"
                return
            }
            calendarConfirmation = .none
            // Re-enter all normal busy/migration/settings gates and re-read the
            // current groups, time and data. No stale Stock scope is retained.
            // Even an unchanged calendar can finish after the next market open.
            startDailyPriceUpdate(stocks: sim.getStocks(), ensureFollowUpIfBusy: true)
        }
    }

    @MainActor
    func simulationSettingsWillPresent() {
        isSimulationSettingsPresented = true
    }

    @MainActor
    func historyCleanupWillPresent() {
        isHistoryCleanupPresented = true
    }

    @MainActor
    func historyCleanupDidDismiss() {
        guard historyCleanupTask == nil else { return }
        if let candidates = pendingHistoryCleanup {
            guard beginSimulationChange(.cleanHistory) else { return }
            pendingHistoryCleanup = nil
            historyCleanupTask = Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let result = try await StockHistory.clean(candidates, in: context) { [weak self] message in
                        self?.simulationStatusMessage = message
                        // Let SwiftUI paint the status and service navigation
                        // before each synchronous SwiftData transaction step.
                        try? await Task.sleep(for: .milliseconds(20))
                    }
                    invalidateOrderedTradeCache()
                    historyCleanupRevision += 1
                    historyCleanupSummary = "已清除 \(result.stocks) 檔、\(result.rows) 筆歷史資料。"
                    completeSimulationChange(historyCleanupSummary)
                } catch {
                    completeSimulationChange("歷史資料清理失敗：\(error.localizedDescription)")
                }
                historyCleanupTask = nil
                resumeAfterHistoryCleanup()
            }
        } else {
            resumeAfterHistoryCleanup()
        }
    }

    @MainActor
    private func resumeAfterHistoryCleanup() {
        isHistoryCleanupPresented = false
        if let stocks = pendingPriceUpdateStocks {
            let catchUp = pendingPriceUpdateAllowsPostCloseCatchUp
            pendingPriceUpdateStocks = nil
            startDailyPriceUpdate(stocks: stocks, ensureFollowUpIfBusy: true, allowsPostCloseCatchUp: catchUp)
        } else if !startRequiredDataRuleMigrationIfNeeded() {
            historyCleanupSummary = nil
        }
    }

    @MainActor
    func requestHistoryCleanup(_ candidates: [StockHistory.Candidate]) throws {
        guard !isReadOnlySnapshot, !isTradeOperationLocked, isHistoryCleanupPresented else {
            throw StockHistory.CleanupError.selectionChanged
        }
        pendingHistoryCleanup = candidates
    }

    @MainActor
    func simulationSettingsDidDismiss() {
        isSimulationSettingsPresented = false
        // Applying dates changes the detail/toolbar's disabled state. Do this
        // only after dismissal, so the sheet retains its presentation owner.
        let applySettings = pendingSimulationSettings
        pendingSimulationSettings = nil
        applySettings?()
        if let stocks = pendingPriceUpdateStocks {
            let catchUp = pendingPriceUpdateAllowsPostCloseCatchUp
            pendingPriceUpdateStocks = nil
            startDailyPriceUpdate(stocks: stocks, ensureFollowUpIfBusy: true, allowsPostCloseCatchUp: catchUp)
        }
    }

    @MainActor
    func confirmRequiredSimulationMigration() {
        guard let pending = pendingMigrationPriceUpdate else {
            simulationMigrationAlert = nil
            return
        }
        pendingMigrationPriceUpdate = nil
        simulationMigrationAlert = nil
        migrationWarningSession.acknowledge()
        startDailyPriceUpdate(
            stocks: pending.stocks,
            ensureFollowUpIfBusy: pending.ensureFollowUpIfBusy,
            deferWhileSearching: pending.deferWhileSearching,
            bypassMigrationWarning: true,
            confinesStockScope: pending.confinesStockScope
        )
    }

#if DEBUG
    func previewHistoryCleanupProgress() {
        historyCleanupWillPresent()
        _ = beginSimulationChange(.cleanHistory)
        simulationStatusMessage = "1101 測試股票 正在清理歷史資料"
    }

    func previewHistoryInputProgress() {
        isUpdatingPrices = true
        isMigratingSimulationData = false
        simulationStatusMessage = ""
        priceUpdateMessage = (historyCleanupSummary.map { $0 + " " } ?? "")
            + "正在檢查及補齊歷史股價…"
    }

    func previewHistoryRecalculationProgress() {
        isMigratingSimulationData = true
        simulationStatusMessage = "1101 測試股票 正在完整重算技術值與模擬"
    }
#endif

    @MainActor
    func cancelScheduledOfficialCloseUpdate() {
        officialCloseUpdateTask?.cancel()
        officialCloseUpdateTask = nil
    }

    @MainActor
    private func scheduleOfficialCloseUpdateIfNeeded(
        stocks: [Stock],
        summary: simObject.TWSEUpdateSummary
    ) {
        cancelScheduledOfficialCloseUpdate()
        guard summary.marketDayStatus == .tradingDay else { return }

        let now = priceCheckClock()
        let publicationTime = twDateTime.time1535(now)
        guard now < publicationTime else { return }

        let interval = publicationTime.timeIntervalSince(now)
        simLog.addLog("已排定 15:35 補抓 TWSE 當日正式資料。")
        officialCloseUpdateTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(interval))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.officialCloseUpdateTask = nil
            self.startDailyPriceUpdate(
                stocks: stocks,
                ensureFollowUpIfBusy: true,
                deferWhileSearching: true,
                allowsPostCloseCatchUp: false
            )
        }
    }

    @MainActor
    func catalogSearchDidBegin() {
        guard !isCatalogSearchActive else { return }
        isCatalogSearchActive = true

        // The intraday Yahoo timer lives in Technical and otherwise fires
        // without changing uiObject.isUpdatingPrices. Pause it explicitly so
        // it cannot interrupt or race with catalog selection.
        if sim.tech.hasScheduledPriceUpdate {
            pendingAutomaticPriceUpdateStocks = mergedStocks(
                pendingAutomaticPriceUpdateStocks,
                with: sim.stocks
            )
            invalidateTimer()
            simLog.addLog("搜尋股票中；盤中定時更新已暫停。")
        }
    }

    @MainActor
    func catalogSearchDidEnd() {
        guard isCatalogSearchActive else { return }
        isCatalogSearchActive = false

        guard let stocks = pendingAutomaticPriceUpdateStocks else { return }
        pendingAutomaticPriceUpdateStocks = nil
        startDailyPriceUpdate(
            stocks: stocks,
            ensureFollowUpIfBusy: true
        )
    }

    @MainActor
    private func startAutomaticYahooUpdate(stocks: [Stock]) {
        guard !isReadOnlySnapshot, !stocks.isEmpty else { return }
        startDailyPriceUpdate(stocks: stocks, isYahooTimerRequest: true)
    }

    private func queuePriceUpdate(_ stocks: [Stock], allowsPostCloseCatchUp: Bool) {
        let catchUp = allowsPostCloseCatchUp
            || (pendingPriceUpdateStocks != nil && pendingPriceUpdateAllowsPostCloseCatchUp)
        pendingPriceUpdateStocks = mergedStocks(pendingPriceUpdateStocks, with: stocks)
        pendingPriceUpdateAllowsPostCloseCatchUp = catchUp
    }

    private func mergedStocks(_ existing: [Stock]?, with incoming: [Stock]) -> [Stock] {
        var byID = Dictionary(uniqueKeysWithValues: (existing ?? []).map { ($0.sId, $0) })
        for stock in incoming {
            byID[stock.sId] = stock
        }
        return Array(byID.values)
    }

    func deleteTrades(_ stocks: [Stock], oneMonth: Bool = false) {
        guard !isReadOnlySnapshot else { return }
        guard !stocks.isEmpty else { return }
        guard beginSimulationChange(.deleteAndRecalculate) else { return }

        // If deleting only the last month, we use a [start, end) half-open window for clarity
        let endExclusive = twDateTime.startOfDay() // delete trades strictly before 'today'
        let startInclusive: Date? = oneMonth ? (twDateTime.calendar.date(byAdding: .month, value: -1, to: endExclusive)) : nil

        do {
            var affected = Set<Stock>()
            for stock in stocks {
                // Build a descriptor-level filter instead of post-fetch filtering
                let trades = try Trade.fetch(
                    in: context,
                    for: stock,
                    start: startInclusive,
                    end: endExclusive,
                    TWSE: nil,
                    userActions: nil,
                    fetchLimit: nil,
                    ascending: true
                )
                guard !trades.isEmpty else { continue }
                stock.invalidateCalculationWindow()
                try stock.forgetHistoryMonths(containing: trades.map(\.dateTime))
                StockHistory.invalidate(stock)
                for t in trades { context.delete(t) }
                affected.insert(stock)
            }
            try context.save()

            if !affected.isEmpty {
                let list = Array(affected)
                pendingPriceUpdateStocks = list
                pendingPriceUpdateAllowsPostCloseCatchUp = true
                completeSimulationChange("資料已刪除，準備由 TWSE 補回並重算")
            } else {
                completeSimulationChange("沒有需要刪除或重算的資料")
            }
        } catch {
            NSLog("deleteTrades(fetch with end) error: \(error.localizedDescription)")
            completeSimulationChange("刪除與重算失敗")
        }
    }

//    func moveStocks(_ stocks: [Stock], toGroup: String = "") {
//        self.moveStocksToGroup(stocks, group: toGroup)
//    }

    func addInvest(_ trade: Trade) {
        guard canEditTrade(trade) else { return }
        guard beginSimulationChange(.manualInvest) else { return }
        self.addInvestLocal(trade)
    }

    func setReversed(_ trade: Trade) {
        guard canEditTrade(trade) else { return }
        guard beginSimulationChange(.reverseTrade) else { return }
        self.setReversedLocal(trade)
    }

//    var simDefaults: (first: Date, start: Date, money: Double, invest: Double, text: String) {
//        let defaults = self.simDefaultsLocal
//        let startX = twDateTime.stringFromDate(defaults.start, format: "起始日yyyy/MM/dd")
//        let moneyX = String(format: "起始本金%.f萬元", defaults.money)
//        let investX = (defaults.invest > 9 ? "自動無限加碼" : (defaults.invest > 0 ? String(format: "自動%.0f次加碼", defaults.invest) : ""))
//        let txt = "新股預設：\(startX) \(moneyX) \(investX)"
//        return (defaults.first, defaults.start, defaults.money, defaults.invest, txt)
//    }

    func stocksSummary(_ stocks: [Stock]) -> String {
        guard !sim.tech.hasPendingDataRecalculation(in: stocks) else {
            return "部分模擬結果尚待補齊或計算"
        }
        let summary = self.stocksSummaryLocal(stocks)
        let count = String(format: "%.f支股 ", summary.count)
        let roi = String(format: "平均年報酬:%.1f%% ", summary.roi)
        let days = String(format: "平均週期:%.f天", summary.days)
        return "\(count) \(roi) \(days)"
    }

    @discardableResult
    func reloadNow(_ stocks: [Stock], action: Technical.simAction) -> Bool {
        guard !isReadOnlySnapshot else { return false }
        guard !stocks.isEmpty else { return false }
        guard beginSimulationChange(.recalculate) else { return false }
        self.reloadNowLocal(stocks, action: action)
        return true
    }

    func applySetting(_ stock: Stock? = nil, dateStart: Date, moneyBase: Double, autoInvest: Double, applyToGroup: Bool? = false, applyToAll: Bool) {
        guard !isReadOnlySnapshot else { return }
        if isSimulationSettingsPresented {
            pendingSimulationSettings = { [weak self] in
                self?.applySetting(stock, dateStart: dateStart, moneyBase: moneyBase,
                    autoInvest: autoInvest, applyToGroup: applyToGroup, applyToAll: applyToAll)
            }
            return
        }
        guard beginSimulationChange(.applySettings) else { return }
        var stocks: [Stock] = []
        if applyToAll {
            stocks = self.sim.stocks
        } else if let st = stock {
            if let ag = applyToGroup, ag == true {
                for g in self.groupStocks {
                    if g[0].group == st.group {
                        for s in g {
                            stocks.append(s)
                        }
                    }
                }
            } else {
                stocks = [st]
            }
        }
        if stocks.count > 0 {
            self.settingStocks(stocks, dateStart: dateStart, moneyBase: moneyBase, autoInvest: autoInvest,
                localOnly: !applyToAll && applyToGroup != true && stock != nil)
        }
        /*
        // RETIRED: Legacy simTesting completed synchronously against live data.
        // Internal Backtest no longer enters this UI workflow.
        if stocks.isEmpty || defaults.simTesting {
            completeSimulationChange()
        }
        */
        if stocks.isEmpty {
            completeSimulationChange()
        }
    }

    func applyDefaultSetting(
        dateStart: Date,
        moneyBase: Double,
        autoInvest: Double,
        groupNames: Set<String>,
        applyToAll: Bool
    ) {
        guard !isReadOnlySnapshot else { return }
        if isSimulationSettingsPresented {
            pendingSimulationSettings = { [weak self] in
                self?.applyDefaultSetting(dateStart: dateStart, moneyBase: moneyBase,
                    autoInvest: autoInvest, groupNames: groupNames, applyToAll: applyToAll)
            }
            return
        }
        let appliesToExistingStocks = applyToAll || !groupNames.isEmpty
        guard beginSimulationChange(
            appliesToExistingStocks ? .applySettings : .saveDefaults
        ) else { return }

        defaults.set(start: dateStart, money: moneyBase, invest: autoInvest)

        let groupedStocks = sim.stocks.filter { !$0.group.isEmpty }
        let targetStocks: [Stock]
        if applyToAll {
            targetStocks = groupedStocks
        } else if !groupNames.isEmpty {
            targetStocks = groupedStocks.filter { groupNames.contains($0.group) }
        } else {
            targetStocks = []
        }

        if targetStocks.isEmpty {
            completeSimulationChange()
        } else {
            settingStocks(
                targetStocks,
                dateStart: dateStart,
                moneyBase: moneyBase,
                autoInvest: autoInvest
            )
        }
    }

    @objc private func onViewWillTransition(_ notification: Notification) {
        if UIDevice.current.orientation.isValidInterfaceOrientation {
            if UIDevice.current.orientation.isLandscape {
                self.isLandScape = true
            } else if !UIDevice.current.orientation.isFlat {
                if self.isLandScape {   //由橫轉直時
                    self.selected = nil
                }
                self.isLandScape = false
            }
            //            NSLog("\(isLandScape ? "LandScape" : "Portrait")")
        } else {
            // When orientation is not valid (e.g., face up/unknown), avoid deprecated UIScreen.main; infer from current traits when possible
            let traits = UITraitCollection.current
            if traits.horizontalSizeClass != .unspecified && traits.verticalSizeClass != .unspecified {
                self.isLandScape = (traits.horizontalSizeClass == .regular && traits.verticalSizeClass == .compact)
            } else {
                // Default to previous value to avoid flicker when we can't infer reliably
                self.isLandScape = self.isLandScape
            }
        }
    }

    @objc private func setRequestStatus(_ notification: Notification) {
        if let userInfo = notification.userInfo, let msg = userInfo["msg"] as? String {
            let isSimulationRequest = isChangingSimulation
            runningMsg = ""
            if msg == "" {   //股價更新完畢自動展開最新一筆
                if let stock = pageStock, self.appJustActivated {
                    self.selected = try? stock.lastTrade(in: context)?.date 
                    self.appJustActivated = false
                }
            } else if msg == "pass!" {
                self.appJustActivated = false
            } else {
                runningMsg = msg
            }
            if isSimulationRequest {
                if msg == "" {
                    simulationStatusMessage = simulationOperation?.completionMessage
                        ?? "模擬資料作業完成"
                } else if msg == "pass!" {
                    simulationStatusMessage = simulationOperation?.completionMessage
                        ?? "模擬資料作業完成"
                } else {
                    simulationStatusMessage = simulationOperation?.progressMessage(from: msg)
                        ?? msg
                }
            }
            if msg == "" || msg == "pass!" {
                finishSimulationChange()
            }
        }
    }

    @objc private func backgroundCloseChanged() {
        backgroundCloseActive = BackgroundCloseRuntime.shared.isRunning
        guard !backgroundCloseActive, UIApplication.shared.applicationState == .active,
              let stocks = pendingPriceUpdateStocks else { return }
        let catchUp = pendingPriceUpdateAllowsPostCloseCatchUp
        pendingPriceUpdateStocks = nil
        startDailyPriceUpdate(stocks: stocks, ensureFollowUpIfBusy: true, allowsPostCloseCatchUp: catchUp)
    }

    @objc private func appNotification(_ notification: Notification) {
        switch notification.name {
        case UIApplication.didBecomeActiveNotification:
            sim.tech.yahooSchedulingIsForeground = true
            simLog.addLog("=== appDidBecomeActive v\(versionNow) ===")
            simLog.shrinkLog(200)
            self.versionLast = defaults.version
            /*
            // RETIRED: UserDefaults used to launch the legacy in-place test
            // runner whenever the app became active.
            if defaults.simTesting {
                sim.runTest()
                return
            }
            */
            defaults.setVersion(versionNow)
            var action: Technical.simAction? {
                if versionLast != versionNow {
                    if buildNo == "0" || versionLast == "" {
                        return .tUpdateAll      //改版後需要重算技術值時，應另起版號其build為0
                    } else {
                        return .simUpdateAll    //否則就只會更新模擬，不清除反轉和加碼，即使另起新版其build不為0或留空
                    }
                }
                return nil
            }
            self.appJustActivated = true
            // UIApplication activation is the authoritative foreground event.
            // Keep this direct fallback in addition to the root-view task so a
            // missed SwiftUI scene transition cannot suppress T/S migration.
            startRequiredDataRuleMigrationIfNeeded()
//                self.simUpdateNow(action: action)
//                sim.tech.downloadStocks()    //更新股票代號和簡稱的對照表   doItNow: true
//                DispatchQueue.global().async {
//                    self.sim.tech.downloadTrades(self.sim.stocks, requestAction: action)
//                }
        case UIApplication.willResignActiveNotification:
            sim.tech.yahooSchedulingIsForeground = false
            simLog.addLog("=== appWillResignActive ===")
            self.invalidateTimer()
        default:
            break
        }

    }

    // --------------------------------------------------

    func fetchStocks(_ searchText: [String]? = nil, in context: ModelContext? = nil) {
        let context = context ?? self.context
        if let searchText, !searchText.isEmpty {
            self.sim.stocks = ((try? Stock.fetch(
                in: context,
                sId: searchText,
                sName: searchText
            )) ?? []).filter { !$0.group.isEmpty }
        } else {
            self.sim.stocks = (try? Stock.fetchGrouped(in: context)) ?? []
        }
    }

    private func newStock(in context: ModelContext, stocks: [(sId: String, sName: String)], group: String? = nil) {
        for item in stocks {
//            let simDefaults = self.simDefaults
            let s = Stock(sId: item.sId, sName: item.sName, group: group ?? "", dateFirst: defaults.first, dateStart: defaults.start, simInvestAuto: defaults.invest, simMoneyBase: defaults.money)
            context.insert(s)
        }
        try? context.save()
        self.fetchStocks()
        NSLog("new stocks added: \(stocks)")
    }

    func reloadNowLocal(_ stocks: [Stock], action: Technical.simAction) {
        do {
            try sim.simulationInputs.prepareReload(stocks, action: action)
        } catch {
            completeSimulationChange("重新計算要求保存失敗，未啟動重算：\(error.localizedDescription)")
            return
        }
        self.sim.tech.downloadTrades(
            stocks,
            requestAction: action,
            allStocks: self.sim.stocks
        ) { [weak self] in
            self?.simulationRequestDidComplete()
        }
    }

//    func simUpdateNow(action: technical.simAction? = nil) {
//        sim.tech.downloadStocks()    //更新股票代號和簡稱的對照表   doItNow: true
//        DispatchQueue.global().async {
//            self.sim.tech.downloadTrades(self.sim.stocks, requestAction: action)
//        }
//
//    }

    func invalidateTimer() {
        sim.tech.invalidateTimer()
    }

    @discardableResult
    func moveStocksToGroup(
        _ stocks: [Stock],
        group: String = "",
        downloadNewStocks: Bool = true
    ) -> Bool {
        guard !isReadOnlySnapshot else { return false }
        guard !stocks.isEmpty else { return false }
        guard beginSimulationChange(.changeGroup) else { return false }
        let newStocks = stocks.filter { $0.group.isEmpty && !group.isEmpty }
        do {
            for stock in stocks {
                try StockHistory.changeGroup(stock, to: group, start: defaults.start,
                    money: defaults.money, investments: defaults.invest, in: context)
            }
            try context.save()
        } catch {
            do { try ModelRollback.restore(in: context) }
            catch {
                completeSimulationChange("股群資料復原失敗：\(error.localizedDescription)")
                return false
            }
            for stock in stocks { stock.invalidateCalculationWindow() }
            completeSimulationChange("股群更新失敗：\(error.localizedDescription)")
            return false
        }
        self.sim.stocks = self.sim.getStocks()
        if downloadNewStocks && newStocks.count > 0 {
            sim.tech.yahooBatchSchedule.newlyAddedStockIDs.formUnion(newStocks.map(\.sId))
            sim.tech.saveYahooBatchSchedule()
            pendingPriceUpdateStocks = newStocks
            pendingPriceUpdateAllowsPostCloseCatchUp = true
            completeSimulationChange("已加入股群，準備下載歷史資料")
        } else {
            completeSimulationChange()
        }
        return true
    }

//    func deleteTradesLocal(_ stocks: [Stock], oneMonth: Bool = false) {
//        DispatchQueue.global().async {
//            for stock in stocks {
//                stock.deleteTrades(oneMonth: oneMonth)
//            }
//            DispatchQueue.main.async {
//                let _ = self.sim.tech.downloadTrades(stocks, requestAction: (stocks.count > 1 ? .allTrades : .newTrades), allStocks: self.stocks)    //allTrades才會提示等候訊息
//            }
//        }
//    //}

    func addInvestLocal(_ trade: Trade) {
        guard isTradeWriteEligible(trade),
              !isTradeOperationLocked || (isChangingSimulation && simulationOperation == .manualInvest
                  && !isUpdatingPrices && !sim.tech.isRequestActive) else { return }
        do {
            guard try sim.simulationInputs.toggleInvestment(trade) else {
                completeSimulationChange("沒有可套用的手動加碼變更")
                return
            }
        } catch {
            completeSimulationChange("手動加碼保存失敗，未啟動重算：\(error.localizedDescription)")
            return
        }
        sim.tech.recalculateManualInput(trade.stock) { [weak self] message in
            guard let self else { return }
            self.invalidateOrderedTradeCache()
            self.completeSimulationChange(message ?? "")
        }
    }

    func setReversedLocal(_ trade: Trade) {
        guard isTradeWriteEligible(trade),
              !isTradeOperationLocked || (isChangingSimulation && simulationOperation == .reverseTrade
                  && !isUpdatingPrices && !sim.tech.isRequestActive) else { return }
        do {
            guard try sim.simulationInputs.toggleReversal(trade) else {
                completeSimulationChange("沒有可套用的反轉買賣變更")
                return
            }
        } catch {
            completeSimulationChange("反轉買賣保存失敗，未啟動重算：\(error.localizedDescription)")
            return
        }
        sim.tech.recalculateManualInput(trade.stock) { [weak self] message in
            guard let self else { return }
            self.invalidateOrderedTradeCache()
            self.completeSimulationChange(message ?? "")
        }
    }

    func settingStocks(_ stocks: [Stock], dateStart: Date, moneyBase: Double, autoInvest: Double,
                       localOnly: Bool = false) {
        let change: SimulationInputWriter.SettingsChange
        do {
            change = try sim.simulationInputs.applySettings(stocks, start: dateStart,
                money: moneyBase, investments: autoInvest)
        } catch {
            completeSimulationChange("模擬設定保存失敗，未啟動重算：\(error.localizedDescription)")
            return
        }
        guard !change.stocks.isEmpty else {
            completeSimulationChange(localOnly ? "" : "模擬設定未變更")
            return
        }
        if localOnly, let stock = change.stocks.first {
            // The caller explicitly chose this stock. Preserve the writer's
            // full S or necessary T/S boundary without starting a price request.
            sim.tech.recalculateManualInput(stock) { [weak self] message in
                guard let self else { return }
                self.invalidateOrderedTradeCache()
                self.completeSimulationChange(message ?? "")
            }
        } else if change.startChanged {
            // Complete official inputs first; a full dirty boundary survives
            // cancellation, failed downloads and App restarts.
            pendingPriceUpdateStocks = change.stocks
            pendingPriceUpdateAllowsPostCloseCatchUp = true
            completeSimulationChange("模擬期間已變更，準備完整重算")
        } else {
            sim.tech.downloadTrades(change.stocks, requestAction: .simUpdateAll, allStocks: sim.stocks) { [weak self] in
                self?.simulationRequestDidComplete()
            }
        }
    }

//    var simDefaultsLocal: (first: Date, start: Date, money: Double, invest: Double) {
//        let start = defaults.object(forKey: "simDateStart") as? Date ?? Date.distantFuture
//        let money = defaults.double(forKey: "simMoneyBase")
//        let invest = defaults.double(forKey: "simAutoInvest")
//        let first = twDateTime.calendar.date(byAdding: .year, value: -1, to: start) ?? start
//        return (first, start, money, invest)
//    }
//
//    func setDefaults(start: Date, money: Double, invest: Double) {
//        defaults.set(start, forKey: "simDateStart")
//        defaults.set(money, forKey: "simMoneyBase")
//        defaults.set(invest, forKey: "simAutoInvest")
//    }

    func stocksSummaryLocal(_ stocks: [Stock], date: Date? = nil) -> (count: Double, roi: Double, days: Double) {
        if stocks.count == 0 {
            return (0, 0, 0)
        }
        var sumRoi: Double = 0
        var sumDays: Double = 0
        var includedCount = 0
        for stock in stocks {
            if let trade = latestVisibleTrade(for: stock, through: date),
               !trade.isBeforeSimulationStart, !isTradeResultPending(trade) {
                sumRoi += (trade.rollAmtRoi / stock.years)
                sumDays += trade.days
                includedCount += 1
            }
        }
        guard includedCount > 0 else { return (0, 0, 0) }
        let count = Double(includedCount)
        let roi = sumRoi / count
        let days = sumDays / count
        return (count, roi, days)
    }

//    var simTesting: Bool {
//        defaults.testing
//    }

//    func runTest() {
//        let start = self.simTestStart ?? (twDateTime.calendar.date(byAdding: .year, value: -15, to: twDateTime.startOfDay()) ?? Date.distantPast)   //測試15年內每年的模擬3年的成績
//        NSLog("")
//        NSLog("== simTesting \(twDateTime.stringFromDate(start)) ==")
//        var groupRoi: String = ""
//        var groupDays: String = ""
//        for g in 0...(groupStocks.count - 1) {
//            let stocks = groupStocks[g]
//            let result = testStocks(stocks, start: start)
//            groupRoi = groupRoi + (groupRoi.count > 0 ? ",, " : "") + result.roi
//            groupDays = groupDays + (groupDays.count > 0 ? ",, " : "") + result.days
//        }
//        print("\n")
//        print(groupRoi)
//        print(groupDays)
//        print("\n")
//        NSLog("== simTesting finished. ==")
//        NSLog("")
//    }
//
//    private func testStocks(_ stocks: [Stock], start: Date) -> (roi: String, days: String) {
//        var roi: String = ""
//        var days: String = ""
//        let years: Int = Int(round(Date().timeIntervalSince(start) / 86400 / 365))
//        print("\n\n\(stocks[0].group)：(\(stocks.count)) 自\(twDateTime.stringFromDate(start, format: "yyyy"))第\(years)年起 ... ", terminator: "")
//        var nextYear: Date = start
//        while nextYear <= (twDateTime.calendar.date(byAdding: .year, value: -1, to: twDateTime.startOfDay()) ?? Date.distantPast) {
//            settingStocks(stocks, dateStart: nextYear, moneyBase: 500, autoInvest: 2)
//            for stock in stocks {
//                sim.tech.technicalUpdate(stock: stock, action: .simTesting)
//            }
//            let endYear = (twDateTime.calendar.date(byAdding: .year, value: 3, to: nextYear) ?? Date.distantFuture)
//            let summary = stocksSummaryLocal(stocks, date: endYear)
//            roi = String(format: "%.1f", summary.roi) + (roi.count > 0 ? ", " : "") + roi
//            days = String(format: "%.f", summary.days) + (days.count > 0 ? ", " : "") + days
//            print("\(twDateTime.stringFromDate(nextYear, format: "yyyy"))" + String(format: "(%.1f/%.f) ", summary.roi, summary.days), terminator: "")
//            nextYear = (twDateTime.calendar.date(byAdding: .year, value: 1, to: nextYear) ?? Date.distantPast)
//        }
//        return (roi, days)
//    }
}

extension UIApplication {
    public var isNotSplitOrSlideOver: Bool {
        // Prefer the key window from the active UIWindowScene to avoid deprecated UIApplication.windows
        let scenes = self.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }

        if let window = scenes
            .flatMap({ $0.windows })
            .first(where: { $0.isKeyWindow }) {
            return window.frame.width == window.screen.bounds.width
        }

        // Fallback: if we couldn't find a key window (e.g., during early launch), try any visible window from active scenes
        if let window = scenes
            .flatMap({ $0.windows })
            .first(where: { !$0.isHidden && $0.alpha > 0 }) {
            return window.frame.width == window.screen.bounds.width
        }

        return false
    }
}
