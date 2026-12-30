import Foundation
import SwiftData

/// 加權指數的日資料；Yahoo 當日暫時行情最後由 TWSE 正式日資料取代。
@Model
nonisolated final class MarketDay {
    @Attribute(.unique) var dateTime: Date
    var dataSource: String
    var quoteTime: Date? = nil
    var indexOpen: Double
    var indexHigh: Double
    var indexLow: Double
    var indexClose: Double
    // Nil distinguishes a legacy/uncomputed row from a valid partial window.
    var indexHighMax9: Double? = nil
    var indexLowMin9: Double? = nil
    // Market technical v3: nil is legacy/uncomputed, never a valid zero.
    // Market technical v4; nil is legacy/uncomputed.
    var indexHighDiff250: Double? = nil
    // Market v6: S-E02 decision values; raw OHLC supplies bounded continuation.
    var indexLowDiffZ125: Double? = nil
    var ma20DiffMax9: Double? = nil
    // Market v5: nil means not rebuilt. EMA fields support isolated intraday trials.
    var indexHighDiffZ250: Double? = nil // Legacy 250 x 250; not used by current rules.
    var indexHighDiffZ125: Double? = nil
    var oscZ125: Double? = nil
    var oscEMA12: Double? = nil
    var oscEMA26: Double? = nil
    var oscMACD9: Double? = nil
    var kdK: Double? = nil
    var kdD: Double? = nil
    var kdJZ250: Double? = nil
    var priceObservationCount: Int? = nil
    var pricePathPhaseRaw: Int
    var pricePathBarrier: Double?
    var pricePathAnchorClose: Double?
    var pricePathExtremeClose: Double?
    var pricePathDaysSinceExtreme: Int
    var technicalStateVersion: Int

    init(
        dateTime: Date,
        dataSource: String = "TWSE-MI_5MINS_HIST",
        indexOpen: Double,
        indexHigh: Double,
        indexLow: Double,
        indexClose: Double
    ) {
        self.dateTime = twDateTime.time1330(dateTime)
        self.dataSource = dataSource
        self.indexOpen = indexOpen
        self.indexHigh = indexHigh
        self.indexLow = indexLow
        self.indexClose = indexClose
        self.pricePathPhaseRaw = PricePathPhase.unavailable.rawValue
        self.pricePathBarrier = nil
        self.pricePathAnchorClose = nil
        self.pricePathExtremeClose = nil
        self.pricePathDaysSinceExtreme = 0
        self.technicalStateVersion = 0
    }

    var pricePathPhase: PricePathPhase {
        get { PricePathPhase(rawValue: pricePathPhaseRaw) ?? .unavailable }
        set { pricePathPhaseRaw = newValue.rawValue }
    }

    var hasCurrentTechnicalValues: Bool {
        guard hasUsableRawValues, technicalStateVersion == MarketDataStore.technicalStateVersion,
              let high = indexHighMax9, let low = indexLowMin9,
              let k = kdK, let d = kdD, let z = kdJZ250,
              let highDiff = indexHighDiff250, highDiff.isFinite,
              let lowZ = indexLowDiffZ125, let maMax = ma20DiffMax9,
              let highZ = indexHighDiffZ125, let oscZ = oscZ125,
              let ema12 = oscEMA12, let ema26 = oscEMA26, let macd9 = oscMACD9,
              [highZ, oscZ, ema12, ema26, macd9, lowZ, maMax].allSatisfy({ $0.isFinite }),
              let count = priceObservationCount, (1...250).contains(count),
              k.isFinite, d.isFinite, z.isFinite else { return false }
        return (count < 41 ? pricePathPhase == .unavailable : storedPricePathState != nil)
            && high.isFinite && low.isFinite && low > 0
            && high >= indexHigh && low <= indexLow
    }

    var isOfficial: Bool { dataSource == "TWSE-MI_5MINS_HIST" }

    var storedPricePathState: PricePathStoredState? {
        guard pricePathPhase != .unavailable,
              let barrier = pricePathBarrier,
              let anchorClose = pricePathAnchorClose,
              let extremeClose = pricePathExtremeClose,
              barrier.isFinite,
              barrier >= RollingPricePathClassifier.minimumBarrier,
              barrier <= RollingPricePathClassifier.maximumBarrier,
              anchorClose.isFinite,
              anchorClose > 0,
              extremeClose.isFinite,
              extremeClose > 0,
              (0..<250).contains(pricePathDaysSinceExtreme) else {
            return nil
        }
        return PricePathStoredState(
            phase: pricePathPhase,
            barrier: barrier,
            anchorClose: anchorClose,
            extremeClose: extremeClose,
            daysSinceExtreme: pricePathDaysSinceExtreme
        )
    }

    func applyPricePathState(_ state: PricePathStoredState?) {
        guard let state else {
            pricePathPhase = .unavailable
            pricePathBarrier = nil
            pricePathAnchorClose = nil
            pricePathExtremeClose = nil
            pricePathDaysSinceExtreme = 0
            return
        }
        pricePathPhase = state.phase
        pricePathBarrier = state.barrier
        pricePathAnchorClose = state.anchorClose
        pricePathExtremeClose = state.extremeClose
        pricePathDaysSinceExtreme = state.daysSinceExtreme
    }

    static func fetchAll(in context: ModelContext) throws -> [MarketDay] {
        try context.fetch(
            FetchDescriptor<MarketDay>(
                sortBy: [SortDescriptor(\.dateTime, order: .forward)]
            )
        )
    }

    /// Inclusive date bounds for consumers of already-persisted market values.
    /// Raw technical reconstruction has its own 249-official-point dependency.
    static func fetch(in context: ModelContext, from start: Date, through end: Date = .distantFuture) throws -> [MarketDay] {
        try context.fetch(FetchDescriptor<MarketDay>(
            predicate: #Predicate { $0.dateTime >= start && $0.dateTime <= end },
            sortBy: [SortDescriptor(\.dateTime, order: .forward)]))
    }

    /// The bounded market formula uses at most 249 valid official raw points
    /// preceding its target. Apply validity before limit so bad/Yahoo rows do
    /// not crowd out required predecessors.
    static func fetchOfficialRawPredecessors(before cutoff: Date, in context: ModelContext,
                                             limit: Int = 249) throws -> [MarketDay] {
        let maximum = Double.greatestFiniteMagnitude
        let source = #Predicate<MarketDay> {
            $0.dateTime < cutoff && $0.dataSource == "TWSE-MI_5MINS_HIST"
        }
        let openClose = #Predicate<MarketDay> {
            $0.indexOpen > 0 && $0.indexOpen <= maximum
                && $0.indexClose > 0 && $0.indexClose <= maximum
        }
        let highLow = #Predicate<MarketDay> {
            $0.indexHigh > 0 && $0.indexHigh <= maximum
                && $0.indexLow > 0 && $0.indexLow <= maximum
        }
        let validHigh = #Predicate<MarketDay> {
            $0.indexHigh >= $0.indexOpen && $0.indexHigh >= $0.indexClose
        }
        let validLow = #Predicate<MarketDay> {
            $0.indexLow <= $0.indexOpen && $0.indexLow <= $0.indexClose
        }
        let predicate = #Predicate<MarketDay> {
            source.evaluate($0) && openClose.evaluate($0) && highLow.evaluate($0)
                && validHigh.evaluate($0) && validLow.evaluate($0)
        }
        var descriptor = FetchDescriptor<MarketDay>(predicate: predicate,
            sortBy: [SortDescriptor(\.dateTime, order: .reverse)])
        descriptor.fetchLimit = limit
        return Array(try context.fetch(descriptor).reversed())
    }

    /// Same-day UI comparison. Like S55 strategy lookup, missing data stays
    /// missing instead of falling back to a different market day.
    static func fetchSameDay(
        as date: Date,
        in context: ModelContext
    ) throws -> MarketDay? {
        let target = twDateTime.time1330(date)
        var descriptor = FetchDescriptor<MarketDay>(
            predicate: #Predicate { $0.dateTime == target }
        )
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }
}

/// Research input, separate from strategy votes and the same-day UI lookup.
/// Build from the complete, frozen market history before slicing stock windows.
nonisolated struct MarketIndexExtremaLookup: Sendable {
    struct Observation: Codable, Equatable, Sendable {
        let date: Date
        let indexClose: Double
        let indexHighMax9: Double
        let indexLowMin9: Double
        let observationCount: Int
    }

    let observations: [Observation]

    init(modelContext: ModelContext) throws {
        let days = try MarketDay.fetchAll(in: modelContext).filter(\.isOfficial)
        guard days.allSatisfy(\.hasCurrentTechnicalValues) else {
            throw MarketDataStore.DataError.invalidResponse("大盤技術值尚未完成重建")
        }
        observations = days.enumerated().map { index, day in
            Observation(
                date: day.dateTime,
                indexClose: day.indexClose,
                indexHighMax9: day.indexHighMax9!,
                indexLowMin9: day.indexLowMin9!,
                observationCount: min(index + 1, 9)
            )
        }
    }

    func observation(before decisionDate: Date) -> Observation? {
        // Exclude the entire decision day, including queries made after 13:30.
        let cutoff = twDateTime.startOfDay(decisionDate)
        var lower = 0
        var upper = observations.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if observations[middle].date < cutoff {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return lower > 0 ? observations[lower - 1] : nil
    }
}

nonisolated struct MarketPricePathLookup: Equatable, Sendable {
    struct Observation: Equatable, Sendable {
        let date: Date
        let isOfficial: Bool
        let quoteTime: Date?
        let phase: PricePathPhase
        let indexLow: Double?
        let indexLowMin9: Double?
        let indexHigh: Double?
        let indexHighMax9: Double?
        let indexLowDiffZ125: Double?
        let ma20DiffMax9: Double?
        let indexHighDiffZ250: Double?
        let indexHighDiffZ125: Double?
        let oscZ125: Double?
        let indexHighDiff250: Double?
        let kdJZ250: Double?
        let priceObservationCount: Int

        init(date: Date, phase: PricePathPhase, isOfficial: Bool = true, quoteTime: Date? = nil, indexLow: Double? = nil, indexLowMin9: Double? = nil,
             indexHigh: Double? = nil, indexHighMax9: Double? = nil,
             indexLowDiffZ125: Double? = nil, ma20DiffMax9: Double? = nil,
             indexHighDiffZ250: Double? = nil, indexHighDiffZ125: Double? = nil, oscZ125: Double? = nil,
             indexHighDiff250: Double? = nil, kdJZ250: Double? = nil, priceObservationCount: Int = 0) {
            self.date = date
            self.isOfficial = isOfficial
            self.quoteTime = quoteTime
            self.phase = phase
            self.indexLow = indexLow
            self.indexLowMin9 = indexLowMin9
            self.indexHigh = indexHigh
            self.indexHighMax9 = indexHighMax9
            self.indexLowDiffZ125 = indexLowDiffZ125
            self.ma20DiffMax9 = ma20DiffMax9
            self.indexHighDiffZ250 = indexHighDiffZ250
            self.indexHighDiffZ125 = indexHighDiffZ125
            self.oscZ125 = oscZ125
            self.indexHighDiff250 = indexHighDiff250
            self.kdJZ250 = kdJZ250
            self.priceObservationCount = priceObservationCount
        }
    }

    private(set) var observations: [Observation] = []

    init(observations: [Observation] = []) {
        self.observations = observations.sorted { $0.date < $1.date }
    }

    init(modelContext: ModelContext, from start: Date = .distantPast,
         through end: Date = .distantFuture) throws {
        self.init(observations: try MarketDay.fetch(in: modelContext, from: start, through: end).filter(\.hasCurrentTechnicalValues).map {
            Observation(date: $0.dateTime, phase: $0.pricePathPhase, isOfficial: $0.isOfficial, quoteTime: $0.quoteTime,
                        indexLow: $0.indexLow,
                        indexLowMin9: $0.hasCurrentTechnicalValues ? $0.indexLowMin9 : nil,
                        indexHigh: $0.indexHigh,
                        indexHighMax9: $0.hasCurrentTechnicalValues ? $0.indexHighMax9 : nil,
                        indexLowDiffZ125: $0.indexLowDiffZ125, ma20DiffMax9: $0.ma20DiffMax9,
                        indexHighDiffZ125: $0.indexHighDiffZ125, oscZ125: $0.oscZ125,
                        indexHighDiff250: $0.indexHighDiff250, kdJZ250: $0.kdJZ250, priceObservationCount: $0.priceObservationCount ?? 0)
        })
    }

    /// S55：只讀同一市場交易日，盤中列使用該次 Yahoo 快照的完整滾動值。
    /// 正式歷史以同日收盤重播；缺日不以前日或未來日補位。
    func observation(on decisionDate: Date) -> Observation? {
        let target = twDateTime.startOfDay(decisionDate)
        var lower = 0
        var upper = observations.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if twDateTime.startOfDay(observations[middle].date) < target {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        guard lower < observations.count,
              twDateTime.startOfDay(observations[lower].date) == target else { return nil }
        return observations[lower]
    }

    /// Only the explicitly supplied live day may borrow the previous official state.
    /// Historical replay always keeps exact-day semantics. Never clone a MarketDay.
    func liveObservation(on decisionDate: Date, asOf now: Date, previousTradingDay: Date) -> Observation? {
        guard twDateTime.isSameDay(decisionDate, now) else {
            return observation(on: decisionDate)
        }
        if let current = observation(on: decisionDate),
           current.isOfficial || (current.quoteTime.map { $0 <= now.addingTimeInterval(twDateTime.quoteFutureTolerance) } ?? false) {
            return current
        }
        guard let previous = observation(on: previousTradingDay), previous.isOfficial,
              twDateTime.startOfDay(previous.date) < twDateTime.startOfDay(now) else { return nil }
        return previous
    }

    static func oscillatorDelta(current: Observation?, previous: Observation?, decisionDate: Date) -> Double {
        guard let current, let previous,
              twDateTime.isSameDay(current.date, decisionDate),
              current.date > previous.date,
              let currentValue = current.oscZ125, let previousValue = previous.oscZ125 else { return .nan }
        return currentValue - previousValue
    }

    func phase(on decisionDate: Date) -> PricePathPhase? {
        observation(on: decisionDate)?.phase
    }

    /// Legacy reference lookup for tests of historical rules; S55 uses on:.
    func phase(before decisionDate: Date) -> PricePathPhase? {
        observation(before: decisionDate)?.phase
    }

    func observation(before decisionDate: Date) -> Observation? {
        let cutoff = twDateTime.startOfDay(decisionDate)
        var lower = 0
        var upper = observations.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if observations[middle].date < cutoff {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        guard lower > 0 else { return nil }
        return observations[lower - 1]
    }

    var firstDate: Date? { observations.first?.date }
    var lastDate: Date? { observations.last?.date }
}

nonisolated enum MarketHigh9BuyRule {
    static func suppressesVote(market: MarketPricePathLookup.Observation?, grade: Trade.Grade,
                               decisionPhase: StrategyFitTrendPhase) -> Bool {
        guard grade >= .fine, decisionPhase != .neutral,
              let market, market.phase != .seekingPeakEarly,
              let high = market.indexHigh, let high9 = market.indexHighMax9,
              high.isFinite, high9.isFinite, high > 0 else { return false }
        return high == high9
    }
}

nonisolated enum MarketPricePathSellRule {
    static let ruleID = "S-P08"

    static func contribution(
        marketPhase: PricePathPhase?,
        stockPhase: PricePathPhase,
        grade: Trade.Grade
    ) -> Double {
        marketPhase == .seekingPeakLate
            && stockPhase == .seekingPeakLate
            && grade >= .high
            ? 1
            : 0
    }
}

/// S-N01a/b 已扣分時不再加票；三個分支合計最多扣一分。
nonisolated enum MarketLow9SellRule {
    static let ruleID = "S-N01c"

    static func contribution(originalMatched: Bool, market: MarketPricePathLookup.Observation?,
                             stockPhase: PricePathPhase, grade: Trade.Grade) -> Double {
        guard !originalMatched, grade != .none, grade < .wow,
              !(stockPhase == .seekingPeakLate && grade >= .fine),
              let low = market?.indexLow, let low9 = market?.indexLowMin9,
              low.isFinite, low9.isFinite, low > 0, low == low9 else { return 0 }
        return -1
    }
}

@MainActor
final class MarketDataStore {
    nonisolated static let technicalStateVersion = 7
    // Negative current version means an exact, already expanded pending row.
    // Zero/other versions remain unknown work and get conservative coverage.
    nonisolated static let pendingTechnicalStateVersion = -technicalStateVersion
    nonisolated static let earliestSupportedMonth = twDateTime.startOfMonth(
        twDateTime.dateFromString("2010/01/01")!
    )

    struct Record: Equatable, Sendable {
        let date: Date
        let open: Double
        let high: Double
        let low: Double
        let close: Double
    }

    /// Yahoo 的時間是行情時間；不能把快取的前日頁面當成今日資料。
    static func parseYahooQuote(_ html: String, asOf now: Date) throws -> Record {
        let pattern = #"<time\s+(?:datatime|datetime)="([^"]+)""#
        guard html.contains("<title>加權指數(^TWII)"),
              let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let range = Range(match.range(at: 1), in: html),
              let timestamp = twDateTime.strictDateFromString(String(html[range]), format: "yyyy/MM/dd HH:mm")
                ?? twDateTime.dateFromInternetTimestamp(String(html[range])),
              timestamp <= now.addingTimeInterval(twDateTime.quoteFutureTolerance),
              let open = YahooValueParser.labeledValue("開盤", inHTML: html).flatMap({ YahooValueParser.price($0) }),
              let high = YahooValueParser.labeledValue("最高", inHTML: html).flatMap({ YahooValueParser.price($0) }),
              let low = YahooValueParser.labeledValue("最低", inHTML: html).flatMap({ YahooValueParser.price($0) }),
              let close = YahooValueParser.labeledValue("成交", inHTML: html).flatMap({ YahooValueParser.price($0) }),
              high >= max(open, close), low <= min(open, close) else {
            throw DataError.invalidResponse("Yahoo 當日時間或開高低成交指數無效")
        }
        if twDateTime.startOfDay(timestamp) < twDateTime.startOfDay(now) {
            throw DataError.noCurrentQuote(timestamp)
        }
        guard twDateTime.isSameDay(timestamp, now) else {
            throw DataError.invalidResponse("Yahoo 行情日期無效")
        }
        return Record(date: timestamp, open: open, high: high, low: low, close: close)
    }

    func updateYahooQuote(asOf now: Date = twDateTime.now(), calculateTechnical: Bool = true) async throws -> Bool {
        if try MarketDay.fetchSameDay(as: now, in: context)?.isOfficial == true { return false }
        let url = URL(string: "https://tw.stock.yahoo.com/quote/%5ETWII")!
        let (data, response) = try await session.data(for: URLRequest(url: url, timeoutInterval: 30))
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let html = String(data: data, encoding: .utf8) else {
            throw DataError.invalidResponse("Yahoo HTTP 回應無效")
        }
        return try applyYahooQuote(Self.parseYahooQuote(html, asOf: now), asOf: now, calculateTechnical: calculateTechnical)
    }

    /// 每次從昨日正式前態重新試算，不能讓同日更新累加極值日數。
    @discardableResult
    func applyYahooQuote(_ record: Record, asOf now: Date, calculateTechnical: Bool = true) throws -> Bool {
        guard twDateTime.isSameDay(record.date, now),
              record.date <= now.addingTimeInterval(twDateTime.quoteFutureTolerance),
              [record.open, record.high, record.low, record.close].allSatisfy({ $0.isFinite && $0 > 0 }),
              record.high >= max(record.open, record.close),
              record.low <= min(record.open, record.close) else {
            throw DataError.invalidResponse("Yahoo 當日資料無效")
        }
        let existing = try MarketDay.fetchSameDay(as: record.date, in: context)
        if let existing {
            if existing.isOfficial { return false }
            if let quoteTime = existing.quoteTime, record.date < quoteTime { return false }
            if existing.quoteTime == record.date,
               existing.indexOpen == record.open, existing.indexHigh == record.high,
               existing.indexLow == record.low, existing.indexClose == record.close,
               existing.hasCurrentTechnicalValues { return false }
        }
        let cutoff = twDateTime.startOfDay(record.date)
        let prior = calculateTechnical ? try MarketDay.fetchOfficialRawPredecessors(before: cutoff, in: context) : []
        guard !calculateTechnical || !prior.isEmpty else {
            throw DataError.invalidResponse("大盤正式原始前態尚未取得")
        }
        advanceLookupEpoch()
        defer { advanceLookupEpoch() }
        let day = existing ?? MarketDay(dateTime: record.date, dataSource: "Yahoo",
            indexOpen: record.open, indexHigh: record.high, indexLow: record.low, indexClose: record.close)
        if existing == nil { context.insert(day) }
        day.dataSource = "Yahoo"; day.quoteTime = record.date
        day.indexOpen = record.open; day.indexHigh = record.high
        day.indexLow = record.low; day.indexClose = record.close
        day.technicalStateVersion = Self.pendingTechnicalStateVersion
        try RecalculationInvalidation.marketTechnical(writes: [day.dateTime], in: context)
        try saveTechnicalState()
        // Raw success is durable even when previous official inputs are not
        // ready. No technical version or dependent S completion is granted.
        guard calculateTechnical else { return true }
        var completed = false
        defer { if !completed { day.technicalStateVersion = Self.pendingTechnicalStateVersion } }
        var rolling = BoundedMarketTechnicalContext(priorPoints: prior.map(\.boundedRawPoint))
        guard let value = rolling.update(day.boundedRawPoint) else {
            throw DataError.invalidResponse("大盤當日有界技術值無法計算")
        }
        day.applyBoundedTechnicalValue(value)
        day.technicalStateVersion = Self.technicalStateVersion
        try saveTechnicalState()
        completed = true
        return true
    }

    struct UpdateSummary {
        var requestedMonths = 0
        var failedMonths = 0
        var remainingHistoryMonths = 0
        var remainingRecentMonths = 0
        var reachedBatchLimit = false
        var nextForwardMonth: Date?
        var insertedOrUpdatedDays = 0
        var isInputComplete = false
        var requiresTechnicalRebuild = false
        var isReadyForSimulation = false
        var firstDate: Date?
        var lastDate: Date?
        var segmentChecked = false

        var hasIncompleteWork: Bool {
            failedMonths > 0 || remainingHistoryMonths > 0 || remainingRecentMonths > 0 || requiresTechnicalRebuild
        }

        var statusText: String {
            if !isReadyForSimulation {
                if failedMonths > 0 {
                    return "大盤更新失敗 \(failedMonths) 個月份"
                }
                if remainingRecentMonths > 0 {
                    return "大盤近期尚待補 \(remainingRecentMonths) 個月份"
                }
                if remainingHistoryMonths == 0 {
                    if segmentChecked && !requiresTechnicalRebuild { return "大盤本盤段已查詢完成" }
                    return isInputComplete
                        ? "大盤等待統一重算"
                        : "大盤等待最近收盤資料"
                }
                return "大盤尚待補 \(remainingHistoryMonths) 個月份"
            }
            if insertedOrUpdatedDays > 0 {
                return "大盤更新 \(insertedOrUpdatedDays) 日"
            }
            return "大盤已是最新"
        }
    }

    enum DataError: LocalizedError {
        case invalidResponse(String)
        case noCurrentQuote(Date)

        var errorDescription: String? {
            switch self {
            case .invalidResponse(let detail): "大盤資料格式無效：\(detail)"
            case .noCurrentQuote: "Yahoo 尚無當日交易行情"
            }
        }
    }

    private let context: ModelContext
    private let session: URLSession
    private var requestInterval: TimeInterval = 1.5
    private let retryDelays: [TimeInterval]

    init(modelContext: ModelContext, session: URLSession = .shared, retryDelays: [TimeInterval] = [15, 30, 60]) {
        self.context = modelContext
        self.session = session
        self.retryDelays = retryDelays
    }

    nonisolated static func requiredStartMonth(for stocks: [Stock]) -> Date? {
        stocks
            .filter { !$0.group.isEmpty }
            .map(\.requiredTWSEHistoryStartMonth)
            .min()
            .map { max(earliestSupportedMonth, $0) }
    }

    static func parseMonth(_ data: Data, expectedMonth: Date, cutoff: Date) throws -> [Record] {
        guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              payload["stat"] as? String == "OK",
              let fields = payload["fields"] as? [String],
              fields == ["日期", "開盤指數", "最高指數", "最低指數", "收盤指數"],
              let rows = payload["data"] as? [[String]] else {
            throw DataError.invalidResponse("stat、fields 或 data 不符")
        }

        let monthRange = twDateTime.monthRange(containing: expectedMonth)
        var result: [Record] = []
        var seenDates: Set<Date> = []
        for (offset, row) in rows.enumerated() {
            guard row.count == 5 else {
                throw DataError.invalidResponse("第 \(offset + 1) 列欄位數不符")
            }
            guard let date = twDateTime.dateFromROCString(row[0].trimmingCharacters(in: .whitespacesAndNewlines)),
                  monthRange.contains(date) else {
                throw DataError.invalidResponse("第 \(offset + 1) 列日期無效")
            }
            if date > cutoff { continue }

            func number(_ index: Int) -> Double? {
                Double(
                    row[index]
                        .replacingOccurrences(of: ",", with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
            guard let open = number(1), let high = number(2),
                  let low = number(3), let close = number(4),
                  open.isFinite, high.isFinite, low.isFinite, close.isFinite,
                  open > 0, high >= max(open, close), low <= min(open, close), low > 0,
                  !seenDates.contains(date) else {
                throw DataError.invalidResponse("第 \(offset + 1) 列價格或重複日期無效")
            }
            seenDates.insert(date)
            result.append(Record(date: date, open: open, high: high, low: low, close: close))
        }
        guard !result.isEmpty else {
            throw DataError.invalidResponse("月份沒有截止日前的交易資料")
        }
        return result.sorted { $0.date < $1.date }
    }

    // Ephemeral lookup cache invalidation, scoped to this model container.
    // Durable validity remains the per-row technical version and stock S dirty.
    private static let lookupEpochs = NSMapTable<AnyObject, NSNumber>.weakToStrongObjects()
    static func lookupEpoch(in context: ModelContext) -> UInt64 {
        lookupEpochs.object(forKey: context.container)?.uint64Value ?? 0
    }
    private func advanceLookupEpoch() {
        Self.lookupEpochs.setObject(NSNumber(value: Self.lookupEpoch(in: context) &+ 1), forKey: context.container)
    }

    private(set) var lastTechnicalWriteDates: [Date] = []
    // Isolated failure fixtures use the same transaction seam as stock replay.
    var technicalSave: (() throws -> Void)?
    private func saveTechnicalState() throws {
        if let technicalSave { try technicalSave() } else { try context.save() }
    }

    /// Include unknown work before converting any rows to the already-expanded
    /// marker. A later raw batch must not erase an earlier unknown origin.
    private func pendingTechnicalDates(in days: [MarketDay], changedDates: [Date] = []) -> Set<Date> {
        let officialDates = days.filter { $0.isOfficial && $0.hasUsableRawValues }.map(\.dateTime)
        var count = 0
        var unknown = changedDates
        var staleCounts: Set<Date> = []
        for day in days {
            if day.hasUsableRawValues && day.isOfficial { count += 1 }
            let expected = min(count + (day.isOfficial ? 0 : 1), 250)
            if day.technicalStateVersion != Self.pendingTechnicalStateVersion {
                if !day.hasCurrentTechnicalValues { unknown.append(day.dateTime) }
                else if day.priceObservationCount != expected {
                    // A changed prefix count identifies this affected target,
                    // not a new raw correction to expand another 249 rows.
                    staleCounts.insert(day.dateTime)
                }
            }
        }
        let known = Set(days.filter { $0.technicalStateVersion == Self.pendingTechnicalStateVersion }.map(\.dateTime))
        return known.union(staleCounts).union(MarketTechnicalCoverage.affected(
            targetDates: days.map(\.dateTime), officialDates: officialDates, changedDates: unknown))
    }

    func rebuildPricePath(force: Bool = false) throws {
        let days = try MarketDay.fetchAll(in: context)
        let pending = force ? Set(days.map(\.dateTime)) : pendingTechnicalDates(in: days)
        let targets = days.filter { pending.contains($0.dateTime) }
        lastTechnicalWriteDates = []
        guard !targets.isEmpty else { return }
        advanceLookupEpoch()
        defer { advanceLookupEpoch() }
        for day in targets { day.technicalStateVersion = Self.pendingTechnicalStateVersion }
        try RecalculationInvalidation.marketTechnical(writes: targets.map(\.dateTime), in: context)
        try saveTechnicalState()
        var completed = false
        defer { if !completed { for day in targets { day.technicalStateVersion = Self.pendingTechnicalStateVersion } } }
        let inputs = days.map { day in
            MarketReplayPoint(point: day.boundedRawPoint, usable: day.hasUsableRawValues,
                official: day.isOfficial, pending: pending.contains(day.dateTime))
        }
        let values = try Self.marketReplayValues(inputs, checksCancellation: false)
        for (day, value) in zip(days, values) {
            if let value {
                day.applyBoundedTechnicalValue(value)
                day.technicalStateVersion = Self.technicalStateVersion
                lastTechnicalWriteDates.append(day.dateTime)
            }
        }
        try saveTechnicalState()
        completed = true
    }

    /// The foreground pass keeps the original two durable checkpoints:
    /// invalidate dependent S and save pending T, calculate from raw points,
    /// then commit the completed T. Only Sendable values cross the executor.
    func rebuildPricePathInBackground() async throws {
        guard PriceUpdateLease.isBusy(context), technicalSave == nil else {
            try rebuildPricePath()
            return
        }
        let days = try MarketDay.fetchAll(in: context)
        let pending = pendingTechnicalDates(in: days)
        let targets = days.filter { pending.contains($0.dateTime) }
        lastTechnicalWriteDates = []
        guard !targets.isEmpty else { return }
        advanceLookupEpoch()
        defer { advanceLookupEpoch() }
        for day in targets { day.technicalStateVersion = Self.pendingTechnicalStateVersion }
        try RecalculationInvalidation.marketTechnical(writes: targets.map(\.dateTime), in: context)
        try saveTechnicalState()
        var completed = false
        defer { if !completed { for day in targets { day.technicalStateVersion = Self.pendingTechnicalStateVersion } } }

        let input = days.map { day in
            MarketReplayPoint(point: day.boundedRawPoint, usable: day.hasUsableRawValues,
                official: day.isOfficial, pending: pending.contains(day.dateTime))
        }
        let job = Task.detached(priority: .userInitiated) {
            try Self.marketReplayValues(input)
        }
        let values = try await withTaskCancellationHandler {
            try await job.value
        } onCancel: { job.cancel() }
        try Task.checkCancellation()
        // UI may navigate while the price lease is held; no other writer may
        // supersede the raw market sequence between calculation and commit.
        let current = try MarketDay.fetchAll(in: context)
        guard !context.hasChanges, current.count == input.count,
              zip(current, input).allSatisfy({ day, point in
                  day.boundedRawPoint == point.point && day.isOfficial == point.official
                    && day.hasUsableRawValues == point.usable
                    && (!point.pending || day.technicalStateVersion == Self.pendingTechnicalStateVersion)
              }) else { throw CocoaError(.userCancelled) }
        for (index, result) in values.enumerated() {
            if let result {
                let day = current[index]
                day.applyBoundedTechnicalValue(result)
                day.technicalStateVersion = Self.technicalStateVersion
                lastTechnicalWriteDates.append(day.dateTime)
            }
            if index % 48 == 47 { await Task.yield() }
        }
        try saveTechnicalState()
        completed = true
    }

    private struct MarketReplayPoint: Sendable {
        let point: BoundedMarketTechnicalContext.Point
        let usable: Bool
        let official: Bool
        let pending: Bool
    }

    private nonisolated static func marketReplayValues(_ inputs: [MarketReplayPoint],
                                                        checksCancellation: Bool = true) throws -> [BoundedMarketTechnicalContext.Value?] {
        var prior: [BoundedMarketTechnicalContext.Point] = []
        var values: [BoundedMarketTechnicalContext.Value?] = []
        values.reserveCapacity(inputs.count)
        for input in inputs {
            if checksCancellation { try Task.checkCancellation() }
            if input.pending && input.usable {
                var rolling = BoundedMarketTechnicalContext(priorPoints: prior)
                values.append(rolling.update(input.point))
            } else { values.append(nil) }
            if input.official && input.usable {
                prior.append(input.point)
                if prior.count > 249 { prior.removeFirst(prior.count - 249) }
            }
        }
        return values
    }

    struct InputPlan {
        let floorMonth: Date
        let cutoff: Date
        let targetMonth: Date
        let forwardMonths: Set<Date>
        let months: [Date]
        let requiresTechnicalRebuild: Bool
        let isInputComplete: Bool

        var hasWork: Bool { !months.isEmpty || requiresTechnicalRebuild }
    }

    /// Resolve the usable previous source date, not a replacement holiday
    /// calendar. A stale tail is usable only after this market source completed
    /// its requested segment after 15:35. Technical validity remains required;
    /// failures cannot borrow stock receipts or invent a market observation.
    func checkedPreviousMarketDate(stocks: [Stock], through day: Date,
                                   asOf now: Date, readSession: OfficialPriceReadSession) -> Date? {
        guard let floor = Self.requiredStartMonth(for: stocks),
              readSession.ledger.hasCheckedMarketSequence(floor: floor, through: day, asOf: now),
              let plan = inputPlan(stocks: stocks, through: day, readSession: readSession),
              plan.months.isEmpty,
              let days = try? readSession.marketDays(from: floor),
              let last = days.last(where: { $0.isOfficial && twDateTime.startOfDay($0.dateTime) <= day }),
              days.filter({ $0.isOfficial && $0.dateTime <= last.dateTime }).allSatisfy(\.hasCurrentTechnicalValues)
        else { return nil }
        return twDateTime.startOfDay(last.dateTime)
    }

    func inputPlan(stocks: [Stock], through completedTradingDay: Date?,
                   forwardStartMonth: Date? = nil,
                   readSession: OfficialPriceReadSession? = nil,
                   forceQuery: Bool = false) -> InputPlan? {
        guard let floorMonth = Self.requiredStartMonth(for: stocks),
              let completedTradingDay else {
            return nil
        }

        let cutoff = twDateTime.startOfDay(completedTradingDay)
        let targetMonth = twDateTime.startOfMonth(cutoff)
        let retryQuery = readSession?.ledger.marketQueryNeedsRetry(floor: floorMonth, segment: cutoff) == true
        if !forceQuery, !retryQuery, readSession?.ledger.marketProof(floor: floorMonth, cutoff: cutoff) != nil {
            return InputPlan(floorMonth: floorMonth, cutoff: cutoff, targetMonth: targetMonth,
                forwardMonths: [], months: [], requiresTechnicalRebuild: false, isInputComplete: true)
        }
        let days = (try? (readSession?.marketDays(from: floorMonth)
            ?? MarketDay.fetch(in: context, from: floorMonth))) ?? []

        func monthRange(from first: Date, through last: Date) -> [Date] {
            guard first <= last else { return [] }
            var months: [Date] = []
            var value = twDateTime.startOfMonth(first)
            while value <= last {
                months.append(value)
                let next = twDateTime.monthRange(containing: value).upperBound
                guard next > value else { break }
                value = next
            }
            return months
        }

        var requestMonths: [Date] = []
        let alreadyChecked = !forceQuery
            && readSession?.ledger.hasMarketQuery(floor: floorMonth, segment: cutoff) == true
        if let latest = days.last(where: \.isOfficial)?.dateTime {
            if !alreadyChecked && (forceQuery || retryQuery || twDateTime.startOfDay(latest) < cutoff) {
                requestMonths += monthRange(
                    from: forwardStartMonth ?? twDateTime.startOfMonth(latest),
                    through: targetMonth
                )
            }
        } else if !alreadyChecked {
            requestMonths += monthRange(from: forwardStartMonth ?? targetMonth, through: targetMonth)
        }

        let forwardMonths = Set(requestMonths)
        let earliestMonth = days.first.map { twDateTime.startOfMonth($0.dateTime) } ?? targetMonth
        if earliestMonth > floorMonth {
            let historyEnd = twDateTime.startOfMonth(twDateTime.addMonths(-1, to: earliestMonth))
            let allHistory = monthRange(from: floorMonth, through: historyEnd)
            requestMonths += allHistory.reversed()
        }

        var uniqueMonths: [Date] = []
        for month in requestMonths where !uniqueMonths.contains(month) {
            uniqueMonths.append(month)
        }

        let requiresRebuild = days.contains { !$0.hasCurrentTechnicalValues }
        if uniqueMonths.isEmpty, !requiresRebuild,
           let first = days.first(where: \.isOfficial)?.dateTime,
           let last = days.last(where: \.isOfficial)?.dateTime,
           twDateTime.startOfMonth(first) <= floorMonth, twDateTime.startOfDay(last) >= cutoff {
            readSession?.ledger.rememberMarket(floor: floorMonth, cutoff: cutoff, first: first, last: last)
        }
        return InputPlan(floorMonth: floorMonth, cutoff: cutoff, targetMonth: targetMonth,
                         forwardMonths: forwardMonths, months: uniqueMonths,
                         requiresTechnicalRebuild: requiresRebuild,
                         isInputComplete: days.first(where: \.isOfficial).map {
                             twDateTime.startOfMonth($0.dateTime) <= floorMonth
                         } == true && (days.last(where: \.isOfficial).map {
                             twDateTime.startOfDay($0.dateTime) >= cutoff
                         } == true || alreadyChecked))
    }

    func update(
        stocks: [Stock],
        through completedTradingDay: Date?,
        maximumHistoryMonths: Int = 6,
        forwardStartMonth: Date? = nil,
        readSession: OfficialPriceReadSession? = nil,
        forceQuery: Bool = false,
        checkedAt: Date = twDateTime.now(),
        protectBackgroundHistory: (() -> Bool)? = nil,
        onProgress: ((String) -> Void)? = nil
    ) async -> UpdateSummary {
        guard let plan = inputPlan(stocks: stocks, through: completedTradingDay,
                                   forwardStartMonth: forwardStartMonth, readSession: readSession,
                                   forceQuery: forceQuery) else { return UpdateSummary() }
        if !plan.hasWork, let proof = readSession?.ledger.marketProof(floor: plan.floorMonth, cutoff: plan.cutoff) {
            return UpdateSummary(isInputComplete: true, isReadyForSimulation: true,
                firstDate: proof.first, lastDate: proof.last)
        }
        var summary = UpdateSummary()
        if plan.months.contains(where: { $0 < plan.targetMonth }) || plan.months.count > 1,
           let protectBackgroundHistory, !protectBackgroundHistory() {
            summary.failedMonths = 1
            summary.reachedBatchLimit = true
            return summary
        }
        if !plan.forwardMonths.isEmpty {
            readSession?.ledger.beginMarketQuery(floor: plan.floorMonth, segment: plan.cutoff, at: checkedAt)
            try? readSession?.ledger.persist()
        }
        requestInterval = 1.5
        let floorMonth = plan.floorMonth
        let cutoff = plan.cutoff
        let targetMonth = plan.targetMonth
        let forwardMonths = plan.forwardMonths
        let uniqueMonths = plan.months
        var completedForwardMonths: Set<Date> = []
        let batchMonths = Array(uniqueMonths.prefix(maximumHistoryMonths))
        summary.reachedBatchLimit = uniqueMonths.count > batchMonths.count
        for (index, month) in batchMonths.enumerated() {
            if Task.isCancelled { break }
            let monthText = twDateTime.stringFromDate(month, format: "yyyy/MM")
            onProgress?("大盤 補齊歷史指數 \(monthText)"
                + OperationProgress.monthDetail(position: index + 1, total: batchMonths.count))
            summary.requestedMonths += 1
            do {
                let records = try await requestMonthWithLimitedRetry(month, cutoff: cutoff)
                try Task.checkCancellation()
                summary.insertedOrUpdatedDays += try applyOfficialRecords(records, readSession: readSession)
                if forwardMonths.contains(month) {
                    completedForwardMonths.insert(month)
                    summary.nextForwardMonth = twDateTime.monthRange(containing: month).upperBound
                }
            } catch {
                summary.failedMonths += 1
                simLog.addLog("大盤 \(monthText) 更新失敗：\(error)")
                // Forward months are requested oldest-to-newest and history months
                // newest-to-oldest. Stop at the first failed month so the stored
                // interval stays contiguous and the same boundary is retried next time.
                break
            }
            // Keep the same spacing before the next source or a continued batch.
            try? await Task.sleep(for: .seconds(requestInterval))
        }

        summary.remainingRecentMonths = forwardMonths.subtracting(completedForwardMonths).count
        readSession?.refreshChanges()
        if !Task.isCancelled, !forwardMonths.isEmpty, summary.remainingRecentMonths == 0 {
            readSession?.ledger.rememberMarketQuery(floor: floorMonth, segment: cutoff, checkedAt: checkedAt)
            do { try readSession?.ledger.persist() }
            catch { simLog.addLog("大盤查詢完成紀錄未保存：\(error)") }
        } else if !forwardMonths.isEmpty {
            // Successful earlier writes can invalidate the initial marker;
            // they must not erase a later failure or unfinished batch.
            readSession?.ledger.beginMarketQuery(floor: floorMonth, segment: cutoff, at: checkedAt)
            try? readSession?.ledger.persist()
        }
        summary.segmentChecked = readSession?.ledger.hasMarketQuery(floor: floorMonth, segment: cutoff) == true
        let days = (try? (readSession?.marketDays(from: floorMonth)
            ?? MarketDay.fetch(in: context, from: floorMonth))) ?? []
        summary.firstDate = days.first(where: \.isOfficial)?.dateTime
        summary.lastDate = days.last(where: \.isOfficial)?.dateTime
        if let first = summary.firstDate {
            let firstMonth = twDateTime.startOfMonth(first)
            summary.remainingHistoryMonths = max(
                0,
                twDateTime.calendar.dateComponents([.month], from: floorMonth, to: firstMonth).month ?? 0
            )
        } else {
            summary.remainingHistoryMonths = max(
                0,
                (twDateTime.calendar.dateComponents([.month], from: floorMonth, to: targetMonth).month ?? 0) + 1
            )
        }
        summary.isInputComplete = summary.remainingHistoryMonths == 0
            && summary.remainingRecentMonths == 0
            && summary.failedMonths == 0
            && summary.lastDate != nil
            && (summary.lastDate.map { twDateTime.startOfDay($0) >= cutoff } == true || summary.segmentChecked)
        summary.requiresTechnicalRebuild = days.contains {
            !$0.hasCurrentTechnicalValues
        }
        summary.isReadyForSimulation = summary.isInputComplete
            && !summary.requiresTechnicalRebuild
        return summary
    }

    private func requestMonthWithLimitedRetry(_ month: Date, cutoff: Date) async throws -> [Record] {
        let ymd = twDateTime.stringFromDate(month, format: "yyyyMMdd")
        guard let url = URL(
            string: "https://www.twse.com.tw/indicesReport/MI_5MINS_HIST?response=json&date=\(ymd)"
        ) else {
            throw DataError.invalidResponse("URL 無效")
        }
        var lastError: Error?
        for attempt in 0...retryDelays.count {
            if attempt > 0 {
                try await Task.sleep(for: .seconds(retryDelays[attempt - 1]))
            }
            do {
                var request = URLRequest(url: url, timeoutInterval: 30)
                request.setValue("application/json", forHTTPHeaderField: "Accept")
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode) else {
                    throw DataError.invalidResponse("HTTP 回應無效")
                }
                return try Self.parseMonth(data, expectedMonth: month, cutoff: cutoff)
            } catch {
                requestInterval = max(requestInterval, 5)
                lastError = error
            }
        }
        throw lastError ?? DataError.invalidResponse("未知錯誤")
    }

    func applyOfficialRecords(_ records: [Record],
                              readSession: OfficialPriceReadSession? = nil) throws -> Int {
        guard !records.isEmpty else { return 0 }
        guard records.allSatisfy({ record in
            [record.open, record.high, record.low, record.close].allSatisfy { $0.isFinite && $0 > 0 }
                && record.high >= max(record.open, record.close) && record.low <= min(record.open, record.close)
        }) else { throw DataError.invalidResponse("正式大盤原始值無效") }
        let existing = try readSession?.marketDays() ?? MarketDay.fetchAll(in: context)
        var byDate = Dictionary(uniqueKeysWithValues: existing.map {
            (twDateTime.startOfDay($0.dateTime), $0)
        })
        var changed = 0
        var changedDays: [Date] = []
        for record in records {
            let key = twDateTime.startOfDay(record.date)
            let day = byDate[key] ?? MarketDay(
                dateTime: record.date,
                indexOpen: record.open,
                indexHigh: record.high,
                indexLow: record.low,
                indexClose: record.close
            )
            if byDate[key] == nil {
                context.insert(day)
                byDate[key] = day
                changed += 1
                changedDays.append(key)
            } else if day.indexOpen != record.open
                || day.indexHigh != record.high
                || day.indexLow != record.low
                || day.indexClose != record.close
                || day.dataSource != "TWSE-MI_5MINS_HIST" {
                day.indexOpen = record.open
                day.indexHigh = record.high
                day.indexLow = record.low
                day.indexClose = record.close
                day.dataSource = "TWSE-MI_5MINS_HIST"
                day.quoteTime = nil
                day.technicalStateVersion = 0
                changed += 1
                changedDays.append(key)
            }
        }
        if !changedDays.isEmpty {
            advanceLookupEpoch()
            readSession?.invalidateMarket()
            let all = byDate.values.sorted { $0.dateTime < $1.dateTime }
            let affected = pendingTechnicalDates(in: all, changedDates: changedDays)
            for day in all where affected.contains(day.dateTime) { day.technicalStateVersion = Self.pendingTechnicalStateVersion }
            try RecalculationInvalidation.marketTechnical(writes: Array(affected), in: context)
        }
        try saveTechnicalState()
        return changed
    }
}
