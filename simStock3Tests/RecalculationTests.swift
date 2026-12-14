import SwiftData
import XCTest
@testable import simStock3

@MainActor
final class RecalculationTests: XCTestCase {
    private struct Fixture {
        let container: ModelContainer
        let context: ModelContext
        let stock: Stock
        let technical: Technical
    }

    private struct ResultSnapshot {
        let technical: [Double]
        let simulation: [Double]
        let strings: [String]
        let tUpdated: Bool
        let warning: Data?
    }

    private struct PricePathSnapshot: Equatable {
        let phaseRaw: Int
        let barrier: Double?
        let anchorClose: Double?
        let extremeClose: Double?
        let daysSinceExtreme: Int
    }

    private struct OrdinaryTechnicalSnapshot: Equatable {
        let values: [Double]
        let tUpdated: Bool
    }

    private let ordinaryTechnicalFields: [ReferenceWritableKeyPath<Trade, Double>] = [
        \.tHighDiff, \.tHighDiff125, \.tHighDiff250,
        \.tHighDiffZ125, \.tHighDiffZ250, \.tHighMax9,
        \.tLowDiff, \.tLowDiff125, \.tLowDiff250,
        \.tLowDiffZ125, \.tLowDiffZ250, \.tLowMin9,
        \.tMa20, \.tMa20Days, \.tMa20Diff,
        \.tMa20DiffMax9, \.tMa20DiffMin9, \.tMa20DiffZ125, \.tMa20DiffZ250,
        \.tMa60, \.tMa60Days, \.tMa60Diff,
        \.tMa60DiffMax9, \.tMa60DiffMin9, \.tMa60DiffZ125, \.tMa60DiffZ250,
        \.tZ125, \.tZ250,
        \.tKdK, \.tKdKMax9, \.tKdKMin9, \.tKdKZ125, \.tKdKZ250,
        \.tKdD, \.tKdDZ125, \.tKdDZ250,
        \.tKdJ, \.tKdJZ125, \.tKdJZ250,
        \.tOsc, \.tOscEma12, \.tOscEma26, \.tOscMacd9,
        \.tOscMax9, \.tOscMin9, \.tOscZ125, \.tOscZ250,
        \.vMa20, \.vMa20Days, \.vMa20Diff,
        \.vMa20DiffMax9, \.vMa20DiffMin9, \.vMa20DiffZ125, \.vMa20DiffZ250,
        \.vMa60, \.vMa60Days, \.vMa60Diff,
        \.vMa60DiffMax9, \.vMa60DiffMin9, \.vMa60DiffZ125, \.vMa60DiffZ250,
        \.vMax9, \.vMin9, \.vZ125, \.vZ250
    ]

    private let calendar = twDateTime.calendar

    private func date(_ offset: Int) -> Date {
        let origin = calendar.date(
            from: DateComponents(year: 2024, month: 1, day: 1, hour: 13, minute: 30)
        )!
        let yearLater = calendar.date(byAdding: .year, value: 1, to: origin)!
        let yearDays = calendar.dateComponents([.day], from: origin, to: yearLater).day!
        // 260 observations span one actual calendar year; subsequent rows are
        // daily so append/partial-replay assertions keep their existing indices.
        let days = offset < 260
            ? Int(floor(Double(offset * yearDays) / 260))
            : yearDays + offset - 260
        return calendar.date(byAdding: .day, value: days, to: origin)!
    }

    private func makeFixture(count: Int = 320, simulationStartIndex: Int = 260,
                             firstIndex: Int = 0, storeURL: URL? = nil,
                             includeMarket: Bool? = nil,
                             preparationDates: [Date] = []) throws -> Fixture {
        let schema = Schema([Stock.self, Trade.self, MarketDay.self])
        let configuration = storeURL.map { ModelConfiguration(schema: schema, url: $0) }
            ?? ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let dates = (firstIndex..<count).map(date)
        let hasSimulationDates = CalculationWindow(configuredStart: date(simulationStartIndex),
            prices: dates.map { (date: $0, close: 100.0) }).hasSimulationDates
        if includeMarket ?? hasSimulationDates {
            try RecalculationMarketFixture.seed(dates: preparationDates + dates, in: context)
        }
        let stock = Stock(
            sId: "TEST",
            sName: "測試股",
            group: "測試",
            dateFirst: date(0),
            dateStart: date(simulationStartIndex),
            simInvestAuto: 2,
            simMoneyBase: 100
        )
        context.insert(stock)
        insertPreparationRows(on: preparationDates, for: stock, in: context)
        for index in firstIndex..<count {
            insertTrade(index: index, into: context, stock: stock)
        }
        try context.save()
        return Fixture(container: container, context: context, stock: stock,
                       technical: Technical(modelContext: context))
    }

    /// Raw preparation establishes the real one-year window. Pure rolling-state
    /// tests can still construct their own explicit accounting checkpoints.
    private func makePreparedFixture(count: Int, simulationStartIndex: Int = 0) throws -> Fixture {
        try makeFixture(count: count, simulationStartIndex: simulationStartIndex,
                        includeMarket: true,
                        preparationDates: preparationDates(configuredStart: date(simulationStartIndex)))
    }

    /// S-only replay must start from genuinely completed T/S, not default-zero
    /// version flags. Strategy tests replace only their stated scenario inputs
    /// after this normal pipeline has established the shared dependencies.
    private func makeReplayReadyFixture(count: Int, simulationStartIndex: Int = 0) throws -> Fixture {
        let fixture = try makePreparedFixture(count: count, simulationStartIndex: simulationStartIndex)
        let trace = try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())
        let rows = try Trade.fetchCalculationWindow(in: fixture.context, for: fixture.stock)
        XCTAssertEqual(trace.technicalDates, rows.map(\.dateTime))
        XCTAssertEqual(trace.simulationDates, rows.filter { !$0.isBeforeSimulationStart }.map(\.dateTime))
        XCTAssertNil(trace.simulationDependencyIssue)
        XCTAssertNil(fixture.stock.technicalDirtyFrom)
        XCTAssertNil(fixture.stock.simulationDirtyFrom)
        XCTAssertEqual("T\(fixture.stock.technicalStateVersion)", Technical.technicalRuleVersion)
        XCTAssertEqual("S\(fixture.stock.simulationStateVersion)", Technical.simulationRuleVersion)
        return fixture
    }

    private func preparationDates(configuredStart: Date) -> [Date] {
        let first = twDateTime.startOfDay(calendar.date(byAdding: .year, value: -1, to: configuredStart)!)
        let days = calendar.dateComponents([.day], from: first,
                                           to: twDateTime.startOfDay(date(0))).day!
        return (0..<260).map {
            twDateTime.time1330(calendar.date(byAdding: .day, value: $0 * days / 260, to: first)!)
        }
    }

    private func insertPreparationRows(on dates: [Date], for stock: Stock, in context: ModelContext) {
        for day in dates {
            let trade = Trade(stock: stock, dateTime: twDateTime.time1330(day))
            trade.priceOpen = 70
            trade.priceHigh = 71
            trade.priceLow = 69
            trade.priceClose = 70
            trade.volumeClose = 800
            context.insert(trade)
        }
    }

    private func insertPreparationHistory(for stock: Stock, in context: ModelContext) throws {
        // Callers adding another stock already share the first fixture's market
        // preparation. Do not run a saving market writer inside a raw batch.
        insertPreparationRows(on: preparationDates(configuredStart: stock.dateStart), for: stock, in: context)
        try context.save()
    }

    /// Return the scenario rows, excluding the raw preparation prefix used only
    /// by prepared fixtures. Production replay still receives that full prefix.
    private func fixtureRows(in context: ModelContext, for stock: Stock,
                             ascending: Bool = false) throws -> [Trade] {
        try Trade.fetch(in: context, for: stock, start: date(0), ascending: ascending)
    }

    @discardableResult
    private func insertTrade(index: Int, into context: ModelContext, stock: Stock) -> Trade {
        let wave = Double((index * 17) % 23) / 10
        let close = 70 + Double(index) * 0.08 + wave
        let trade = Trade(stock: stock, dateTime: twDateTime.time1330(date(index)))
        trade.priceOpen = close - 0.4
        trade.priceHigh = close + 1.1
        trade.priceLow = close - 1.3
        trade.priceClose = close
        trade.volumeClose = 800 + Double((index * 37) % 500)
        context.insert(trade)
        return trade
    }

    private func fullPlan() -> RecalculationPlan {
        RecalculationPlan(
            technical: .all,
            simulation: .all,
            resetDerivedSimulationState: true
        )
    }

    func testSameDayMarketTickReplaysUnchangedStockPriceAndMatchesFullReplay() async throws {
        let fixture = try makeFixture()
        let control = try makeFixture()
        let today = date(319)
        let priorLookup = try MarketPricePathLookup(modelContext: fixture.context)
        let market = MarketDataStore(modelContext: control.context)
        _ = try market.applyOfficialRecords([.init(date: today,
            open: 15_000, high: 15_020, low: 14_980, close: 15_000)])
        try market.rebuildPricePath()
        let lookup = try MarketPricePathLookup(modelContext: control.context)
        _ = try Technical(modelContext: fixture.context, marketPricePathLookup: priorLookup)
            .recalculate(stock: fixture.stock, plan: fullPlan())
        let last = try XCTUnwrap(Trade.last(in: fixture.context, for: fixture.stock))
        let unchangedPrice = last.priceClose
        let actual = Technical(modelContext: fixture.context, marketPricePathLookup: lookup)
        // The injected lookup represents a market write, whose shared writer
        // normally persists this invalidation in the same transaction.
        RecalculationInvalidation.simulation(fixture.stock, from: today)
        actual.refreshSameDayMarketSimulation(for: fixture.stock, asOf: today)
        XCTAssertTrue(actual.lastRecalculationTrace.technicalDates.isEmpty)
        XCTAssertEqual(actual.lastRecalculationTrace.simulationDates, [last.dateTime])
        XCTAssertEqual(last.priceClose, unchangedPrice)
        _ = try Technical(modelContext: control.context, marketPricePathLookup: lookup)
            .recalculate(stock: control.stock, plan: fullPlan())
        assertEqual(snapshot(last), snapshot(try XCTUnwrap(Trade.last(in: control.context, for: control.stock))))
        actual.refreshSameDayMarketSimulation(for: fixture.stock, asOf: today)
        XCTAssertTrue(actual.lastRecalculationTrace.technicalDates.isEmpty)
        XCTAssertTrue(actual.lastRecalculationTrace.simulationDates.isEmpty)
        // A quote for another calendar day must never be repriced with today's market.
        let before = snapshot(last)
        actual.refreshSameDayMarketSimulation(for: fixture.stock, asOf: date(320))
        assertEqual(snapshot(last), before)
    }

    func testDeferredOfficialInputChangesKeepEarliestDirtyBoundary() async throws {
        let fixture = try makeFixture()
        let earlier = date(40)
        let later = date(280)

        try fixture.technical.persistDirtyState(
            for: fixture.stock,
            plan: RecalculationPlan(
                technical: .from(earlier),
                simulation: .from(earlier)
            )
        )
        try fixture.technical.persistDirtyState(
            for: fixture.stock,
            plan: RecalculationPlan(
                technical: .from(later),
                simulation: .from(later)
            )
        )

        XCTAssertEqual(fixture.stock.technicalDirtyFrom, earlier)
        XCTAssertEqual(fixture.stock.simulationDirtyFrom, earlier)

        try fixture.technical.persistDirtyState(for: fixture.stock, plan: .none)
        XCTAssertEqual(fixture.stock.technicalDirtyFrom, earlier)
        XCTAssertEqual(fixture.stock.simulationDirtyFrom, earlier)
    }

    private func prepareHeldPosition(
        in fixture: Fixture,
        unitCost: Double
    ) throws -> [Trade] {
        let trades = try fixtureRows(
            in: fixture.context,
            for: fixture.stock,
            ascending: true
        )
        let previous = trades[0]
        // The scenario supplies one explicit accounting checkpoint after the
        // ordinary replay established valid technical and market dependencies.
        previous.setDefaultValues()
        previous.simRule = "H"
        previous.simRuleBuy = "H"
        previous.simQtyInventory = 1
        previous.simAmtCost = unitCost * 1_000
        previous.simUnitCost = unitCost
        previous.simAmtBalance = fixture.stock.moneyBase - previous.simAmtCost
        previous.simInvestTimes = 1
        previous.simDays = 10
        previous.rollDays = 10
        previous.rollRounds = 1
        previous.rollAmtCost = previous.simAmtCost
        return trades
    }

    private func prepareNormalBuy(in fixture: Fixture) throws -> [Trade] {
        let trades = try fixtureRows(
            in: fixture.context,
            for: fixture.stock,
            ascending: true
        )
        let previous = trades[0]
        let trade = trades[1]
        previous.setDefaultValues()
        previous.simRule = "_"
        previous.simQtyInventory = 0
        previous.simQtySell = 0
        previous.simInvestTimes = 0
        trade.tMa60DiffZ125 = 1
        trade.tMa20Diff = 2
        trade.tMa60Diff = 0.5
        trade.tMa20Days = 1
        trade.tMa20DiffMin9 = -10
        trade.tMa60DiffMin9 = -10
        trade.tKdKMin9 = -10
        trade.tOscMin9 = -10
        return trades
    }

    private func assertCompletedSimulationOnly(
        _ trace: RecalculationTrace, fixture: Fixture, dates: [Date],
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertTrue(trace.technicalDates.isEmpty, file: file, line: line)
        XCTAssertEqual(trace.simulationDates, dates, file: file, line: line)
        XCTAssertNil(trace.simulationDependencyIssue, file: file, line: line)
        XCTAssertNil(fixture.stock.technicalDirtyFrom, file: file, line: line)
        XCTAssertNil(fixture.stock.simulationDirtyFrom, file: file, line: line)
        XCTAssertEqual("T\(fixture.stock.technicalStateVersion)", Technical.technicalRuleVersion,
                       file: file, line: line)
        XCTAssertEqual("S\(fixture.stock.simulationStateVersion)", Technical.simulationRuleVersion,
                       file: file, line: line)
    }

    private func snapshot(_ trade: Trade) -> ResultSnapshot {
        ResultSnapshot(
            technical: [
                trade.tHighDiff, trade.tHighDiff125, trade.tHighDiff250,
                trade.tHighDiffZ125, trade.tHighDiffZ250, trade.tHighMax9,
                trade.tLowDiff, trade.tLowDiff125, trade.tLowDiff250,
                trade.tLowDiffZ125, trade.tLowDiffZ250, trade.tLowMin9,
                trade.tMa20, trade.tMa20Days, trade.tMa20Diff,
                trade.tMa20DiffMax9, trade.tMa20DiffMin9,
                trade.tMa20DiffZ125, trade.tMa20DiffZ250,
                trade.tMa60, trade.tMa60Days, trade.tMa60Diff,
                trade.tMa60DiffMax9, trade.tMa60DiffMin9,
                trade.tMa60DiffZ125, trade.tMa60DiffZ250,
                trade.tZ125, trade.tZ250,
                trade.tKdK, trade.tKdKMax9, trade.tKdKMin9,
                trade.tKdKZ125, trade.tKdKZ250,
                trade.tKdD, trade.tKdDZ125, trade.tKdDZ250,
                trade.tKdJ, trade.tKdJZ125, trade.tKdJZ250,
                trade.tOsc, trade.tOscEma12, trade.tOscEma26,
                trade.tOscMacd9, trade.tOscMax9, trade.tOscMin9,
                trade.tOscZ125, trade.tOscZ250,
                trade.vMa20, trade.vMa20Days, trade.vMa20Diff,
                trade.vMa20DiffMax9, trade.vMa20DiffMin9,
                trade.vMa20DiffZ125, trade.vMa20DiffZ250,
                trade.vMa60, trade.vMa60Days, trade.vMa60Diff,
                trade.vMa60DiffMax9, trade.vMa60DiffMin9,
                trade.vMa60DiffZ125, trade.vMa60DiffZ250,
                trade.vMax9, trade.vMin9, trade.vZ125, trade.vZ250,
                Double(trade.tPricePathPhaseRaw),
                trade.tPricePathBarrier ?? -1,
                trade.tPricePathAnchorClose ?? -1,
                trade.tPricePathExtremeClose ?? -1,
                Double(trade.tPricePathDaysSinceExtreme)
            ],
            simulation: [
                trade.rollAmtCost, trade.rollAmtProfit, trade.rollAmtRoi,
                trade.rollDays, trade.rollRounds,
                trade.simAmtBalance, trade.simAmtCost, trade.simAmtProfit,
                trade.simAmtRoi, trade.simDays, trade.simInvestAdded,
                trade.simInvestByUser, trade.simInvestTimes,
                trade.simQtyBuy, trade.simQtyInventory, trade.simQtySell,
                trade.simUnitCost, trade.simUnitRoi,
                trade.simInvestExceedCumulative,
                trade.simMoneyLackedCumulative ? 1 : 0
            ],
            strings: [trade.simReversed, trade.simRule, trade.simRuleBuy, trade.simRuleInvest],
            tUpdated: trade.tUpdated,
            warning: trade.simAnnualWarningData
        )
    }

    private func pricePathSnapshot(_ trade: Trade) -> PricePathSnapshot {
        PricePathSnapshot(
            phaseRaw: trade.tPricePathPhaseRaw,
            barrier: trade.tPricePathBarrier,
            anchorClose: trade.tPricePathAnchorClose,
            extremeClose: trade.tPricePathExtremeClose,
            daysSinceExtreme: trade.tPricePathDaysSinceExtreme
        )
    }

    private func ordinarySnapshot(_ trade: Trade) -> OrdinaryTechnicalSnapshot {
        OrdinaryTechnicalSnapshot(values: ordinaryTechnicalFields.map { trade[keyPath: $0] },
                                  tUpdated: trade.tUpdated)
    }

    private func assertPreservedCore(_ trade: Trade, _ before: OrdinaryTechnicalSnapshot,
                                     file: StaticString = #filePath, line: UInt = #line) {
        let derivatives = Set(OrdinaryTechnicalStatistic.derivedFields.map { $0.definition.output })
        for (field, value) in zip(ordinaryTechnicalFields, before.values) where !derivatives.contains(field) {
            XCTAssertEqual(trade[keyPath: field], value, "Mature core was rewritten: \(field)", file: file, line: line)
        }
        XCTAssertEqual(trade.tUpdated, before.tUpdated, file: file, line: line)
    }

    /// Reference statistics over the composed saved core values. It does not
    /// call the production statistic writer or the dependency planner.
    private func refreshReferenceStatistics(_ rows: [Trade]) {
        for index in rows.indices where index > 0 {
            for field in OrdinaryTechnicalStatistic.derivedFields {
                let d = field.definition
                let indices = d.volume ? Array((0...index).reversed().filter {
                    OrdinaryTechnicalPreservation.eligibleVolume(rows[$0]) }.prefix(d.count))
                    : Array(max(0, index - d.count + 1)...index)
                if d.volume && indices.first != index {
                    rows[index][keyPath: d.output] = rows[index - 1][keyPath: d.output]
                    continue
                }
                let input = indices.map { rows[$0][keyPath: d.input] }
                guard !input.isEmpty else { continue }
                switch d.operation {
                case .maximum: rows[index][keyPath: d.output] = input.max()!
                case .minimum: rows[index][keyPath: d.output] = input.min()!
                case .z:
                    let mean = input.reduce(0, +) / Double(input.count)
                    let sd = sqrt(input.reduce(0) { $0 + pow($1 - mean, 2) } / Double(input.count))
                    rows[index][keyPath: d.output] = sd == 0 ? 0 : (rows[index][keyPath: d.input] - mean) / sd
                }
            }
        }
    }

    /// The ordinary oracle uses the existing formulas in an unconditional cold
    /// replay, then restores the independently captured mature tail. It never
    /// asks the incremental planner to choose its own expected stop boundary.
    /// The price-path oracle bypasses BoundedPricePathContext and replays the
    /// original state machine over each target's raw suffix of at most 250.
    /// Only after composing those T inputs does the oracle replay all S.
    private func replayMaturePreservingOracle(
        _ fixture: Fixture, ordinaryPrefixCount: Int
    ) throws -> RecalculationTrace {
        let trades = try Trade.fetchCalculationWindow(in: fixture.context, for: fixture.stock)
        let retained = Dictionary(uniqueKeysWithValues: trades.dropFirst(ordinaryPrefixCount).map {
            ($0.dateTime, ordinarySnapshot($0))
        })
        _ = try fixture.technical.recalculate(stock: fixture.stock, plan: RecalculationPlan(
            technical: .all, simulation: .none, deferSimulation: true))
        XCTAssertNil(fixture.stock.technicalDirtyFrom, "The oracle's cold T replay must finish before composing S inputs")
        XCTAssertNil(fixture.stock.technicalPendingWork)
        for trade in trades {
            if let original = retained[trade.dateTime] {
                for (field, value) in zip(ordinaryTechnicalFields, original.values) {
                    trade[keyPath: field] = value
                }
                trade.tUpdated = original.tUpdated
            }
        }
        refreshReferenceStatistics(trades)
        for index in trades.indices {
            var path = PricePathRollingContext()
            var state: PricePathStoredState?
            for row in trades[max(0, index - 249)...index] {
                state = path.update(date: row.dateTime, close: row.priceClose)
            }
            trades[index].applyPricePathState(state)
        }
        let trace = try fixture.technical.recalculate(stock: fixture.stock, plan: RecalculationPlan(
            technical: .none, simulation: .all, resetDerivedSimulationState: true))
        XCTAssertTrue(trace.technicalDates.isEmpty, "The oracle's S pass must preserve the composed T inputs")
        return trace
    }

    private func assertEqual(
        _ lhs: ResultSnapshot,
        _ rhs: ResultSnapshot,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(lhs.technical.count, rhs.technical.count, file: file, line: line)
        for (left, right) in zip(lhs.technical, rhs.technical) {
            XCTAssertEqual(left, right, accuracy: 0.000_000_1, file: file, line: line)
        }
        for (left, right) in zip(lhs.simulation, rhs.simulation) {
            XCTAssertEqual(left, right, accuracy: 0.000_000_1, file: file, line: line)
        }
        XCTAssertEqual(lhs.strings, rhs.strings, file: file, line: line)
        XCTAssertEqual(lhs.tUpdated, rhs.tUpdated, file: file, line: line)
        XCTAssertEqual(lhs.warning, rhs.warning, file: file, line: line)
    }

    func testStrategyFitEMAUsesTwentyAndOneHundredTwentyFiveDayRates() {
        var state = InternalBacktestDecisionRecorder.StrategyFitEMA()
        XCTAssertFalse(state.isValid)
        XCTAssertNil(state.fitTrend)

        state.update(fitLevel: 10, roi: 4, days: 30)
        XCTAssertEqual(state.observationCount, 1)
        XCTAssertEqual(state.fitFast, 10)
        XCTAssertEqual(state.fitSlow, 10)
        XCTAssertEqual(state.fitTrend, 0)
        XCTAssertTrue(state.isValid)

        state.update(fitLevel: 20, roi: 14, days: 40)
        XCTAssertEqual(state.observationCount, 2)
        XCTAssertEqual(state.fitFast!, 10 + 20.0 / 21.0, accuracy: 0.000_000_1)
        XCTAssertEqual(state.fitSlow!, 10 + 20.0 / 126.0, accuracy: 0.000_000_1)
        XCTAssertEqual(
            state.fitTrend!,
            (10 + 20.0 / 21.0) - (10 + 20.0 / 126.0),
            accuracy: 0.000_000_1
        )

        state.update(fitLevel: .infinity, roi: 0, days: 0)
        XCTAssertEqual(state.observationCount, 2)
    }

    func testStrategyFitRecorderDoesNotChangeSimulationOutputs() async throws {
        let control = try makeFixture()
        let recorded = try makeFixture()
        try control.technical.recalculate(stock: control.stock, plan: fullPlan())

        InternalBacktestDecisionRecorder.begin(.init(
            sampleID: "TEST",
            inputSnapshotID: "TEST",
            decisionBaseID: "TEST-v6",
            dataRuleVersion: "T2/S19",
            ruleVersion: "S17",
            ruleCommit: "test",
            through: "2025/12/31",
            moneyBaseWan: 100,
            automaticInvestments: 2
        ))
        defer { InternalBacktestDecisionRecorder.reset() }
        InternalBacktestDecisionRecorder.beginWindow(end: date(319))
        try recorded.technical.recalculate(stock: recorded.stock, plan: fullPlan())

        let controlTrades = try fixtureRows(
            in: control.context,
            for: control.stock,
            ascending: true
        )
        let recordedTrades = try fixtureRows(
            in: recorded.context,
            for: recorded.stock,
            ascending: true
        )
        XCTAssertEqual(controlTrades.count, recordedTrades.count)
        for (lhs, rhs) in zip(controlTrades, recordedTrades) {
            assertEqual(snapshot(lhs), snapshot(rhs))
        }
        XCTAssertFalse(InternalBacktestDecisionRecorder.events.isEmpty)
        let gradeEvents = InternalBacktestDecisionRecorder.events.filter {
            $0.pending.phase == .grade
        }
        XCTAssertFalse(gradeEvents.isEmpty)
        XCTAssertTrue(gradeEvents.allSatisfy { $0.pending.strategyFitObservation != nil })
        let gradeEventsByDate = Dictionary(uniqueKeysWithValues: gradeEvents.map {
            ($0.pending.date, $0)
        })
        var expectedPriorObservationCount = 0
        for trade in recordedTrades where !trade.isBeforeSimulationStart {
            let dateText = twDateTime.stringFromDate(trade.dateTime)
            let observation = try XCTUnwrap(
                gradeEventsByDate[dateText]?.pending.strategyFitObservation,
                "Missing Grade strategy-fit observation for \(dateText)"
            )
            XCTAssertEqual(observation.fitObservationCount, expectedPriorObservationCount)
            if trade.days > 0 {
                expectedPriorObservationCount += 1
            }
        }

        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: output) }
        try InternalBacktestDecisionRecorder.write(to: output, outcomes: [])
        let manifestData = try Data(contentsOf: output.appendingPathComponent("manifest.json"))
        let manifest = try XCTUnwrap(
            JSONSerialization.jsonObject(with: manifestData) as? [String: Any]
        )
        XCTAssertEqual((manifest["formatVersion"] as? NSNumber)?.intValue, 6)
        XCTAssertEqual(
            (manifest["marketTechnicalVersion"] as? NSNumber)?.intValue,
            MarketDataStore.technicalStateVersion
        )
        XCTAssertEqual(
            (manifest["strategyFitObservationCount"] as? NSNumber)?.intValue,
            gradeEvents.count
        )
        XCTAssertEqual(
            (manifest["strategyFitObservationLinkCount"] as? NSNumber)?.intValue,
            InternalBacktestDecisionRecorder.events.count
        )
    }

    func testEnsureStockUsesRequestedAutomaticInvestmentDefault() throws {
        let schema = Schema([Stock.self, Trade.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let context = ModelContext(container)

        let stock = try Stock.ensureStock(
            in: context,
            sId: "NEW",
            sName: "新股",
            group: "測試",
            dateFirst: date(0),
            dateStart: date(10),
            simMoneyBase: 70,
            simInvestAuto: 2
        )

        XCTAssertEqual(stock.simInvestAuto, 2)
    }

    func testPlannerClassifiesNoOpAppendBackfillAndCorrection() {
        let first = date(10)
        let last = date(20)

        XCTAssertEqual(
            TradeChangeSet(previousFirstDate: first, previousLastDate: last)
                .plan(simulationStart: date(15), firstStableTechnicalDate: date(12)),
            .none
        )
        XCTAssertEqual(
            TradeChangeSet(previousFirstDate: first, previousLastDate: last, insertedDates: [date(21)])
                .plan(simulationStart: date(15), firstStableTechnicalDate: date(12)),
            RecalculationPlan(technical: .from(date(21)), simulation: .from(date(21)))
        )
        XCTAssertEqual(
            TradeChangeSet(previousFirstDate: first, previousLastDate: last, insertedDates: [date(9)])
                .plan(simulationStart: date(15), firstStableTechnicalDate: date(12)),
            RecalculationPlan(technical: .backfill(from: date(9)), simulation: .none)
        )
        XCTAssertEqual(
            TradeChangeSet(previousFirstDate: first, previousLastDate: last, modifiedDates: [date(18)])
                .plan(simulationStart: date(15), firstStableTechnicalDate: date(12)),
            RecalculationPlan(
                technical: .from(date(18)),
                simulation: .from(date(18))
            )
        )
    }

    func testFullPassSets250DayStabilityBoundary() async throws {
        let fixture = try makeFixture()
        let trace = try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())
        let trades = try fixtureRows(in: fixture.context, for: fixture.stock, ascending: true)

        XCTAssertEqual(trace.technicalDates.count, 320)
        XCTAssertEqual(trace.simulationDates, (260..<320).map(date))
        XCTAssertTrue(trades.prefix(249).allSatisfy { !$0.tUpdated })
        XCTAssertTrue(trades.dropFirst(249).allSatisfy(\.tUpdated))
        XCTAssertTrue(trades.prefix(40).allSatisfy {
            $0.pricePathPhase == .unavailable && $0.storedPricePathState == nil
        })
        XCTAssertTrue(trades.dropFirst(40).allSatisfy {
            $0.pricePathPhase != .unavailable && $0.storedPricePathState != nil
        })

        let priceWindow = trades.suffix(125).map(\.priceClose)
        let priceAverage = priceWindow.reduce(0, +) / Double(priceWindow.count)
        let priceVariance = priceWindow.reduce(0) {
            $0 + pow($1 - priceAverage, 2)
        } / Double(priceWindow.count)
        let expectedPriceZ = (trades.last!.priceClose - priceAverage) / sqrt(priceVariance)
        XCTAssertEqual(trades.last!.tZ125, expectedPriceZ, accuracy: 0.000_000_1)
    }

    func testNewTradeImmediatelyMarksPreparationPeriod() async throws {
        let fixture = try makeFixture(count: 3, simulationStartIndex: 2)
        let trades = try fixtureRows(
            in: fixture.context,
            for: fixture.stock,
            ascending: true
        )

        XCTAssertEqual(trades[0].simRule, "_")
        XCTAssertEqual(trades[1].simRule, "_")
        XCTAssertEqual(trades[2].simRule, "")
    }

    func testVolumeStatisticsIncludeCurrentTWSETradeAndSkipYahooRows() async throws {
        let fixture = try makeFixture(count: 25, simulationStartIndex: 20)
        let trades = try fixtureRows(in: fixture.context, for: fixture.stock, ascending: true)
        for index in trades.indices {
            trades[index].volumeClose = 100 + Double(index)
        }
        trades[10].dataSource = "yahoo"
        trades[10].volumeClose = 10_000

        try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())

        let expectedValues = trades[0...20]
            .filter { $0.dataSource == "TWSE" }
            .map(\.volumeClose)
        let expectedAverage = expectedValues.reduce(0, +) / Double(expectedValues.count)
        let expectedDiff = round(
            10000 * (trades[20].volumeClose - expectedAverage) / trades[20].volumeClose
        ) / 100
        let volumeVariance = expectedValues.reduce(0) {
            $0 + pow($1 - expectedAverage, 2)
        } / Double(expectedValues.count)
        let expectedVolumeZ = (trades[20].volumeClose - expectedAverage) / sqrt(volumeVariance)
        XCTAssertEqual(trades[20].vMa20, expectedAverage, accuracy: 0.000_000_1)
        XCTAssertEqual(trades[20].vMa20Diff, expectedDiff, accuracy: 0.000_000_1)
        XCTAssertEqual(trades[20].vZ125, expectedVolumeZ, accuracy: 0.000_000_1)
        XCTAssertEqual(trades[20].vZ250, expectedVolumeZ, accuracy: 0.000_000_1)
        XCTAssertEqual(trades[20].vMax9, 120)
        XCTAssertEqual(trades[20].vMin9, 112)
        XCTAssertNotEqual(trades[20].vMa20, trades[21].vMa20)
    }

    func testYahooIntradayTradeRetainsLatestTWSEVolumeStatistics() async throws {
        let fixture = try makeFixture(count: 25, simulationStartIndex: 20)
        let trades = try fixtureRows(in: fixture.context, for: fixture.stock, ascending: true)
        trades[20].dataSource = "yahoo"
        trades[20].volumeClose = 50_000

        try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())

        XCTAssertEqual(trades[20].vMa20, trades[19].vMa20, accuracy: 0.000_000_1)
        XCTAssertEqual(trades[20].vMa20Days, trades[19].vMa20Days)
        XCTAssertEqual(trades[20].vMa20DiffMax9, trades[19].vMa20DiffMax9)
        XCTAssertEqual(trades[20].vMa20DiffZ125, trades[19].vMa20DiffZ125)
        XCTAssertEqual(trades[20].vMax9, trades[19].vMax9)
        XCTAssertEqual(trades[20].vMin9, trades[19].vMin9)
        XCTAssertEqual(trades[20].vZ125, trades[19].vZ125)
        XCTAssertEqual(trades[20].vZ250, trades[19].vZ250)
    }

    func testTWSESourceIsAuthoritativeRegardlessOfStoredTime() async throws {
        let fixture = try makeFixture(count: 25, simulationStartIndex: 20)
        let trades = try fixtureRows(in: fixture.context, for: fixture.stock, ascending: true)
        trades[20].dateTime = twDateTime.time1330(trades[20].date).addingTimeInterval(-60)
        trades[20].volumeClose = 50_000

        try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())

        XCTAssertNotEqual(trades[20].vMa60, trades[19].vMa60)
        XCTAssertEqual(trades[20].vMax9, 50_000)
    }

    func testOfficialTWSEZeroVolumeRemainsAnObservation() async throws {
        let fixture = try makeFixture(count: 25, simulationStartIndex: 20)
        let trades = try fixtureRows(in: fixture.context, for: fixture.stock, ascending: true)
        trades[20].volumeClose = 0

        try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())

        let expectedAverage = trades[1...20].map(\.volumeClose).reduce(0, +) / 20
        XCTAssertEqual(trades[20].vMa20, expectedAverage, accuracy: 0.000_000_1)
        XCTAssertEqual(trades[20].vMin9, 0)
        XCTAssertEqual(trades[20].vMa20Diff, 0)
    }

    func testExistingTradesReceiveOneTimeVolumeStatisticsMigration() async throws {
        let fixture = try makeFixture(count: 25, simulationStartIndex: 20)
        let trades = try fixtureRows(in: fixture.context, for: fixture.stock, ascending: true)
        XCTAssertTrue(trades.allSatisfy { $0.vMa20 == 0 && $0.vMa60 == 0 })

        try await fixture.technical.recoverOrMigrateRecalculationState(for: fixture.stock)

        XCTAssertGreaterThan(trades[20].vMa20, 0)
        XCTAssertGreaterThan(trades[20].vMa60, 0)
        let migrated20 = trades[20].vMa20
        try await fixture.technical.recoverOrMigrateRecalculationState(for: fixture.stock)
        XCTAssertEqual(trades[20].vMa20, migrated20)
    }

    func testAppendOnlyTouchesNewRowsAndMatchesFullOracle() async throws {
        let incremental = try makeFixture()
        let oracle = try makeFixture()
        try incremental.technical.recalculate(stock: incremental.stock, plan: fullPlan())
        try oracle.technical.recalculate(stock: oracle.stock, plan: fullPlan())

        // Finish this batch's market setup before creating any unsaved Trade
        // relationships; its writer saves and traverses all grouped stocks.
        try RecalculationMarketFixture.seed(dates: (320..<323).map(date), in: incremental.context)
        try RecalculationMarketFixture.seed(dates: (320..<323).map(date), in: oracle.context)
        for index in 320..<323 {
            insertTrade(index: index, into: incremental.context, stock: incremental.stock)
            insertTrade(index: index, into: oracle.context, stock: oracle.stock)
        }
        let changes = TradeChangeSet(
            previousFirstDate: date(0),
            previousLastDate: date(319),
            insertedDates: Set((320..<323).map(date))
        )
        let trace = try incremental.technical.recalculate(stock: incremental.stock, changes: changes)
        try oracle.technical.recalculate(stock: oracle.stock, plan: fullPlan())

        XCTAssertEqual(trace.technicalDates, (320..<323).map(date))
        XCTAssertEqual(trace.simulationDates, (320..<323).map(date))
        let incrementalTrades = try fixtureRows(in: incremental.context, for: incremental.stock, ascending: true)
        let oracleTrades = try fixtureRows(in: oracle.context, for: oracle.stock, ascending: true)
        for index in 320..<323 {
            assertEqual(snapshot(incrementalTrades[index]), snapshot(oracleTrades[index]))
        }
    }

    func testCorrectionIncludingVolumeMatchesFullOracleAndUsesExpectedScope() async throws {
        let incremental = try makeFixture()
        let oracle = try makeFixture()
        try incremental.technical.recalculate(stock: incremental.stock, plan: fullPlan())
        try oracle.technical.recalculate(stock: oracle.stock, plan: fullPlan())
        let incrementalTrades = try fixtureRows(in: incremental.context, for: incremental.stock, ascending: true)
        let oracleTrades = try fixtureRows(in: oracle.context, for: oracle.stock, ascending: true)
        incrementalTrades[300].volumeClose += 777
        oracleTrades[300].volumeClose += 777

        let changes = TradeChangeSet(
            previousFirstDate: date(0),
            previousLastDate: date(319),
            modifiedDates: [date(300)]
        )
        let trace = try incremental.technical.recalculate(stock: incremental.stock, changes: changes)
        try oracle.technical.recalculate(stock: oracle.stock, plan: fullPlan())

        XCTAssertEqual(trace.technicalDates.count, 20)
        XCTAssertEqual(trace.simulationDates.count, 20)
        for index in 300..<320 {
            assertEqual(snapshot(incrementalTrades[index]), snapshot(oracleTrades[index]))
        }
    }

    func testPartialPriceCorrectionMatchesFullPricePathReplayThroughEnd() async throws {
        let incremental = try makeFixture()
        let oracle = try makeFixture()
        try incremental.technical.recalculate(stock: incremental.stock, plan: fullPlan())
        try oracle.technical.recalculate(stock: oracle.stock, plan: fullPlan())
        let incrementalTrades = try fixtureRows(
            in: incremental.context,
            for: incremental.stock,
            ascending: true
        )
        let oracleTrades = try fixtureRows(
            in: oracle.context,
            for: oracle.stock,
            ascending: true
        )
        let unchangedPriorState = pricePathSnapshot(incrementalTrades[259])
        let originalCorrectedState = pricePathSnapshot(incrementalTrades[260])
        incrementalTrades[260].priceClose *= 1.2
        oracleTrades[260].priceClose *= 1.2

        let trace = try incremental.technical.recalculate(
            stock: incremental.stock,
            changes: TradeChangeSet(
                previousFirstDate: date(0),
                previousLastDate: date(319),
                modifiedDates: [date(260)]
            )
        )
        try oracle.technical.recalculate(stock: oracle.stock, plan: fullPlan())

        XCTAssertEqual(trace.technicalDates, (260..<320).map(date))
        XCTAssertEqual(trace.simulationDates, (260..<320).map(date))
        XCTAssertEqual(pricePathSnapshot(incrementalTrades[259]), unchangedPriorState)
        XCTAssertNotEqual(pricePathSnapshot(incrementalTrades[260]), originalCorrectedState)
        for index in 260..<320 {
            XCTAssertEqual(
                pricePathSnapshot(incrementalTrades[index]),
                pricePathSnapshot(oracleTrades[index]),
                "Partial price-path replay diverged at index \(index)"
            )
        }
    }

    func testLatestTradeCorrectionOnlyRecalculatesTodayAndInheritsYesterdayState() async throws {
        let fixture = try makeFixture()
        try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())
        let trades = try fixtureRows(in: fixture.context, for: fixture.stock, ascending: true)
        trades[318].simMoneyLackedCumulative = true
        trades[318].simInvestExceedCumulative = 7
        trades[319].volumeClose += 1

        let trace = try fixture.technical.recalculate(
            stock: fixture.stock,
            changes: TradeChangeSet(
                previousFirstDate: date(0),
                previousLastDate: date(319),
                modifiedDates: [date(319)]
            )
        )

        XCTAssertEqual(trace.technicalDates, [date(319)])
        XCTAssertEqual(trace.simulationDates, [date(319)])
        XCTAssertTrue(trades[319].simMoneyLackedCumulative)
        XCTAssertEqual(trades[319].simInvestExceedCumulative, 7)
        XCTAssertTrue(fixture.stock.simMoneyLacked)
        XCTAssertEqual(fixture.stock.simInvestExceed, 7)
    }

    func testBackfillTechnicalWritesRequireDependentSimulationReplay() async throws {
        let fixture = try makeFixture(firstIndex: 10)
        let oracle = try makeFixture(firstIndex: 10)
        try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())
        try oracle.technical.recalculate(stock: oracle.stock, plan: fullPlan())
        let initialTrades = try fixtureRows(in: fixture.context, for: fixture.stock, ascending: true)
        let originalStable = initialTrades[249]
        let originalStableSnapshot = ordinarySnapshot(originalStable)
        let ordinaryBefore = Dictionary(uniqueKeysWithValues: initialTrades.map {
            ($0.dateTime, ordinarySnapshot($0))
        })
        let pathsBefore = Dictionary(uniqueKeysWithValues: initialTrades.map {
            ($0.dateTime, pricePathSnapshot($0))
        })

        for index in 0..<10 {
            let trade = insertTrade(
                index: index,
                into: fixture.context,
                stock: fixture.stock
            )
            // Reproduce rows inserted by the older backfill path before the
            // preparation-period marker was initialized at creation time.
            trade.simRule = ""
            insertTrade(index: index, into: oracle.context, stock: oracle.stock)
        }
        let changes = TradeChangeSet(
            previousFirstDate: date(10),
            previousLastDate: date(319),
            // Match TWSE's raw change dates; persisted Trade times are 13:30.
            insertedDates: Set((0..<10).map { twDateTime.startOfDay(date($0)) })
        )
        let trace = try fixture.technical.recalculate(stock: fixture.stock, changes: changes)
        let oracleTrace = try replayMaturePreservingOracle(oracle, ordinaryPrefixCount: 260)

        // The old first mature row (global index 259) is included. The bounded
        // path already has the same complete raw window at that row.
        XCTAssertEqual(trace.ordinaryTechnicalDates, (0..<260).map(date))
        XCTAssertEqual(trace.pricePathDates, (0..<259).map(date))
        XCTAssertEqual(trace.technicalDates, (0..<320).map(date))
        XCTAssertEqual(trace.ordinaryStatisticWrites.keys.sorted(), (260..<320).map(date))
        XCTAssertEqual(trace.simulationDates, (260..<320).map(date))
        XCTAssertEqual(oracleTrace.simulationDates, trace.simulationDates)
        let replayedTrades = try fixtureRows(
            in: fixture.context,
            for: fixture.stock,
            ascending: true
        )
        let oracleTrades = try fixtureRows(
            in: oracle.context,
            for: oracle.stock,
            ascending: true
        )
        XCTAssertTrue(replayedTrades.prefix(10).allSatisfy(\.isBeforeSimulationStart))
        XCTAssertTrue(replayedTrades.prefix(10).allSatisfy { $0.simRule == "_" })
        XCTAssertNotEqual(ordinarySnapshot(originalStable), originalStableSnapshot)
        XCTAssertEqual(replayedTrades.count, oracleTrades.count)
        for (index, pair) in zip(replayedTrades, oracleTrades).enumerated() {
            XCTAssertEqual(ordinarySnapshot(pair.0), ordinarySnapshot(pair.1), "ordinary index \(index)")
            if index >= 260 {
                assertPreservedCore(pair.0, ordinaryBefore[pair.0.dateTime]!)
            }
            if index >= 259 {
                XCTAssertEqual(pricePathSnapshot(pair.0), pathsBefore[pair.0.dateTime],
                               "An unchanged raw path window was rewritten at index \(index)")
            }
            // S is compared against a full replay over the mature-preserving
            // technical contract, not against unrelated all-cold ordinary T.
            assertEqual(snapshot(pair.0), snapshot(pair.1))
            XCTAssertEqual(pair.0.simFitTrendPhaseRaw, pair.1.simFitTrendPhaseRaw)
            XCTAssertEqual(pair.0.simFitTrendPhaseExtreme, pair.1.simFitTrendPhaseExtreme)
            XCTAssertEqual(pair.0.grade, pair.1.grade)
            XCTAssertEqual(
                pricePathSnapshot(pair.0),
                pricePathSnapshot(pair.1),
                "Backfill price-path replay diverged at index \(index)"
            )
        }
    }

    func testBackfillContinuesUntilTWSEVolumeWindowIsStable() async throws {
        let fixture = try makeFixture(firstIndex: 10)
        let oracle = try makeFixture(firstIndex: 10)
        let initialTrades = try fixtureRows(
            in: fixture.context,
            for: fixture.stock,
            ascending: true
        )
        let initialOracle = try fixtureRows(in: oracle.context, for: oracle.stock, ascending: true)
        for index in 0..<20 {
            initialTrades[index].dataSource = "yahoo"
            initialOracle[index].dataSource = "yahoo"
        }
        try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())
        try oracle.technical.recalculate(stock: oracle.stock, plan: fullPlan())
        let ordinaryBefore = Dictionary(uniqueKeysWithValues: initialTrades.map {
            ($0.dateTime, ordinarySnapshot($0))
        })
        let pathsBefore = Dictionary(uniqueKeysWithValues: initialTrades.map {
            ($0.dateTime, pricePathSnapshot($0))
        })

        for index in 0..<10 {
            insertTrade(index: index, into: fixture.context, stock: fixture.stock)
            insertTrade(index: index, into: oracle.context, stock: oracle.stock)
        }
        let trace = try fixture.technical.recalculate(
            stock: fixture.stock,
            changes: TradeChangeSet(
                previousFirstDate: date(10),
                previousLastDate: date(319),
                insertedDates: Set((0..<10).map { twDateTime.startOfDay(date($0)) })
            )
        )
        let oracleTrace = try replayMaturePreservingOracle(oracle, ordinaryPrefixCount: 270)

        // Twenty Yahoo rows do not advance the authoritative volume window:
        // the 250th eligible observation is global index 269, included here.
        XCTAssertEqual(trace.ordinaryTechnicalDates, (0..<270).map(date))
        XCTAssertEqual(trace.pricePathDates, (0..<259).map(date))
        XCTAssertEqual(trace.technicalDates, (0..<320).map(date))
        XCTAssertEqual(trace.ordinaryStatisticWrites.keys.sorted(), (270..<320).map(date))
        XCTAssertEqual(trace.simulationDates, (260..<320).map(date))
        XCTAssertEqual(oracleTrace.simulationDates, trace.simulationDates)
        let actual = try fixtureRows(in: fixture.context, for: fixture.stock, ascending: true)
        let expected = try fixtureRows(in: oracle.context, for: oracle.stock, ascending: true)
        XCTAssertEqual(actual.count, expected.count)
        for (index, pair) in zip(actual, expected).enumerated() {
            XCTAssertEqual(ordinarySnapshot(pair.0), ordinarySnapshot(pair.1), "ordinary index \(index)")
            if index >= 270 {
                assertPreservedCore(pair.0, ordinaryBefore[pair.0.dateTime]!)
            }
            if index >= 259 {
                XCTAssertEqual(pricePathSnapshot(pair.0), pathsBefore[pair.0.dateTime])
            }
            XCTAssertEqual(pricePathSnapshot(pair.0), pricePathSnapshot(pair.1))
            assertEqual(snapshot(pair.0), snapshot(pair.1))
            XCTAssertEqual(pair.0.simFitTrendPhaseRaw, pair.1.simFitTrendPhaseRaw)
            XCTAssertEqual(pair.0.simFitTrendPhaseExtreme, pair.1.simFitTrendPhaseExtreme)
            XCTAssertEqual(pair.0.grade, pair.1.grade)
        }
    }

    func testIntradayReplayAndPriceTrialsLeaveAllPriorWarningsUntouched() async throws {
        let fixture = try makeFixture(count: 400)
        _ = try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())
        let trades = try fixtureRows(in: fixture.context, for: fixture.stock, ascending: true)
        let today = try XCTUnwrap(trades.last)
        let history = Array(trades.dropLast())
        let before = history.map(snapshot)
        XCTAssertTrue(history.contains { $0.storedAnnualWarning.status != .unavailable })
        let actualPrice = today.priceClose

        for multiplier in [1.04, 0.92, 1.01] {
            today.priceClose = actualPrice * multiplier
            fixture.technical.technicalUpdate(stock: fixture.stock, action: .realtime)
            XCTAssertEqual(fixture.technical.lastRecalculationTrace.technicalDates, [today.dateTime])
            XCTAssertEqual(fixture.technical.lastRecalculationTrace.simulationDates, [today.dateTime])
            fixture.technical.runP10ForTesting([fixture.stock])
            for (trade, original) in zip(history, before) {
                assertEqual(snapshot(trade), original)
            }
        }
    }

    func testRepeatedRealtimePriceUpdateReusesFormalPrestate() async throws {
        let fixture = try makeFixture()
        let oracle = try makeFixture()
        try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())
        try oracle.technical.recalculate(stock: oracle.stock, plan: fullPlan())
        let trades = try fixtureRows(
            in: fixture.context,
            for: fixture.stock,
            ascending: true
        )
        let oracleTrades = try fixtureRows(
            in: oracle.context,
            for: oracle.stock,
            ascending: true
        )
        let trade = try XCTUnwrap(trades.last)
        let oracleTrade = try XCTUnwrap(oracleTrades.last)
        trade.priceClose *= 1.04
        oracleTrade.priceClose *= 1.04

        fixture.technical.technicalUpdate(stock: fixture.stock, action: .realtime)
        let first = pricePathSnapshot(trade)
        fixture.technical.technicalUpdate(stock: fixture.stock, action: .realtime)
        let second = pricePathSnapshot(trade)
        try oracle.technical.recalculate(stock: oracle.stock, plan: fullPlan())

        XCTAssertEqual(first, second)
        XCTAssertEqual(second, pricePathSnapshot(oracleTrade))
    }

    func testHistoryReentryDiscardsPoisonedOldTechnicalAndSimulationState() async throws {
        let fixture = try makeFixture()
        let oracle = try makeFixture()
        _ = try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())
        let trades = try fixtureRows(in: fixture.context, for: fixture.stock, ascending: true)
        try StockHistory.changeGroup(fixture.stock, to: "", start: date(260), money: 100,
                                     investments: 2, in: fixture.context)
        for trade in trades {
            trade.tHighDiff = -999
            trade.tHighDiff125 = -999
            trade.tHighDiff250 = -999
            trade.tHighDiffZ125 = -999
            trade.tHighDiffZ250 = -999
            trade.tHighMax9 = -999
            trade.tLowDiff = -999
            trade.tLowDiff125 = -999
            trade.tLowDiff250 = -999
            trade.tLowDiffZ125 = -999
            trade.tLowDiffZ250 = -999
            trade.tLowMin9 = -999
            trade.tMa20 = -999
            trade.tMa20Days = -999
            trade.tMa20Diff = -999
            trade.tMa20DiffMax9 = -999
            trade.tMa20DiffMin9 = -999
            trade.tMa20DiffZ125 = -999
            trade.tMa20DiffZ250 = -999
            trade.tMa60 = -999
            trade.tMa60Days = -999
            trade.tMa60Diff = -999
            trade.tMa60DiffMax9 = -999
            trade.tMa60DiffMin9 = -999
            trade.tMa60DiffZ125 = -999
            trade.tMa60DiffZ250 = -999
            trade.tZ125 = -999
            trade.tZ250 = -999
            trade.tKdK = -999
            trade.tKdKMax9 = -999
            trade.tKdKMin9 = -999
            trade.tKdKZ125 = -999
            trade.tKdKZ250 = -999
            trade.tKdD = -999
            trade.tKdDZ125 = -999
            trade.tKdDZ250 = -999
            trade.tKdJ = -999
            trade.tKdJZ125 = -999
            trade.tKdJZ250 = -999
            trade.tOsc = -999
            trade.tOscEma12 = -999
            trade.tOscEma26 = -999
            trade.tOscMacd9 = -999
            trade.tOscMax9 = -999
            trade.tOscMin9 = -999
            trade.tOscZ125 = -999
            trade.tOscZ250 = -999
            trade.vMa20 = -999
            trade.vMa20Days = -999
            trade.vMa20Diff = -999
            trade.vMa20DiffMax9 = -999
            trade.vMa20DiffMin9 = -999
            trade.vMa20DiffZ125 = -999
            trade.vMa20DiffZ250 = -999
            trade.vMa60 = -999
            trade.vMa60Days = -999
            trade.vMa60Diff = -999
            trade.vMa60DiffMax9 = -999
            trade.vMa60DiffMin9 = -999
            trade.vMa60DiffZ125 = -999
            trade.vMa60DiffZ250 = -999
            trade.vMax9 = -999
            trade.vMin9 = -999
            trade.vZ125 = -999
            trade.vZ250 = -999
            trade.tPricePathPhaseRaw = 7
            trade.tPricePathBarrier = -999
            trade.tPricePathAnchorClose = -999
            trade.tPricePathExtremeClose = -999
            trade.tPricePathDaysSinceExtreme = 999
            trade.simAmtCost = -999
            trade.rollAmtProfit = -999
            trade.simReversed = "S+"
            trade.simInvestByUser = 1
        }
        try StockHistory.changeGroup(fixture.stock, to: "測試", start: date(260), money: 100,
                                     investments: 2, in: fixture.context)
        try fixture.context.save()
        // A new service instance represents resuming after the original task
        // was interrupted. Even current T/S markers cannot certify these rows.
        let resumed = Technical(modelContext: fixture.context)
        XCTAssertTrue(resumed.hasPendingDataRecalculation(in: [fixture.stock]))
        _ = try await resumed.recoverOrMigrateRecalculationState(for: fixture.stock)
        _ = try oracle.technical.recalculate(stock: oracle.stock, plan: fullPlan())
        let expected = try fixtureRows(in: oracle.context, for: oracle.stock, ascending: true)
        XCTAssertEqual(resumed.lastRecalculationTrace.technicalDates.count, trades.count)
        XCTAssertEqual(resumed.lastRecalculationTrace.simulationDates, (260..<320).map(date))
        for (actual, reference) in zip(trades, expected) {
            assertEqual(snapshot(actual), snapshot(reference))
            XCTAssertEqual(pricePathSnapshot(actual), pricePathSnapshot(reference))
            XCTAssertEqual(actual.simReversed, "")
            XCTAssertEqual(actual.simInvestByUser, 0)
        }
        XCTAssertFalse(fixture.stock.requiresHistoryRebuild)
    }

    func testLaterStartRebuildsChangedRollingOriginAndRevalidatesCurrentActions() async throws {
        let fixture = try makeFixture()
        let control = try makeFixture()
        for source in [fixture, control] {
            _ = try source.technical.recalculate(stock: source.stock, plan: fullPlan())
        }
        let trades = try fixtureRows(in: fixture.context, for: fixture.stock, ascending: true)
        let expected = try fixtureRows(in: control.context, for: control.stock, ascending: true)
        let ordinaryBefore = trades.map(ordinarySnapshot)
        let pathsBefore = trades.map(pricePathSnapshot)
        for rows in [trades, expected] {
            rows[280].simReversed = "S+"
            rows[290].simInvestByUser = 1
        }
        try StockHistory.changeStart(fixture.stock, to: date(270), in: fixture.context)
        // New W is Jan 11. Its first valid price is global index 8 (Jan 12).
        // Moving the rolling origin invalidates every later ordinary T state,
        // including mature rows. Rebuild the visible window once; do not seed
        // its recursive indicators from the old, now invisible prefix.
        let visible = try Trade.fetchCalculationWindow(in: fixture.context, for: fixture.stock)
        XCTAssertEqual(visible.first?.dateTime, date(8))
        XCTAssertEqual(fixture.stock.technicalDirtyFrom, .distantPast, "Changed rolling origin persists a full-window T obligation")
        XCTAssertEqual(fixture.stock.simulationDirtyFrom, .distantPast)
        XCTAssertEqual(trades[280].simReversed, "S+")
        XCTAssertEqual(trades[290].simInvestByUser, 1)
        control.stock.dateStart = date(270)
        // Explicit full replay is independent of the setting-change planner.
        let controlTrace = try control.technical.recalculate(stock: control.stock, plan: fullPlan())
        let summary = try await fixture.technical.recoverOrMigrateRecalculationState(for: fixture.stock)
        let trace = fixture.technical.lastRecalculationTrace
        XCTAssertEqual(trace.ordinaryTechnicalDates, (8..<320).map(date))
        XCTAssertEqual(trace.pricePathDates, (8..<320).map(date))
        XCTAssertEqual(trace.technicalDates, (8..<320).map(date))
        XCTAssertTrue(trace.ordinaryStatisticWrites.isEmpty, "Full T replay already writes its statistics")
        // The shifted W is Jan 11; the first retained price is Jan 12, so its
        // anniversary (index 271) is the first effective simulation date.
        XCTAssertEqual(trace.simulationDates, (271..<320).map(date))
        XCTAssertEqual(controlTrace.simulationDates, trace.simulationDates)
        XCTAssertEqual(trades[8].tKdK, 50)
        XCTAssertEqual(trades[8].tKdD, 50)
        XCTAssertEqual(trades[8].tKdJ, 50)
        let firstDemandIndex = (trades[8].priceHigh + trades[8].priceLow + 2 * trades[8].priceClose) / 4
        XCTAssertEqual(trades[8].tOscEma12, firstDemandIndex)
        XCTAssertEqual(trades[8].tOscEma26, firstDemandIndex)
        XCTAssertFalse(trades[8].tUpdated)
        XCTAssertFalse(trades[256].tUpdated)
        XCTAssertTrue(trades[257].tUpdated)
        XCTAssertNil(trades[8].storedPricePathState)
        XCTAssertEqual(summary, controlTrace.userActions)
        for (index, pair) in zip(trades, expected).enumerated() {
            let (actual, reference) = pair
            XCTAssertEqual(ordinarySnapshot(actual), ordinarySnapshot(reference), "ordinary index \(index)")
            if index < 8 { XCTAssertEqual(ordinarySnapshot(actual), ordinaryBefore[index]) }
            if index < 8 || index >= 257 {
                XCTAssertEqual(pricePathSnapshot(actual), pathsBefore[index],
                               "An unchanged raw path window changed at index \(index)")
            }
            XCTAssertEqual(pricePathSnapshot(actual), pricePathSnapshot(reference))
            assertEqual(snapshot(actual), snapshot(reference))
            XCTAssertEqual(actual.simFitTrendPhaseRaw, reference.simFitTrendPhaseRaw)
            XCTAssertEqual(actual.simFitTrendPhaseExtreme, reference.simFitTrendPhaseExtreme)
            XCTAssertEqual(actual.grade, reference.grade)
        }
        XCTAssertNil(fixture.stock.technicalPendingWork)
        XCTAssertNil(fixture.stock.technicalDirtyFrom)
        XCTAssertNil(fixture.stock.simulationDirtyFrom)
        XCTAssertFalse(fixture.stock.requiresHistoryRebuild)
    }

    func testIndependentHistoryUpdateWaitsForLocalSettingAfterSheetDismissesWithoutWarning() async throws {
        for newStart in [date(240), date(280)] {
            let fixture = try makeFixture()
            _ = try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())
            // The preview seam displays only requests with pending history.
            // Local replay now completes this stock first, so keep independent
            // work on another stock to observe the queued request resuming.
            let other = Stock(sId: "QUEUED", sName: "獨立待辦", group: fixture.stock.group,
                dateFirst: date(0), dateStart: fixture.stock.dateStart)
            fixture.context.insert(other)
            other.technicalStateVersion = fixture.stock.technicalStateVersion
            other.simulationStateVersion = fixture.stock.simulationStateVersion
            other.simulationDirtyFrom = .distantPast
            try fixture.context.save()
            let ui = uiObject(modelContext: fixture.context)
            NotificationCenter.default.removeObserver(ui)
            ui.previewsHistorySettings = true // Exercise dispatch without networking.
            let oldStart = fixture.stock.dateStart
            ui.simulationSettingsWillPresent()
            ui.applySetting(fixture.stock, dateStart: newStart,
                moneyBase: 100, autoInvest: 2, applyToAll: false)
            XCTAssertEqual(fixture.stock.dateStart, oldStart)
            XCTAssertFalse(fixture.stock.requiresHistoryRebuild)
            ui.startDailyPriceUpdate(stocks: [fixture.stock], ensureFollowUpIfBusy: true)
            XCTAssertFalse(ui.isUpdatingPrices, "Do not begin while settings are presented")
            ui.simulationSettingsDidDismiss()
            XCTAssertEqual(fixture.stock.dateStart, newStart)
            XCTAssertTrue(fixture.stock.requiresHistoryRebuild)
            XCTAssertNil(ui.simulationMigrationAlert)
            XCTAssertFalse(ui.isUpdatingPrices, "The independent price request must wait for local settings replay")
            await ui.sim.tech.manualRecalculationTask?.value
            XCTAssertEqual(other.simulationDirtyFrom, .distantPast, "Local settings must not consume independent work")
            XCTAssertTrue(ui.isUpdatingPrices, "The independently queued request must still resume")
            XCTAssertFalse(ui.isMigratingSimulationData, "Inputs come before recalculation")
            XCTAssertTrue(ui.priceUpdateMessage.contains("檢查及補齊歷史股價"))
            XCTAssertTrue(ui.isTradeOperationLocked)
        }
    }

    func testHistoryRebuildStartsWithoutConfirmationEvenWithCurrentUserActions() async throws {
        let fixture = try makeFixture()
        _ = try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())
        let trades = try fixtureRows(in: fixture.context, for: fixture.stock)
        trades.last?.simInvestByUser = 1
        StockHistory.invalidate(fixture.stock, technical: false)
        let ui = uiObject(modelContext: fixture.context)
        NotificationCenter.default.removeObserver(ui)
        ui.previewsHistorySettings = true
        ui.startDailyPriceUpdate(stocks: [fixture.stock])
        XCTAssertNil(ui.simulationMigrationAlert)
        XCTAssertTrue(ui.isUpdatingPrices)
        XCTAssertFalse(ui.isMigratingSimulationData)
        XCTAssertTrue(ui.priceUpdateMessage.contains("檢查及補齊歷史股價"))
        XCTAssertEqual(trades.last?.simInvestByUser, 1)
    }

    func testRecalculationQueueContainsOnlyChangedStockAmongEleven() async throws {
        let fixture = try makePreparedFixture(count: 20, simulationStartIndex: 10)
        _ = try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())
        var stocks = [fixture.stock]
        for index in 1...10 {
            let stock = Stock(sId: "CLEAN\(index)", sName: "已更新", group: "測試",
                              dateFirst: date(0), dateStart: date(10))
            fixture.context.insert(stock)
            for day in 0..<20 {
                insertTrade(index: day, into: fixture.context, stock: stock)
            }
            try insertPreparationHistory(for: stock, in: fixture.context)
            _ = try fixture.technical.recalculate(stock: stock, plan: fullPlan())
            stocks.append(stock)
        }
        // Pick a stock in the middle: its progress must not inherit its group index.
        try StockHistory.changeStart(stocks[5], to: date(8), in: fixture.context)
        let pending = fixture.technical.stocksRequiringRecalculation(in: stocks)
        XCTAssertEqual(pending.map(\.sId), [stocks[5].sId])
        var replayed: [String] = []
        var progress: [String] = []
        for stock in pending {
            _ = try await fixture.technical.recoverOrMigrateRecalculationState(for: stock) {
                replayed.append(stock.sId)
                progress.append($0)
            }
            XCTAssertNil(fixture.technical.lastRecalculationTrace.simulationDependencyIssue)
            XCTAssertFalse(fixture.technical.lastRecalculationTrace.simulationDates.isEmpty)
        }
        XCTAssertEqual(replayed, [stocks[5].sId, stocks[5].sId])
        XCTAssertEqual(progress, ["正在完整重算技術值與模擬", "可用範圍重算完成"])
        XCTAssertTrue(fixture.technical.stocksRequiringRecalculation(in: stocks).isEmpty)
        for stock in stocks { StockHistory.invalidate(stock, technical: false) }
        XCTAssertEqual(fixture.technical.stocksRequiringRecalculation(in: stocks).map(\.sId),
                       stocks.map(\.sId))
    }

    func testRecalculationQueueStillDetectsLegacyDataWithoutDirtyFlags() async throws {
        let fixture = try makeFixture()
        _ = try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())
        let trades = try fixtureRows(in: fixture.context, for: fixture.stock, ascending: true)
        for trade in trades { trade.tUpdated = false }
        XCTAssertFalse(fixture.technical.hasPendingDataRecalculation(in: [fixture.stock]))
        XCTAssertEqual(fixture.technical.stocksRequiringRecalculation(in: [fixture.stock]).count, 1)
        _ = try await fixture.technical.recoverOrMigrateRecalculationState(for: fixture.stock)
        for trade in trades { trade.vMa20 = 0; trade.vMa60 = 0 }
        XCTAssertFalse(fixture.technical.hasPendingDataRecalculation(in: [fixture.stock]))
        XCTAssertEqual(fixture.technical.stocksRequiringRecalculation(in: [fixture.stock]).count, 1)
        _ = try await fixture.technical.recoverOrMigrateRecalculationState(for: fixture.stock)
        XCTAssertTrue(fixture.technical.stocksRequiringRecalculation(in: [fixture.stock]).isEmpty)
    }

    func testHistoryRebuildProgressNamesTheActualRecalculationStages() async throws {
        for technical in [false, true] {
            let fixture = try makeFixture()
            _ = try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())
            StockHistory.invalidate(fixture.stock, technical: technical)
            var progress: [String] = []
            _ = try await fixture.technical.recoverOrMigrateRecalculationState(for: fixture.stock) {
                progress.append($0)
            }
            XCTAssertEqual(progress, [technical ? "正在完整重算技術值與模擬" : "正在完整重算模擬",
                                      "可用範圍重算完成"])
        }
    }

    func testEarlierStartRebuildsThroughEndAndClearsOnlyFormerlyExcludedActions() async throws {
        let fixture = try makeFixture()
        _ = try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())
        let trades = try fixtureRows(in: fixture.context, for: fixture.stock, ascending: true)
        trades[250].simReversed = "B+"
        trades[280].simReversed = "S+"
        trades[280].simInvestByUser = 1
        try StockHistory.changeStart(fixture.stock, to: date(240), in: fixture.context)
        XCTAssertEqual(trades[250].simReversed, "")
        XCTAssertEqual(trades[280].simReversed, "S+")
        XCTAssertEqual(trades[280].simInvestByUser, 1)
        _ = try await fixture.technical.recoverOrMigrateRecalculationState(for: fixture.stock)
        XCTAssertEqual(fixture.technical.lastRecalculationTrace.technicalDates.count, 320)
        XCTAssertEqual(fixture.technical.lastRecalculationTrace.simulationDates, (260..<320).map(date))
        XCTAssertFalse(fixture.stock.requiresHistoryRebuild)
    }

    func testSimulationStartDateReactivatesFormerPreparationRows() async throws {
        let fixture = try makePreparedFixture(count: 30, simulationStartIndex: 20)
        try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())
        let trades = try fixtureRows(
            in: fixture.context,
            for: fixture.stock,
            ascending: true
        )
        XCTAssertTrue(trades[15].isBeforeSimulationStart)
        XCTAssertEqual(trades[15].simRule, "_")

        fixture.stock.dateStart = date(10)
        // Moving the setting alone cannot remove the one-year requirement.
        // Supply the newly visible earlier raw price before reactivating S.
        let first = Trade(stock: fixture.stock,
                          dateTime: twDateTime.time1330(fixture.stock.dateRequestStart))
        first.priceOpen = 70
        first.priceHigh = 71
        first.priceLow = 69
        first.priceClose = 70
        first.volumeClose = 800
        fixture.context.insert(first)
        try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())

        XCTAssertFalse(trades[15].isBeforeSimulationStart)
        XCTAssertNotEqual(trades[15].simRule, "_")
    }

    func testNoOpAndSimulationOnlyScopesDoNotRunTechnicalUpdate() async throws {
        let fixture = try makeFixture()
        try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())
        let emptyTrace = try fixture.technical.recalculate(
            stock: fixture.stock,
            changes: TradeChangeSet(previousFirstDate: date(0), previousLastDate: date(319))
        )
        XCTAssertEqual(emptyTrace, RecalculationTrace())

        let simTrace = try fixture.technical.recalculate(
            stock: fixture.stock,
            plan: RecalculationPlan(technical: .none, simulation: .from(date(300)))
        )
        XCTAssertTrue(simTrace.technicalDates.isEmpty)
        XCTAssertEqual(simTrace.simulationDates.count, 20)
    }

    func testDirtyMarkersRecoverAndClearAfterSuccessfulRecalculation() async throws {
        let fixture = try makeFixture()
        try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())
        fixture.stock.technicalDirtyFrom = date(300)
        fixture.stock.simulationDirtyFrom = date(300)
        try fixture.context.save()

        try await fixture.technical.recoverOrMigrateRecalculationState(for: fixture.stock)

        XCTAssertEqual(fixture.technical.lastRecalculationTrace.technicalDates.count, 20)
        XCTAssertEqual(fixture.technical.lastRecalculationTrace.simulationDates.count, 20)
        XCTAssertNil(fixture.stock.technicalDirtyFrom)
        XCTAssertNil(fixture.stock.simulationDirtyFrom)
    }

    func testManualPlusOneClearsWhenAutomaticAdditionActuallyExecutes() async throws {
        let fixture = try makeReplayReadyFixture(count: 2)
        let trades = try prepareHeldPosition(in: fixture, unitCost: 120)
        let trade = trades[1]
        trade.tMa20Diff = -25
        trade.tMa60Diff = -25
        trade.simInvestByUser = 1
        fixture.stock.simInvestUser = 99

        let trace = try fixture.technical.recalculate(
            stock: fixture.stock,
            plan: RecalculationPlan(
                technical: .none,
                simulation: .from(trade.dateTime)
            )
        )

        XCTAssertEqual(trade.simInvestAdded, 1)
        XCTAssertEqual(trade.simInvestByUser, 0)
        XCTAssertEqual(trace.userActions.clearedRedundant, 1)
        XCTAssertEqual(fixture.stock.simInvestUser, 0)
        assertCompletedSimulationOnly(trace, fixture: fixture, dates: [trade.dateTime])
    }

    func testManualMinusOneClearsWhenThereIsNoAutomaticAddition() async throws {
        let fixture = try makeReplayReadyFixture(count: 2)
        let trades = try prepareHeldPosition(in: fixture, unitCost: 75)
        let trade = trades[1]
        trade.simInvestByUser = -1

        let trace = try fixture.technical.recalculate(
            stock: fixture.stock,
            plan: RecalculationPlan(
                technical: .none,
                simulation: .from(trade.dateTime)
            )
        )

        XCTAssertEqual(trade.simInvestAdded, 0)
        XCTAssertEqual(trade.simInvestByUser, 0)
        XCTAssertEqual(trace.userActions.clearedRedundant, 1)
        assertCompletedSimulationOnly(trace, fixture: fixture, dates: [trade.dateTime])
    }

    func testUserActionSummaryKeepsLaterReversalWhenEarlierOneIsRemoved() async throws {
        let fixture = try makePreparedFixture(count: 4)
        let trades = try fixtureRows(
            in: fixture.context,
            for: fixture.stock,
            ascending: true
        )
        trades[1].simReversed = "S-"
        trades[2].simInvestByUser = 1
        trades[3].simReversed = "S-"

        fixture.stock.rebuildUserActionSummary(from: trades)
        XCTAssertTrue(fixture.stock.simReversed)
        XCTAssertEqual(fixture.stock.simInvestUser, 1)

        trades[1].simReversed = ""
        fixture.stock.rebuildUserActionSummary(from: trades)
        XCTAssertTrue(fixture.stock.simReversed)
        XCTAssertEqual(fixture.stock.simInvestUser, 1)

        trades[3].simReversed = ""
        fixture.stock.rebuildUserActionSummary(from: trades)
        XCTAssertFalse(fixture.stock.simReversed)
        XCTAssertEqual(fixture.stock.simInvestUser, 1)
    }

    func testUserActionSummaryRepairRestoresPersistedStockCache() async throws {
        let fixture = try makePreparedFixture(count: 4)
        let trades = try fixtureRows(
            in: fixture.context,
            for: fixture.stock,
            ascending: true
        )
        trades[1].simInvestByUser = 1
        trades[3].simReversed = "S-"
        fixture.stock.simInvestUser = 0
        fixture.stock.simReversed = false

        let repairedCount = try Stock.repairUserActionSummaries(
            for: [fixture.stock],
            in: fixture.context
        )

        XCTAssertEqual(repairedCount, 1)
        XCTAssertEqual(fixture.stock.simInvestUser, 1)
        XCTAssertTrue(fixture.stock.simReversed)
        XCTAssertEqual(
            try Stock.repairUserActionSummaries(for: [fixture.stock], in: fixture.context),
            0
        )
    }

    func testSellReversalIsRetainedOnlyWhenItChangesTheNormalResult() async throws {
        let retainedFixture = try makeReplayReadyFixture(count: 2)
        let retainedTrades = try prepareHeldPosition(in: retainedFixture, unitCost: 120)
        retainedTrades[1].simReversed = "S+"
        let retainedTrace = try retainedFixture.technical.recalculate(
            stock: retainedFixture.stock,
            plan: RecalculationPlan(
                technical: .none,
                simulation: .from(retainedTrades[1].dateTime)
            )
        )
        XCTAssertEqual(retainedTrades[1].simReversed, "S+")
        XCTAssertGreaterThan(retainedTrades[1].simQtySell, 0)
        XCTAssertEqual(retainedTrace.userActions.retained, 1)
        XCTAssertTrue(retainedFixture.stock.simReversed)
        assertCompletedSimulationOnly(retainedTrace, fixture: retainedFixture,
                                      dates: [retainedTrades[1].dateTime])

        let redundantFixture = try makeReplayReadyFixture(count: 2)
        let redundantTrades = try prepareHeldPosition(in: redundantFixture, unitCost: 50)
        let redundant = redundantTrades[1]
        redundant.tKdJ = 110
        redundant.tKdJZ125 = 2
        redundant.tKdJZ250 = 2
        redundant.tKdKZ125 = 2
        redundant.tKdDZ125 = 2
        redundant.tOscZ125 = 2
        redundant.tOscZ250 = 2
        redundant.simReversed = "S+"
        redundantFixture.stock.simReversed = true
        let redundantTrace = try redundantFixture.technical.recalculate(
            stock: redundantFixture.stock,
            plan: RecalculationPlan(
                technical: .none,
                simulation: .from(redundant.dateTime)
            )
        )
        XCTAssertEqual(redundant.simReversed, "")
        XCTAssertGreaterThan(redundant.simQtySell, 0)
        XCTAssertEqual(redundantTrace.userActions.clearedRedundant, 1)
        XCTAssertFalse(redundantFixture.stock.simReversed)
        assertCompletedSimulationOnly(redundantTrace, fixture: redundantFixture,
                                      dates: [redundant.dateTime])
    }

    func testSellReversalAfterAddedCapitalRestoresOneBaseBeforeRepurchase() async throws {
        let fixture = try makeReplayReadyFixture(count: 3)
        let trades = try prepareHeldPosition(in: fixture, unitCost: 120)
        let held = trades[0]
        let reversedSell = trades[1]
        let repurchase = trades[2]
        held.simInvestTimes = 2
        held.simAmtBalance = (2 * fixture.stock.moneyBase) - held.simAmtCost
        reversedSell.simReversed = "S+"
        repurchase.tMa60DiffZ125 = 1
        repurchase.tMa20Diff = 2
        repurchase.tMa60Diff = 0.5
        repurchase.tMa20Days = 1
        repurchase.tMa20DiffMin9 = -10
        repurchase.tMa60DiffMin9 = -10
        repurchase.tKdKMin9 = -10
        repurchase.tOscMin9 = -10

        let trace = try fixture.technical.recalculate(
            stock: fixture.stock,
            plan: RecalculationPlan(
                technical: .none,
                simulation: .from(reversedSell.dateTime)
            )
        )

        XCTAssertEqual(reversedSell.simReversed, "S+")
        XCTAssertGreaterThan(reversedSell.simQtySell, 0)
        XCTAssertEqual(repurchase.simInvestAdded, -1)
        XCTAssertEqual(repurchase.simInvestTimes, 1)
        XCTAssertGreaterThan(repurchase.simQtyBuy, 0)
        XCTAssertFalse(repurchase.simMoneyLackedCumulative)
        XCTAssertFalse(fixture.stock.simMoneyLacked)
        XCTAssertEqual(trace.userActions.retained, 1)
        assertCompletedSimulationOnly(trace, fixture: fixture,
                                      dates: [reversedSell.dateTime, repurchase.dateTime])
    }

    func testBuyReversalIsRetainedOrClearedAgainstNormalBuy() async throws {
        let retainedFixture = try makeReplayReadyFixture(count: 2)
        let retainedTrades = try prepareNormalBuy(in: retainedFixture)
        retainedTrades[1].simReversed = "B-"
        let retainedTrace = try retainedFixture.technical.recalculate(
            stock: retainedFixture.stock,
            plan: RecalculationPlan(
                technical: .none,
                simulation: .from(retainedTrades[1].dateTime)
            )
        )
        XCTAssertEqual(retainedTrades[1].simReversed, "B-")
        XCTAssertEqual(retainedTrades[1].simQtyBuy, 0)
        XCTAssertEqual(retainedTrace.userActions.retained, 1)
        assertCompletedSimulationOnly(retainedTrace, fixture: retainedFixture,
                                      dates: [retainedTrades[1].dateTime])

        let redundantFixture = try makeReplayReadyFixture(count: 2)
        let redundantTrades = try prepareNormalBuy(in: redundantFixture)
        redundantTrades[1].simReversed = "B+"
        let redundantTrace = try redundantFixture.technical.recalculate(
            stock: redundantFixture.stock,
            plan: RecalculationPlan(
                technical: .none,
                simulation: .from(redundantTrades[1].dateTime)
            )
        )
        XCTAssertEqual(redundantTrades[1].simReversed, "")
        XCTAssertGreaterThan(redundantTrades[1].simQtyBuy, 0)
        XCTAssertEqual(redundantTrace.userActions.clearedRedundant, 1)
        assertCompletedSimulationOnly(redundantTrace, fixture: redundantFixture,
                                      dates: [redundantTrades[1].dateTime])
    }

    func testLiveIntentValidityAndManualReasonMatchFormalValidationMatrix() async throws {
        for held in [false, true] {
            let f = try makeReplayReadyFixture(count: 2)
            for reversal in ["B+", "B-", "S+", "S-"] {
                for investment in [-1.0, 0, 1] {
                    let rows = try held ? prepareHeldPosition(in: f, unitCost: 100) : prepareNormalBuy(in: f)
                    let row = rows[1]
                    func replay() throws {
                        _ = try f.technical.recalculate(stock: f.stock,
                            plan: .init(technical: .none, simulation: .from(row.dateTime)))
                    }
                    row.dataSource = "TWSE"; f.technical.liveMarketContext = nil
                    row.simReversed = reversal; row.simInvestByUser = investment
                    try replay()
                    let effectiveReversal = row.simReversed, effectiveInvestment = row.simInvestByUser
                    let formalQty = [row.simQtyBuy, row.simQtySell, row.simQtyInventory, row.simAmtBalance]
                    row.dataSource = "yahoo"
                    f.technical.liveMarketContext = .init(asOf: row.dateTime, previousTradingDay: rows[0].dateTime)
                    for _ in 0..<2 {
                        row.simReversed = reversal; row.simInvestByUser = investment
                        try replay()
                        XCTAssertEqual(row.simReversed, reversal)
                        XCTAssertEqual(row.simInvestByUser, investment)
                        XCTAssertEqual(row.simProvisionalEffectiveReversal, effectiveReversal)
                        XCTAssertEqual(row.simProvisionalEffectiveInvestment, effectiveInvestment)
                        XCTAssertEqual(row.reversalIsPending, effectiveReversal.isEmpty)
                        XCTAssertEqual(row.investmentIsPending, investment != 0 && effectiveInvestment == 0)
                        XCTAssertEqual([row.simQtyBuy, row.simQtySell, row.simQtyInventory, row.simAmtBalance], formalQty)
                    }
                    RecalculationInvalidation.manualInput(f.stock, from: row.dateTime)
                    try replay()
                    XCTAssertEqual(row.simReversed, effectiveReversal)
                    XCTAssertEqual(row.simInvestByUser, effectiveInvestment)
                    XCTAssertNil(f.stock.manualIntentValidationFrom)
                    XCTAssertFalse(row.reversalIsPending)
                    XCTAssertFalse(row.investmentIsPending)
                    // Official data uses the same normal validation without a user reason.
                    row.dataSource = "TWSE"; f.technical.liveMarketContext = nil
                    row.simReversed = reversal; row.simInvestByUser = investment
                    try replay()
                    XCTAssertEqual(row.simReversed, effectiveReversal)
                    XCTAssertEqual(row.simInvestByUser, effectiveInvestment)
                }
            }
        }
    }

    func testPendingLiveIntentCanBecomeEffectiveAndP10CannotDeleteIt() async throws {
        let f = try makeReplayReadyFixture(count: 2)
        let rows = try prepareHeldPosition(in: f, unitCost: 100)
        let row = rows[1]
        row.dataSource = "yahoo"; row.simReversed = "S+"
        f.technical.liveMarketContext = .init(asOf: row.dateTime, previousTradingDay: rows[0].dateTime)
        let originalPrice = row.priceClose
        row.priceClose *= 2
        let old = [row.tKdJ, row.tKdJZ125, row.tKdJZ250, row.tKdKZ125, row.tKdDZ125, row.tOscZ125, row.tOscZ250]
        row.tKdJ = 110; row.tKdJZ125 = 2; row.tKdJZ250 = 2
        row.tKdKZ125 = 2; row.tKdDZ125 = 2; row.tOscZ125 = 2; row.tOscZ250 = 2
        _ = try f.technical.recalculate(stock: f.stock, plan: .init(technical: .none, simulation: .from(row.dateTime)))
        XCTAssertTrue(row.reversalIsPending)
        XCTAssertEqual(row.reversalSymbol, "clock")
        XCTAssertTrue(row.reversalExplanation.values.contains { $0.contains("未生效") })
        row.priceClose = originalPrice
        row.tKdJ = old[0]; row.tKdJZ125 = old[1]; row.tKdJZ250 = old[2]
        row.tKdKZ125 = old[3]; row.tKdDZ125 = old[4]; row.tOscZ125 = old[5]; row.tOscZ250 = old[6]
        _ = try f.technical.recalculate(stock: f.stock, plan: .init(technical: .none, simulation: .from(row.dateTime)))
        XCTAssertEqual(row.simReversed, "S+")
        XCTAssertFalse(row.reversalIsPending)
        XCTAssertGreaterThan(row.simQtySell, 0)
        f.technical.runP10ForTesting([f.stock])
        XCTAssertEqual(row.simReversed, "S+")
        // Cancel is a saved explicit change, not a temporary scenario.
        let writer = SimulationInputWriter(context: f.context, technical: f.technical)
        XCTAssertTrue(try writer.toggleReversal(row))
        _ = try await f.technical.recoverOrMigrateRecalculationState(for: f.stock)
        XCTAssertEqual(row.simReversed, "")
        XCTAssertEqual(row.reversalSymbol, "circle")
    }

    func testPendingInvestmentIsVisibleAndExplicitCancelSurvivesNextQuote() async throws {
        let f = try makeReplayReadyFixture(count: 2)
        let rows = try prepareNormalBuy(in: f), row = rows[1]
        row.dataSource = "yahoo"; row.simInvestByUser = 1
        f.technical.liveMarketContext = .init(asOf: row.dateTime, previousTradingDay: rows[0].dateTime)
        _ = try f.technical.recalculate(stock: f.stock, plan: .init(technical: .none, simulation: .from(row.dateTime)))
        XCTAssertTrue(row.investmentIsPending)
        XCTAssertTrue(row.investmentExplanation.values.contains { $0.contains("未生效") })
        XCTAssertEqual(row.invested, row.simInvestAdded)
        let writer = SimulationInputWriter(context: f.context, technical: f.technical)
        XCTAssertTrue(try writer.toggleInvestment(row))
        _ = try await f.technical.recoverOrMigrateRecalculationState(for: f.stock)
        row.priceClose += 1
        _ = try f.technical.recalculate(stock: f.stock, plan: .init(technical: .none, simulation: .from(row.dateTime)))
        XCTAssertEqual(row.simInvestByUser, 0)
        XCTAssertFalse(row.investmentIsPending)
    }

    func testManualReasonSurvivesPartialReplayAndFinalSaveFailure() async throws {
        enum Failure: Error { case save }
        let f = try makeReplayReadyFixture(count: 3)
        let rows = try fixtureRows(in: f.context, for: f.stock, ascending: true)
        RecalculationInvalidation.manualInput(f.stock, from: rows[1].dateTime)
        try f.context.save()
        _ = try f.technical.recalculate(stock: f.stock,
            plan: .init(technical: .none, simulation: .from(rows[1].dateTime), simulationEnd: rows[1].dateTime))
        XCTAssertNotNil(f.stock.manualIntentValidationFrom)
        XCTAssertEqual(f.stock.simulationDirtyFrom, rows[2].dateTime)
        var saves = 0
        f.technical.recalculationSave = {
            saves += 1
            if saves == 2 { throw Failure.save }
            try f.context.save()
        }
        XCTAssertThrowsError(try f.technical.recalculate(stock: f.stock,
            plan: .init(technical: .none, simulation: .from(rows[2].dateTime))))
        XCTAssertNotNil(f.stock.manualIntentValidationFrom)
        XCTAssertNotNil(f.stock.simulationDirtyFrom)
        f.technical.recalculationSave = nil
        _ = try await f.technical.recoverOrMigrateRecalculationState(for: f.stock)
        XCTAssertNil(f.stock.manualIntentValidationFrom)
        XCTAssertNil(f.stock.simulationDirtyFrom)
    }

    func testNoInventoryClearsSellAndManualActionsAsInvalid() async throws {
        let fixture = try makeReplayReadyFixture(count: 2)
        let trades = try prepareNormalBuy(in: fixture)
        let trade = trades[1]
        trade.simReversed = "S-"
        trade.simInvestByUser = 1

        let trace = try fixture.technical.recalculate(
            stock: fixture.stock,
            plan: RecalculationPlan(
                technical: .none,
                simulation: .from(trade.dateTime)
            )
        )

        XCTAssertEqual(trade.simReversed, "")
        XCTAssertEqual(trade.simInvestByUser, 0)
        XCTAssertEqual(trace.userActions.clearedInvalid, 2)
        XCTAssertFalse(fixture.stock.simReversed)
        XCTAssertEqual(fixture.stock.simInvestUser, 0)
        assertCompletedSimulationOnly(trace, fixture: fixture, dates: [trade.dateTime])
    }

    func testP10KeepsManualSummaryBeyondIts251RowPriceWindow() async throws {
        let fixture = try makePreparedFixture(count: 320)
        try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())
        let trades = try fixtureRows(in: fixture.context, for: fixture.stock, ascending: true)
        trades[20].simReversed = "S-"
        trades[30].simInvestByUser = -1
        fixture.stock.rebuildUserActionSummary(from: trades)
        try fixture.context.save()
        for _ in 0..<2 {
            fixture.technical.runP10ForTesting([fixture.stock])
            XCTAssertEqual(trades[20].simReversed, "S-")
            XCTAssertEqual(trades[30].simInvestByUser, -1)
            XCTAssertTrue(fixture.stock.hasReversedTrade)
            XCTAssertEqual(fixture.stock.simInvestUser, 1)
        }
    }

    func testProductionP10ReusesUnchangedIntradayInputsAndRejectsCloseWithoutChangingFormalResults() async throws {
        let fixture = try makeFixture()
        let trade = try XCTUnwrap(Trade.last(in: fixture.context, for: fixture.stock))
        let now = twDateTime.calendar.date(bySettingHour: 10, minute: 0, second: 0, of: trade.dateTime)!
        trade.dateTime = now
        trade.dataSource = "yahoo"
        fixture.technical.liveMarketContext = .init(asOf: now, previousTradingDay: twDateTime.startOfDay(date(318)))
        try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())
        XCTAssertFalse(fixture.technical.hasPendingDataRecalculation(in: [fixture.stock]))
        let before = snapshot(trade)
        fixture.technical.refreshLivePriceScenarios([fixture.stock], asOf: now)
        XCTAssertEqual(fixture.technical.p10ExecutionCount, 1)
        assertEqual(snapshot(trade), before)
        fixture.technical.refreshLivePriceScenarios([fixture.stock], asOf: now.addingTimeInterval(60))
        XCTAssertEqual(fixture.technical.p10ExecutionCount, 1, "The same quote/dependencies reuse P10 even when there is no suggestion")
        assertEqual(snapshot(trade), before)
        // Stored scenario styling expires without waiting for a download or reset.
        fixture.stock.p10Action = "賣"
        fixture.stock.p10Date = trade.date
        let expiredColor = trade.color(.ruleB, asOf: twDateTime.time1330(now))
        fixture.stock.p10Reset()
        XCTAssertEqual(expiredColor, trade.color(.ruleB, asOf: twDateTime.time1330(now)))
        fixture.technical.refreshLivePriceScenarios([fixture.stock], asOf: twDateTime.time1330(now))
        XCTAssertEqual(fixture.technical.p10ExecutionCount, 1)
        XCTAssertNil(fixture.stock.p10Date)
        assertEqual(snapshot(trade), before)
        trade.dataSource = "TWSE"
        try fixture.context.save()
        fixture.technical.refreshLivePriceScenarios([fixture.stock], asOf: now)
        XCTAssertEqual(fixture.technical.p10ExecutionCount, 1)
    }

    func testScenarioTailAcrossDifferentIntradayQuotesAndHistoricalCorrection() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Keep the isolated store until the runner exits: SwiftData may still
        // have SQLite files open during XCTest teardown.
        let f = try makeFixture(storeURL: dir.appendingPathComponent("scenario.store"))
        let rows = try Trade.fetchCalculationWindow(in: f.context, for: f.stock)
        let live = try XCTUnwrap(rows.last)
        let start = f.stock.effectiveSimulationStart
        let now = calendar.date(bySettingHour: 10, minute: 0, second: 0, of: live.dateTime)!
        live.dateTime = now
        live.dataSource = "yahoo"
        try f.context.save()
        let ledger = UpdateWorkLedger.shared(in: f.context)
        ledger.refresh()
        let first = try ledger.scenarioRows(for: f.stock, quote: live, asOf: now)
        XCTAssertEqual(first.map(\.persistentModelID), Array(rows.suffix(251)).map(\.persistentModelID))
        XCTAssertEqual(f.stock.effectiveSimulationStart, start)
        XCTAssertEqual(ledger.scenarioTailReads, 1)
        live.dateTime = now.addingTimeInterval(60)
        live.priceClose += 0.5
        try f.context.save()
        ledger.refresh()
        let second = try ledger.scenarioRows(for: f.stock, quote: live, asOf: live.dateTime)
        XCTAssertEqual(second.map(\.persistentModelID), first.map(\.persistentModelID))
        XCTAssertEqual(second.last?.priceClose, live.priceClose)
        XCTAssertEqual(ledger.scenarioTailReads, 1)
        XCTAssertEqual(ledger.scenarioTailHits, 1)

        let old = try XCTUnwrap(first.dropLast().last)
        let other = ModelContext(f.container)
        other.autosaveEnabled = false
        let edited = try XCTUnwrap(other.model(for: old.persistentModelID) as? Trade)
        edited.priceClose = 0
        try other.save()
        // Force the event to be consumed by the context owning the cache.
        ledger.refresh()
        let afterCorrection = try ledger.scenarioRows(for: f.stock, quote: live, asOf: live.dateTime)
        XCTAssertEqual(afterCorrection.count, 251)
        XCTAssertFalse(afterCorrection.contains { $0.persistentModelID == edited.persistentModelID })
        XCTAssertEqual(ledger.scenarioTailReads, 2)
        XCTAssertEqual(ledger.scenarioTailHits, 1)

        let tomorrow = calendar.date(byAdding: .day, value: 1, to: now)!
        _ = try ledger.scenarioRows(for: f.stock, quote: live, asOf: tomorrow)
        XCTAssertEqual(ledger.scenarioTailReads, 3)
        XCTAssertEqual(ledger.scenarioTailHits, 1)
    }

    func testChangedIntradayQuoteRerunsP10WithSameSavedHistory() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Keep the isolated store until the runner exits: SwiftData may still
        // have SQLite files open during XCTest teardown.
        let f = try makeFixture(storeURL: dir.appendingPathComponent("realtime.store"))
        let oracle = try makeFixture(storeURL: dir.appendingPathComponent("reference.store"))
        let quote = try XCTUnwrap(Trade.last(in: f.context, for: f.stock))
        let reference = try XCTUnwrap(Trade.last(in: oracle.context, for: oracle.stock))
        let now = calendar.date(bySettingHour: 10, minute: 0, second: 0, of: quote.dateTime)!
        quote.dateTime = now
        quote.dataSource = "yahoo"
        f.technical.liveMarketContext = .init(asOf: now, previousTradingDay: twDateTime.startOfDay(date(318)))
        try f.technical.recalculate(stock: f.stock, plan: fullPlan())
        reference.dateTime = now
        reference.dataSource = "yahoo"
        oracle.technical.liveMarketContext = f.technical.liveMarketContext
        try oracle.technical.recalculate(stock: oracle.stock, plan: fullPlan())
        let reads = OfficialPriceReadSession(context: f.context)
        _ = try reads.stockTrades(f.stock)
        f.technical.refreshLivePriceScenarios([f.stock], asOf: now, readSession: reads)
        let ledger = UpdateWorkLedger.shared(in: f.context)
        XCTAssertEqual(f.technical.p10ExecutionCount, 1)
        XCTAssertEqual(ledger.scenarioWindowReuses, 1)
        XCTAssertEqual(ledger.scenarioTailReads, 0)

        quote.dateTime = now.addingTimeInterval(60)
        quote.priceClose = (quote.priceHigh + quote.priceClose) / 2
        let trace = try f.technical.recalculate(stock: f.stock, plan: .init(
            technical: .from(quote.dateTime), simulation: .none))
        XCTAssertEqual(trace.simulationDates, [quote.dateTime])
        let actual = snapshot(quote)
        f.technical.refreshLivePriceScenarios([f.stock], asOf: quote.dateTime)
        XCTAssertEqual(f.technical.p10ExecutionCount, 2)
        XCTAssertEqual(ledger.scenarioTailHits, 1)
        XCTAssertEqual(ledger.scenarioTailReads, 0)
        assertEqual(snapshot(quote), actual)

        reference.dateTime = quote.dateTime
        reference.priceClose = quote.priceClose
        _ = try oracle.technical.recalculate(stock: oracle.stock, plan: .init(
            technical: .from(reference.dateTime), simulation: .none))
        oracle.technical.refreshLivePriceScenarios([oracle.stock], asOf: reference.dateTime)
        XCTAssertEqual(UpdateWorkLedger.shared(in: oracle.context).scenarioTailReads, 1)
        assertEqual(snapshot(quote), snapshot(reference))
        XCTAssertEqual(f.stock.p10Date, oracle.stock.p10Date)
        XCTAssertEqual(f.stock.p10Action, oracle.stock.p10Action)
        XCTAssertEqual(f.stock.p10L, oracle.stock.p10L)
        XCTAssertEqual(f.stock.p10H, oracle.stock.p10H)
        XCTAssertEqual(f.stock.p10Rule, oracle.stock.p10Rule)
    }

    func testP10WhatIfPricesRestoreTheSameActualStateAsOneRealPriceReplay() async throws {
        let p10Fixture = try makeFixture()
        let oracleFixture = try makeFixture()
        try p10Fixture.technical.recalculate(stock: p10Fixture.stock, plan: fullPlan())
        try oracleFixture.technical.recalculate(stock: oracleFixture.stock, plan: fullPlan())
        let p10Trades = try fixtureRows(
            in: p10Fixture.context,
            for: p10Fixture.stock,
            ascending: true
        )
        let oracleTrades = try fixtureRows(
            in: oracleFixture.context,
            for: oracleFixture.stock,
            ascending: true
        )
        let p10Trade = p10Trades.last!
        let oracleTrade = oracleTrades.last!
        let reversal: String
        if p10Trade.simQtySell > 0 {
            reversal = "S-"
        } else if p10Trade.simQtyBuy > 0 {
            reversal = "B-"
        } else if p10Trade.simQtyInventory > 0 {
            reversal = "S+"
        } else {
            reversal = "B+"
        }
        p10Trade.simReversed = reversal
        oracleTrade.simReversed = reversal
        let formalPricePath = pricePathSnapshot(p10Trade)

        p10Fixture.technical.runP10ForTesting([p10Fixture.stock])
        XCTAssertEqual(pricePathSnapshot(p10Trade), formalPricePath)
        p10Fixture.technical.runP10ForTesting([p10Fixture.stock])
        XCTAssertEqual(pricePathSnapshot(p10Trade), formalPricePath)
        _ = try oracleFixture.technical.recalculate(
            stock: oracleFixture.stock,
            plan: RecalculationPlan(
                technical: .from(oracleTrade.dateTime),
                simulation: .from(oracleTrade.dateTime)
            )
        )

        assertEqual(snapshot(p10Trade), snapshot(oracleTrade))
        XCTAssertEqual(p10Fixture.stock.simReversed, oracleFixture.stock.simReversed)
        XCTAssertEqual(p10Fixture.stock.simInvestUser, oracleFixture.stock.simInvestUser)
    }

    func testP10RestoresNarrowQuoteRangeAndOscillatorAfterRepeatedTrials() async throws {
        let fixture = try makeFixture()
        let trade = try XCTUnwrap(Trade.last(in: fixture.context, for: fixture.stock))
        // Both trial directions exceed the real day's range. The old fixture's
        // wide range hid the high/low mutations performed by tUpdate.
        trade.priceOpen = trade.priceClose
        trade.priceHigh = trade.priceClose
        trade.priceLow = trade.priceClose
        try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())
        let price = trade.priceClose
        let formal = snapshot(trade)
        let oscillator = [trade.tOsc, trade.tOscEma12, trade.tOscEma26,
                          trade.tOscMacd9, trade.tOscMin9, trade.tOscMax9,
                          trade.tOscZ125, trade.tOscZ250]
        for _ in 0..<2 {
            fixture.technical.runP10ForTesting([fixture.stock])
            XCTAssertEqual(trade.priceClose, price)
            XCTAssertEqual(trade.priceHigh, price)
            XCTAssertEqual(trade.priceLow, price)
            XCTAssertEqual([trade.tOsc, trade.tOscEma12, trade.tOscEma26,
                            trade.tOscMacd9, trade.tOscMin9, trade.tOscMax9,
                            trade.tOscZ125, trade.tOscZ250], oscillator)
            assertEqual(snapshot(trade), formal)
        }
    }

    func testSimulationRollingContextSeedsLossCutBeyondTechnicalWindow() async throws {
        let fixture = try makePreparedFixture(count: 320)
        let trades = try fixtureRows(
            in: fixture.context,
            for: fixture.stock,
            ascending: true
        )
        let oldLossSale = trades[20]
        oldLossSale.simQtySell = 1
        oldLossSale.simAmtRoi = -10
        oldLossSale.simReversed = ""
        try fixture.context.save()

        let fullReplay = ReplayRollingContext.seeded(before: 319, in: trades)
        let singleDay = try ReplayRollingContext.seeded(
            before: trades[319].dateTime,
            for: fixture.stock,
            in: fixture.context
        )
        let technicalWindow = Array(trades.suffix(251))
        let limitedSeed = ReplayRollingContext.seeded(
            before: technicalWindow.count - 1,
            in: technicalWindow
        )

        XCTAssertEqual(fullReplay.simulation.gradeLossCutPenaltyLevel, 1)
        XCTAssertEqual(singleDay.simulation.gradeLossCutPenaltyLevel, 1)
        XCTAssertEqual(limitedSeed.simulation.gradeLossCutPenaltyLevel, 0)
    }

    func testSimulationRollingContextUpdatesOnlyForAutomaticNonzeroSales() async throws {
        let fixture = try makePreparedFixture(count: 4)
        let trades = try fixtureRows(
            in: fixture.context,
            for: fixture.stock,
            ascending: true
        )
        var rollingContext = ReplayRollingContext.seeded(before: 0, in: trades)

        trades[0].simQtySell = 1
        trades[0].simAmtRoi = -5
        rollingContext.simulation.update(after: trades[0])
        XCTAssertEqual(rollingContext.simulation.gradeLossCutPenaltyLevel, 1)

        trades[1].simQtySell = 1
        trades[1].simAmtRoi = 8
        trades[1].simReversed = "S+"
        rollingContext.simulation.update(after: trades[1])
        XCTAssertEqual(rollingContext.simulation.gradeLossCutPenaltyLevel, 1)

        trades[2].simQtySell = 1
        trades[2].simAmtRoi = 0
        rollingContext.simulation.update(after: trades[2])
        XCTAssertEqual(rollingContext.simulation.gradeLossCutPenaltyLevel, 1)

        trades[3].simQtySell = 1
        trades[3].simAmtRoi = 5
        rollingContext.simulation.update(after: trades[3])
        XCTAssertEqual(rollingContext.simulation.gradeLossCutPenaltyLevel, 0)
    }

    func testSimulationRollingContextSeedsRecentInvestmentWithExactTradingDayBoundary() async throws {
        let fixture = try makePreparedFixture(count: 80)
        let trades = try fixtureRows(
            in: fixture.context,
            for: fixture.stock,
            ascending: true
        )
        trades[20].simInvestAdded = 1
        trades[20].simDays = 2
        for index in 21..<80 {
            trades[index].simDays = Double(index - 18)
        }
        try fixture.context.save()

        let fullReplay = ReplayRollingContext.seeded(before: 80, in: trades)
        let singleDay = try ReplayRollingContext.seeded(
            before: trades[79].dateTime.addingTimeInterval(1),
            for: fixture.stock,
            in: fixture.context
        )

        XCTAssertEqual(fullReplay.simulation.tradingDaysSinceLastInvestment, 59)
        XCTAssertEqual(singleDay.simulation.tradingDaysSinceLastInvestment, 59)
        XCTAssertFalse(fullReplay.simulation.hasNoInvestment(inPreviousTradingDays: 60))
        XCTAssertTrue(fullReplay.simulation.hasNoInvestment(inPreviousTradingDays: 59))
    }

    func testSimulationRollingContextUpdatesInvestmentAndResetsAtNewHoldingCycle() async throws {
        let fixture = try makePreparedFixture(count: 4)
        let trades = try fixtureRows(
            in: fixture.context,
            for: fixture.stock,
            ascending: true
        )
        var context = SimulationRollingContext()

        trades[0].simInvestByUser = 1
        trades[0].simDays = 3
        context.update(after: trades[0])
        XCTAssertEqual(context.tradingDaysSinceLastInvestment, 0)

        trades[1].simDays = 4
        context.update(after: trades[1])
        XCTAssertEqual(context.tradingDaysSinceLastInvestment, 1)

        trades[2].simInvestAdded = 1
        trades[2].simInvestByUser = -1
        trades[2].simDays = 5
        context.update(after: trades[2])
        XCTAssertEqual(context.tradingDaysSinceLastInvestment, 2)

        trades[3].simDays = 1
        context.update(after: trades[3])
        XCTAssertNil(context.tradingDaysSinceLastInvestment)
    }

    func testSimulationRollingContextSeedsWorseningBoundaryBeyondTechnicalWindow() async throws {
        let fixture = try makePreparedFixture(count: 320)
        let trades = try fixtureRows(
            in: fixture.context,
            for: fixture.stock,
            ascending: true
        )
        trades[20].simFitTrendPhaseRaw = StrategyFitTrendPhase.worseningConfirmedSeekingBottom.rawValue
        try fixture.context.save()

        let fullReplay = ReplayRollingContext.seeded(before: 319, in: trades)
        let singleDay = try ReplayRollingContext.seeded(
            before: trades[319].dateTime,
            for: fixture.stock,
            in: fixture.context
        )
        let technicalWindow = Array(trades.suffix(251))
        let limitedSeed = ReplayRollingContext.seeded(
            before: technicalWindow.count - 1,
            in: technicalWindow
        )

        XCTAssertEqual(fullReplay.simulation.lastWorseningBoundary, .confirmed)
        XCTAssertEqual(singleDay.simulation.lastWorseningBoundary, .confirmed)
        XCTAssertNil(limitedSeed.simulation.lastWorseningBoundary)
        XCTAssertEqual(
            singleDay.simulation.lP10RecoveryBuyBonus(
                decisionPhase: .neutral,
                observationCount: StrategyFitTrendClassifier.minimumObservationCount
            ),
            1
        )
    }

    func testSimulationRollingContextRetainsLatestWorseningBoundary() async throws {
        let fixture = try makePreparedFixture(count: 3)
        let trades = try fixtureRows(
            in: fixture.context,
            for: fixture.stock,
            ascending: true
        )
        var context = SimulationRollingContext()

        trades[0].simFitTrendPhaseRaw = StrategyFitTrendPhase.worseningConfirmedRebounding.rawValue
        context.update(after: trades[0])
        XCTAssertEqual(context.lastWorseningBoundary, .confirmed)

        trades[1].simFitTrendPhaseRaw = StrategyFitTrendPhase.neutral.rawValue
        context.update(after: trades[1])
        XCTAssertEqual(context.lastWorseningBoundary, .confirmed)
        XCTAssertEqual(
            context.lP10RecoveryBuyBonus(
                decisionPhase: .worseningConfirmedRebounding,
                observationCount: StrategyFitTrendClassifier.minimumObservationCount
            ),
            0
        )

        trades[2].simFitTrendPhaseRaw = StrategyFitTrendPhase.worseningWarning.rawValue
        context.update(after: trades[2])
        XCTAssertEqual(context.lastWorseningBoundary, .warning)
        XCTAssertEqual(
            context.lP10RecoveryBuyBonus(
                decisionPhase: .neutral,
                observationCount: StrategyFitTrendClassifier.minimumObservationCount
            ),
            0
        )
    }

    func testReplayRollingContextForkDoesNotMutateFormalPrestate() async throws {
        let fixture = try makePreparedFixture(count: 2)
        let trades = try fixtureRows(
            in: fixture.context,
            for: fixture.stock,
            ascending: true
        )
        let formal = ReplayRollingContext.seeded(before: 0, in: trades)
        var scenario = formal.fork()
        trades[0].simQtySell = 1
        trades[0].simAmtRoi = -5

        scenario.simulation.update(after: trades[0])

        XCTAssertEqual(scenario.simulation.gradeLossCutPenaltyLevel, 1)
        XCTAssertEqual(formal.simulation.gradeLossCutPenaltyLevel, 0)
    }

    func testExistingS32StorePerformsFullCurrentMigrationAndRevalidatesUserActions() async throws {
        let fixture = try makeFixture()
        try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())
        let trades = try fixtureRows(in: fixture.context, for: fixture.stock, ascending: true)
        fixture.stock.simulationStateVersion = 32
        // Model a legacy row containing both reversal and manual-investment
        // inputs. Migration must retain only the intent that still applies.
        trades[261].simReversed = "B+"
        trades[261].simInvestByUser = 1
        try fixture.context.save()

        var progressMessages: [String] = []
        let actions = try await fixture.technical.recoverOrMigrateRecalculationState(for: fixture.stock) {
            progressMessages.append($0)
        }

        XCTAssertEqual(fixture.technical.lastRecalculationTrace.simulationDates, (260..<320).map(date))
        XCTAssertEqual(
            "S\(fixture.stock.simulationStateVersion)",
            Technical.simulationRuleVersion
        )
        XCTAssertTrue(trades.contains { $0.simFitTrendPhaseExtreme != nil })
        XCTAssertEqual(trades[261].simReversed, "")
        XCTAssertEqual(trades[261].simInvestByUser, 1)
        XCTAssertEqual(actions.retained, 1)
        XCTAssertEqual(actions.clearedInvalid, 1)
        XCTAssertEqual(
            progressMessages,
            ["正在套用新版模擬規則（S32 → \(Technical.simulationRuleVersion)）", "可用範圍重算完成"]
        )
    }

    func testExistingS40StorePerformsFullCurrentMigrationAndRevalidatesUserActions() async throws {
        let fixture = try makeFixture()
        try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())
        let trades = try fixtureRows(in: fixture.context, for: fixture.stock, ascending: true)
        fixture.stock.simulationStateVersion = 40
        // Model a legacy row containing both reversal and manual-investment
        // inputs. Migration must retain only the intent that still applies.
        trades[261].simReversed = "B+"
        trades[261].simInvestByUser = 1
        try fixture.context.save()

        var progressMessages: [String] = []
        let actions = try await fixture.technical.recoverOrMigrateRecalculationState(for: fixture.stock) {
            progressMessages.append($0)
        }

        XCTAssertEqual(fixture.technical.lastRecalculationTrace.simulationDates, (260..<320).map(date))
        XCTAssertTrue(fixture.technical.lastRecalculationTrace.technicalDates.isEmpty)
        XCTAssertEqual(
            "S\(fixture.stock.simulationStateVersion)",
            Technical.simulationRuleVersion
        )
        XCTAssertTrue(trades.contains { $0.simFitTrendPhaseExtreme != nil })
        XCTAssertEqual(trades[261].simReversed, "")
        XCTAssertEqual(trades[261].simInvestByUser, 1)
        XCTAssertEqual(actions.retained, 1)
        XCTAssertEqual(actions.clearedInvalid, 1)
        XCTAssertEqual(
            progressMessages,
            ["正在套用新版模擬規則（S40 → \(Technical.simulationRuleVersion)）", "可用範圍重算完成"]
        )
    }

    func testExistingS62StorePerformsFullCurrentMigrationAndRevalidatesUserActions() async throws {
        try await checkPersistedPriorSimulationMigration(version: 62, warningFormat: 5)
    }

    func testExistingS63StorePerformsFullCurrentMigrationAndRevalidatesUserActions() async throws {
        try await checkPersistedPriorSimulationMigration(version: 63, warningFormat: 6)
    }

    func testCurrentTechnicalWithS64MigratesOnlySimulation() async throws {
        try await checkPersistedPriorSimulationMigration(version: 64, warningFormat: 6)
    }

    private func checkPersistedPriorSimulationMigration(version: Int, warningFormat: Int) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("s\(version).store")
        func persistLegacyFixture() throws {
            let fixture = try makeFixture(storeURL: url)
            try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())
            let trades = try fixtureRows(in: fixture.context, for: fixture.stock, ascending: true)
            // Explicitly write an old payload rather than relabel current warning state.
            for trade in trades {
                if let data = trade.simAnnualWarningData,
                   var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    object["formatVersion"] = warningFormat; object["dataRules"] = "\(Technical.technicalRuleVersion)/S\(version)"
                    if warningFormat < 6 { object.removeValue(forKey: "continuation") }
                    trade.simAnnualWarningData = try JSONSerialization.data(withJSONObject: object)
                }
            }
            // This fixture models the persisted prior-version migration contract; historical
            // strategy equivalence is covered by the frozen Baseline replays.
            fixture.stock.simulationStateVersion = version
            trades[261].simReversed = "B+"
            trades[261].simInvestByUser = 1
            try fixture.context.save()
        }
        try persistLegacyFixture()
        let schema = Schema([Stock.self, Trade.self, MarketDay.self])
        let container = try ModelContainer(for: schema,
            configurations: ModelConfiguration(schema: schema, url: url))
        let context = ModelContext(container)
        let stock = try XCTUnwrap(Stock.fetch(in: context).first)
        let fixture = Fixture(container: container, context: context, stock: stock, technical: Technical(modelContext: context))
        XCTAssertEqual(stock.simulationStateVersion, version)
        XCTAssertEqual("T\(stock.technicalStateVersion)", Technical.technicalRuleVersion)
        let trades = try fixtureRows(in: context, for: stock, ascending: true)
        XCTAssertEqual(trades.count, 320)
        XCTAssertEqual(trades[261].simInvestByUser, 1)
        XCTAssertEqual(trades[261].simReversed, "B+")
        XCTAssertTrue(trades.allSatisfy { AnnualWarningPersistence.decode($0) == nil })
        let technicalBefore = trades.map { snapshot($0).technical }

        var progressMessages: [String] = []
        let actions = try await fixture.technical.recoverOrMigrateRecalculationState(for: fixture.stock) {
            progressMessages.append($0)
        }

        XCTAssertEqual(fixture.technical.lastRecalculationTrace.simulationDates, (260..<320).map(date))
        XCTAssertTrue(fixture.technical.lastRecalculationTrace.technicalDates.isEmpty)
        XCTAssertEqual(
            "S\(fixture.stock.simulationStateVersion)",
            Technical.simulationRuleVersion
        )
        XCTAssertTrue(trades.contains { $0.simFitTrendPhaseExtreme != nil })
        XCTAssertEqual(trades[261].simReversed, "")
        XCTAssertEqual(trades[261].simInvestByUser, 1)
        XCTAssertEqual(actions.retained, 1)
        XCTAssertEqual(actions.clearedInvalid, 1)
        XCTAssertEqual(trades.map { snapshot($0).technical }, technicalBefore)
        try context.save()
        let reopened = try ModelContainer(for: schema,
            configurations: ModelConfiguration(schema: schema, url: url))
        let migrated = try XCTUnwrap(Stock.fetch(in: reopened.mainContext).first)
        XCTAssertEqual("S\(migrated.simulationStateVersion)", Technical.simulationRuleVersion)
        XCTAssertEqual("T\(migrated.technicalStateVersion)", Technical.technicalRuleVersion)
        let savedTrades = try fixtureRows(in: reopened.mainContext, for: migrated, ascending: true)
        XCTAssertEqual(savedTrades.count, 320)
        XCTAssertTrue(savedTrades.filter { !$0.isBeforeSimulationStart }.allSatisfy { AnnualWarningPersistence.decode($0) != nil })
        XCTAssertEqual(savedTrades[261].simInvestByUser, 1)
        XCTAssertEqual(savedTrades[261].simReversed, "")
        XCTAssertEqual(savedTrades.map { snapshot($0).technical }, technicalBefore)
        XCTAssertEqual(
            progressMessages,
            ["正在套用新版模擬規則（S\(version) → \(Technical.simulationRuleVersion)）", "可用範圍重算完成"]
        )
    }

    func testPersistedT3S64RebuildsVisibleTAndDependentSDespiteOldCompletionFlags() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("t3s64.store")
        func savePriorVersion() throws {
            let fixture = try makeFixture(storeURL: url)
            _ = try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())
            let rows = try fixtureRows(in: fixture.context, for: fixture.stock, ascending: true)
            fixture.stock.technicalStateVersion = 3
            fixture.stock.simulationStateVersion = 64
            for row in rows {
                row.tUpdated = true; row.simUpdated = true
                row.tKdK = 999
            }
            rows[261].simReversed = "B+"; rows[261].simInvestByUser = 1
            try fixture.context.save()
        }
        try savePriorVersion()
        let schema = Schema([Stock.self, Trade.self, MarketDay.self])
        let container = try ModelContainer(for: schema,
            configurations: ModelConfiguration(schema: schema, url: url))
        defer { withExtendedLifetime(container) {} }
        let context = ModelContext(container)
        let stock = try XCTUnwrap(Stock.fetchAll(in: context).first)
        let technical = Technical(modelContext: context)
        let actions = try await technical.recoverOrMigrateRecalculationState(for: stock)
        XCTAssertEqual(technical.lastRecalculationTrace.technicalDates, (0..<320).map(date))
        XCTAssertEqual(technical.lastRecalculationTrace.simulationDates, (260..<320).map(date))
        XCTAssertEqual(stock.technicalStateVersion, 4)
        XCTAssertEqual(stock.simulationStateVersion, 65)
        XCTAssertNil(stock.technicalDirtyFrom); XCTAssertNil(stock.simulationDirtyFrom)
        let rows = try Trade.fetchCalculationWindow(in: context, for: stock)
        XCTAssertTrue(rows.allSatisfy { $0.tKdK != 999 })
        XCTAssertEqual(rows[261].simInvestByUser, 1)
        XCTAssertEqual(rows[261].simReversed, "")
        XCTAssertEqual(actions.retained, 1); XCTAssertEqual(actions.clearedInvalid, 1)
        XCTAssertTrue(rows.filter { !$0.isBeforeSimulationStart }.allSatisfy {
            AnnualWarningPersistence.decode($0) != nil
        })
    }

    func testPendingMigrationWarningCountsEachStoredUserIntent() async throws {
        let fixture = try makePreparedFixture(count: 20, simulationStartIndex: 10)
        let trades = try fixtureRows(
            in: fixture.context,
            for: fixture.stock,
            ascending: true
        )
        fixture.stock.technicalStateVersion = 2
        fixture.stock.simulationStateVersion = 9
        trades[12].simReversed = "S+"
        trades[12].simInvestByUser = 1

        let pending = fixture.technical.pendingMigrationUserActions(in: [fixture.stock])

        XCTAssertEqual(pending.stocks, 1)
        XCTAssertEqual(pending.actions, 2)
    }

    func testYahooAndP10CannotRunBeforeRequiredDataRuleMigration() async throws {
        let fixture = try makeFixture()
        try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())
        fixture.stock.simulationStateVersion = 9
        let trades = try fixtureRows(
            in: fixture.context,
            for: fixture.stock,
            ascending: true
        )
        let lastTrade = trades.last!
        let before = snapshot(lastTrade)
        var migrationRequests = 0
        fixture.technical.requiredDataRuleMigrationRequest = { stocks in
            migrationRequests += stocks.count
        }

        let yahoo = await fixture.technical.updateYahooPrices(stocks: [fixture.stock])
        fixture.technical.runP10ForTesting([fixture.stock])

        XCTAssertEqual(yahoo.requestedStocks, 0)
        XCTAssertEqual(migrationRequests, 2)
        XCTAssertEqual(fixture.stock.simulationStateVersion, 9)
        assertEqual(snapshot(lastTrade), before)
    }

    func testMigrationWarningPreemptsAnExistingLegacyOperation() async throws {
        let fixture = try makePreparedFixture(count: 20, simulationStartIndex: 10)
        fixture.stock.technicalStateVersion = 2
        fixture.stock.simulationStateVersion = 9
        let trades = try fixtureRows(
            in: fixture.context,
            for: fixture.stock,
            ascending: true
        )
        trades[12].simReversed = "S+"
        let ui = uiObject(modelContext: fixture.context)
        ui.runningMsg = "舊即時作業仍在執行"

        ui.startDailyPriceUpdate(stocks: [fixture.stock])

        guard let alert = ui.simulationMigrationAlert else {
            return XCTFail("S9 人工操作必須先顯示不可取消的遷移警告")
        }
        switch alert.kind {
        case .warning:
            break
        case .result:
            XCTFail("遷移尚未執行，不應先顯示完成結果")
        }
        XCTAssertEqual(fixture.stock.simulationStateVersion, 9)
    }

    func testMigrationWarningPreemptsCatalogSearchDeferral() async throws {
        let fixture = try makePreparedFixture(count: 20, simulationStartIndex: 10)
        fixture.stock.technicalStateVersion = 2
        fixture.stock.simulationStateVersion = 9
        let trades = try fixtureRows(
            in: fixture.context,
            for: fixture.stock,
            ascending: true
        )
        trades[12].simReversed = "S+"
        let ui = uiObject(modelContext: fixture.context)
        ui.catalogSearchDidBegin()

        ui.startDailyPriceUpdate(
            stocks: [fixture.stock],
            deferWhileSearching: true
        )

        guard let alert = ui.simulationMigrationAlert else {
            return XCTFail("搜尋狀態不得延後或隱藏必要的遷移警告")
        }
        switch alert.kind {
        case .warning:
            break
        case .result:
            XCTFail("遷移尚未執行，不應先顯示完成結果")
        }
        XCTAssertEqual(fixture.stock.simulationStateVersion, 9)
    }

    func testSingleStockMigrationEntryWarnsForUserActionsInWholeGroup() async throws {
        let fixture = try makePreparedFixture(count: 20, simulationStartIndex: 10)
        fixture.stock.technicalStateVersion = 2
        fixture.stock.simulationStateVersion = 9

        let other = Stock(
            sId: "OTHER",
            sName: "另一檔",
            group: fixture.stock.group,
            dateFirst: fixture.stock.dateFirst,
            dateStart: fixture.stock.dateStart,
            simInvestAuto: fixture.stock.simInvestAuto,
            simMoneyBase: fixture.stock.simMoneyBase
        )
        fixture.context.insert(other)
        let otherTrade = Trade(
            stock: other,
            dateTime: twDateTime.time1330(fixture.stock.dateStart),
            dataSource: "TWSE"
        )
        otherTrade.priceOpen = 70
        otherTrade.priceHigh = 71
        otherTrade.priceLow = 69
        otherTrade.priceClose = 70
        otherTrade.volumeClose = 800
        otherTrade.simInvestByUser = 1
        fixture.context.insert(otherTrade)
        try insertPreparationHistory(for: other, in: fixture.context)
        try fixture.context.save()

        let ui = uiObject(modelContext: fixture.context)
        ui.startDailyPriceUpdate(stocks: [fixture.stock])

        guard let alert = ui.simulationMigrationAlert else {
            return XCTFail("單股入口擴張為全股群遷移前，必須先警告其他股票的人工操作")
        }
        switch alert.kind {
        case .warning:
            XCTAssertTrue(alert.message.contains("1 檔股票共有 1 筆人工操作"))
        case .result:
            XCTFail("尚未確認，不應開始全股群遷移")
        }
        XCTAssertFalse(ui.isUpdatingPrices)
        XCTAssertEqual(fixture.stock.simulationStateVersion, 9)
    }

    func testRootMigrationEntryFetchesGroupedStocksWithoutListLifecycle() async throws {
        let fixture = try makePreparedFixture(count: 20, simulationStartIndex: 10)
        fixture.stock.technicalStateVersion = 2
        fixture.stock.simulationStateVersion = 9
        let trades = try fixtureRows(
            in: fixture.context,
            for: fixture.stock,
            ascending: true
        )
        trades[12].simInvestByUser = 1
        let ui = uiObject(modelContext: fixture.context)

        XCTAssertTrue(ui.startRequiredDataRuleMigrationIfNeeded())
        XCTAssertNotNil(ui.simulationMigrationAlert)
        XCTAssertEqual(fixture.stock.simulationStateVersion, 9)
    }

    func testRepeatedMigrationEntriesKeepTheVisibleWarningIdentity() async throws {
        let fixture = try makePreparedFixture(count: 20, simulationStartIndex: 10)
        fixture.stock.simulationStateVersion = 9
        let trades = try fixtureRows(in: fixture.context, for: fixture.stock, ascending: true)
        trades[12].simInvestByUser = 1
        let ui = uiObject(modelContext: fixture.context)

        XCTAssertTrue(ui.startRequiredDataRuleMigrationIfNeeded())
        let original = try XCTUnwrap(ui.simulationMigrationAlert)
        var publicationCount = 0
        let observation = ui.$simulationMigrationAlert.sink { _ in publicationCount += 1 }
        defer { observation.cancel() }

        ui.startDailyPriceUpdate(stocks: [fixture.stock], deferWhileSearching: true)
        XCTAssertTrue(ui.startRequiredDataRuleMigrationIfNeeded())
        ui.startDailyPriceUpdate(stocks: [fixture.stock], ensureFollowUpIfBusy: true)

        XCTAssertEqual(ui.simulationMigrationAlert?.id, original.id)
        XCTAssertEqual(ui.simulationMigrationAlert?.message, original.message)
        XCTAssertEqual(publicationCount, 1, "重複入口不得重新發布相同警告")
        XCTAssertFalse(ui.isUpdatingPrices)
        XCTAssertEqual(fixture.stock.simulationStateVersion, 9)
        XCTAssertEqual(trades[12].simInvestByUser, 1)
    }

    func testMigrationWarningCanReturnAfterPresentationIsClearedWithoutConfirmation() async throws {
        let fixture = try makePreparedFixture(count: 20, simulationStartIndex: 10)
        fixture.stock.simulationStateVersion = 9
        let trades = try fixtureRows(in: fixture.context, for: fixture.stock, ascending: true)
        trades[12].simInvestByUser = 1
        let ui = uiObject(modelContext: fixture.context)

        XCTAssertTrue(ui.startRequiredDataRuleMigrationIfNeeded())
        let original = try XCTUnwrap(ui.simulationMigrationAlert)
        ui.simulationMigrationAlert = nil
        XCTAssertTrue(ui.startRequiredDataRuleMigrationIfNeeded())

        let restored = try XCTUnwrap(ui.simulationMigrationAlert)
        XCTAssertNotEqual(restored.id, original.id)
        XCTAssertEqual(restored.message, original.message)
        XCTAssertFalse(ui.isUpdatingPrices, "清除顯示不等於使用者已確認")
    }

    func testMigrationWarningRefreshesWhenUserActionCountChanges() async throws {
        let fixture = try makePreparedFixture(count: 20, simulationStartIndex: 10)
        fixture.stock.simulationStateVersion = 9
        let trades = try fixtureRows(in: fixture.context, for: fixture.stock, ascending: true)
        trades[12].simInvestByUser = 1
        let ui = uiObject(modelContext: fixture.context)

        XCTAssertTrue(ui.startRequiredDataRuleMigrationIfNeeded())
        let original = try XCTUnwrap(ui.simulationMigrationAlert)
        trades[13].simInvestByUser = 1
        XCTAssertTrue(ui.startRequiredDataRuleMigrationIfNeeded())

        let updated = try XCTUnwrap(ui.simulationMigrationAlert)
        XCTAssertNotEqual(updated.id, original.id)
        XCTAssertTrue(updated.message.contains("1 檔股票共有 2 筆人工操作"))
        XCTAssertFalse(ui.isUpdatingPrices)
    }

    func testExistingStorePerformsFullCurrentTechnicalMigrationAndPreservesUserActions() async throws {
        let fixture = try makeFixture()
        try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())
        let trades = try fixtureRows(in: fixture.context, for: fixture.stock, ascending: true)
        fixture.stock.technicalStateVersion = 1
        fixture.stock.simulationStateVersion = 9
        trades[261].simReversed = "B+"
        trades[261].simInvestByUser = 1
        trades.last!.vMax9 = 0
        trades.last!.vZ125 = 0
        try fixture.context.save()

        var progressMessages: [String] = []
        try await fixture.technical.recoverOrMigrateRecalculationState(for: fixture.stock) {
            progressMessages.append($0)
        }

        XCTAssertEqual(fixture.technical.lastRecalculationTrace.technicalDates.count, 320)
        XCTAssertEqual(fixture.technical.lastRecalculationTrace.simulationDates, (260..<320).map(date))
        XCTAssertEqual("T\(fixture.stock.technicalStateVersion)", Technical.technicalRuleVersion)
        XCTAssertEqual(
            "S\(fixture.stock.simulationStateVersion)",
            Technical.simulationRuleVersion
        )
        XCTAssertNotEqual(trades.last!.vMax9, 0)
        XCTAssertNotEqual(trades.last!.vZ125, 0)
        XCTAssertTrue(trades.prefix(40).allSatisfy {
            $0.pricePathPhase == .unavailable && $0.storedPricePathState == nil
        })
        XCTAssertTrue(trades.dropFirst(40).allSatisfy {
            $0.pricePathPhase != .unavailable && $0.storedPricePathState != nil
        })
        XCTAssertEqual(trades[261].simReversed, "")
        XCTAssertEqual(trades[261].simInvestByUser, 1)
        XCTAssertEqual(
            progressMessages,
            ["正在更新新版技術與模擬資料（T1/S9 → \(Technical.dataRuleVersion)）", "可用範圍重算完成"]
        )
    }

    func testResetPolicyControlsUserActionsIndependentlyOfTechnicalWork() async throws {
        let fixture = try makePreparedFixture(count: 20, simulationStartIndex: 10)
        let trades = try fixtureRows(in: fixture.context, for: fixture.stock, ascending: true)
        trades[5].simReversed = "B+"
        trades[5].simInvestByUser = 1

        let trace = try fixture.technical.recalculate(
            stock: fixture.stock,
            plan: RecalculationPlan(
                technical: .none,
                simulation: .none,
                resetPolicy: .clearUserActions
            )
        )

        XCTAssertEqual(trace, RecalculationTrace())
        XCTAssertEqual(trades[5].simReversed, "")
        XCTAssertEqual(trades[5].simInvestByUser, 0)
    }

    func testSimulationEndPreservesThreeYearTestingBoundary() async throws {
        let fixture = try makeReplayReadyFixture(count: 100, simulationStartIndex: 10)
        let trace = try fixture.technical.recalculate(
            stock: fixture.stock,
            plan: RecalculationPlan(
                technical: .none,
                simulation: .all,
                saveResults: false,
                simulationEnd: date(50)
            )
        )

        XCTAssertEqual(trace.simulationDates, (10...50).map(date))
        XCTAssertTrue(trace.technicalDates.isEmpty)
        XCTAssertNil(trace.simulationDependencyIssue)
        XCTAssertNil(fixture.stock.technicalDirtyFrom)
        XCTAssertEqual(fixture.stock.simulationDirtyFrom, date(10),
                       "A non-saving research replay cannot settle durable S work")
    }

    func testBatchedTechnicalZValuesExactlyMatchOriginalTwoPassFormula() async throws {
        let fixture = try makeFixture()
        try fixture.technical.recalculate(stock: fixture.stock, plan: fullPlan())
        let trades = try fixtureRows(
            in: fixture.context,
            for: fixture.stock,
            ascending: true
        )
        let trade = try XCTUnwrap(trades.last)

        func reference(_ keyPath: KeyPath<Trade, Double>, count: Int) -> Double {
            let window = trades.suffix(count)
            var sum: Double = 0
            for item in window {
                sum += item[keyPath: keyPath]
            }
            let average = sum / Double(window.count)
            var varianceSum: Double = 0
            for item in window {
                varianceSum += pow((item[keyPath: keyPath] - average), 2)
            }
            let standardDeviation = sqrt(varianceSum / Double(window.count))
            return standardDeviation == 0
                ? 0
                : (trade[keyPath: keyPath] - average) / standardDeviation
        }

        XCTAssertEqual(trade.tKdKZ125, reference(\Trade.tKdK, count: 125))
        XCTAssertEqual(trade.tKdKZ250, reference(\Trade.tKdK, count: 250))
        XCTAssertEqual(trade.tKdDZ125, reference(\Trade.tKdD, count: 125))
        XCTAssertEqual(trade.tKdDZ250, reference(\Trade.tKdD, count: 250))
        XCTAssertEqual(trade.tKdJZ125, reference(\Trade.tKdJ, count: 125))
        XCTAssertEqual(trade.tKdJZ250, reference(\Trade.tKdJ, count: 250))
        XCTAssertEqual(trade.tOscZ125, reference(\Trade.tOsc, count: 125))
        XCTAssertEqual(trade.tOscZ250, reference(\Trade.tOsc, count: 250))
        XCTAssertEqual(trade.tMa20DiffZ125, reference(\Trade.tMa20Diff, count: 125))
        XCTAssertEqual(trade.tMa20DiffZ250, reference(\Trade.tMa20Diff, count: 250))
        XCTAssertEqual(trade.tMa60DiffZ125, reference(\Trade.tMa60Diff, count: 125))
        XCTAssertEqual(trade.tMa60DiffZ250, reference(\Trade.tMa60Diff, count: 250))
        XCTAssertEqual(trade.tZ125, reference(\Trade.priceClose, count: 125))
        XCTAssertEqual(trade.tZ250, reference(\Trade.priceClose, count: 250))
        XCTAssertEqual(trade.tHighDiffZ125, reference(\Trade.tHighDiff125, count: 125))
        XCTAssertEqual(trade.tHighDiffZ250, reference(\Trade.tHighDiff250, count: 250))
        XCTAssertEqual(trade.tLowDiffZ125, reference(\Trade.tLowDiff125, count: 125))
        XCTAssertEqual(trade.tLowDiffZ250, reference(\Trade.tLowDiff250, count: 250))
    }
    func testManualLocalReplayMatchesExistingSimulationFromDateForBothActions() async throws {
        for reversal in [true, false] {
            let local = try makeReplayReadyFixture(count: 320)
            let control = try makeReplayReadyFixture(count: 320)
            let rows = try fixtureRows(in: local.context, for: local.stock, ascending: true)
            let originals = try fixtureRows(in: control.context, for: control.stock, ascending: true)
            for (fixture, trades) in [(local, rows), (control, originals)] {
                let writer = SimulationInputWriter(context: fixture.context, technical: fixture.technical)
                let operation = try XCTUnwrap(trades.first { $0.dateTime == date(280) })
                if reversal { XCTAssertTrue(try writer.toggleReversal(operation)) }
                else { XCTAssertTrue(try writer.toggleInvestment(operation)) }
            }
            local.technical.recalculateManualInput(local.stock)
            await local.technical.manualRecalculationTask?.value
            control.technical.technicalUpdate(stock: control.stock, action: .simUpdateFrom(date(280)))
            XCTAssertNil(local.stock.simulationDirtyFrom)
            XCTAssertEqual(local.technical.lastRecalculationTrace.simulationDates,
                           control.technical.lastRecalculationTrace.simulationDates)
            for (actual, expected) in zip(rows, originals) {
                assertEqual(snapshot(actual), snapshot(expected))
            }
        }
    }

}
