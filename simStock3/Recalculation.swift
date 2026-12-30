import Foundation

nonisolated enum TechnicalRecalculationScope: Equatable {
    case none
    case from(Date)
    case backfill(from: Date)
    case all
}

nonisolated enum SimulationRecalculationScope: Equatable {
    case none
    case from(Date)
    case all
}

nonisolated enum SimulationResetPolicy: Equatable {
    case preserveUserActions
    case clearUserActions
}

nonisolated struct RecalculationPlan: Equatable {
    var technical: TechnicalRecalculationScope
    var simulation: SimulationRecalculationScope
    var resetPolicy: SimulationResetPolicy = .preserveUserActions
    var resetDerivedSimulationState: Bool = false
    var saveResults: Bool = true
    var simulationEnd: Date? = nil
    // Explicit exception for shared research price pools. S remains dirty;
    // saveResults=false alone never opts out of the T -> S contract.
    var deferSimulation: Bool = false
    var technicalWork: TechnicalReplayWork? = nil
    var resumePendingTechnicalWork: Bool = false

    static let none = RecalculationPlan(technical: .none, simulation: .none)
}

nonisolated struct TradeChangeSet: Equatable {
    var previousFirstDate: Date?
    var previousLastDate: Date?
    var insertedDates: Set<Date> = []
    var modifiedDates: Set<Date> = []

    var changedDates: Set<Date> { insertedDates.union(modifiedDates) }
    var earliestChangedDate: Date? { changedDates.min() }
    var isEmpty: Bool { changedDates.isEmpty }

    func plan(simulationStart: Date, firstStableTechnicalDate: Date?) -> RecalculationPlan {
        guard let earliestChangedDate else { return .none }

        guard let previousFirstDate, let previousLastDate else {
            return RecalculationPlan(
                technical: .all,
                simulation: .all,
                resetDerivedSimulationState: true
            )
        }

        let isPureAppend = modifiedDates.isEmpty
            && !insertedDates.isEmpty
            && insertedDates.allSatisfy { twDateTime.startOfDay($0) > twDateTime.startOfDay(previousLastDate) }

        if isPureAppend {
            return RecalculationPlan(
                technical: .from(earliestChangedDate),
                simulation: .from(max(earliestChangedDate, simulationStart))
            )
        }

        let isPureBackfill = modifiedDates.isEmpty
            && !insertedDates.isEmpty
            && insertedDates.allSatisfy { twDateTime.startOfDay($0) < twDateTime.startOfDay(previousFirstDate) }

        if isPureBackfill {
            let simulation: SimulationRecalculationScope
            if let firstStableTechnicalDate, firstStableTechnicalDate <= simulationStart {
                simulation = .none
            } else {
                simulation = .from(simulationStart)
            }
            return RecalculationPlan(
                technical: .backfill(from: earliestChangedDate),
                simulation: simulation,
                resetDerivedSimulationState: simulation != .none
            )
        }

        // A correction or a gap can change every later recursive value, but the
        // preceding Trade remains a valid simulation checkpoint.
        return RecalculationPlan(
            technical: .from(earliestChangedDate),
            simulation: .from(max(earliestChangedDate, simulationStart))
        )
    }
}

nonisolated struct RecalculationTrace: Equatable, Sendable {
    var ordinaryTechnicalDates: [Date] = []
    var pricePathDates: [Date] = []
    var ordinaryStatisticWrites: [Date: Set<OrdinaryTechnicalStatistic>] = [:]
    var technicalDates: [Date] { Array(Set(ordinaryTechnicalDates + pricePathDates + Array(ordinaryStatisticWrites.keys))).sorted() }
    var simulationDates: [Date] = []
    var blockedSimulationDate: Date?
    var simulationDependencyIssue: SimulationDependencyIssue?
    var userActions = UserActionRecalculationSummary()
}

nonisolated enum UserActionResolution: Equatable {
    case none
    case retained
    case clearedRedundant
    case clearedInvalid
}

nonisolated struct UserActionValidation: Equatable {
    var reversal: UserActionResolution = .none
    var manualInvestment: UserActionResolution = .none
}

nonisolated struct UserActionRecalculationSummary: Equatable, Sendable {
    var retained = 0
    var clearedRedundant = 0
    var clearedInvalid = 0

    var total: Int {
        retained + clearedRedundant + clearedInvalid
    }

    var cleared: Int {
        clearedRedundant + clearedInvalid
    }

    mutating func record(_ resolution: UserActionResolution) {
        switch resolution {
        case .none:
            break
        case .retained:
            retained += 1
        case .clearedRedundant:
            clearedRedundant += 1
        case .clearedInvalid:
            clearedInvalid += 1
        }
    }

    mutating func record(_ validation: UserActionValidation) {
        record(validation.reversal)
        record(validation.manualInvestment)
    }

    mutating func merge(_ other: UserActionRecalculationSummary) {
        retained += other.retained
        clearedRedundant += other.clearedRedundant
        clearedInvalid += other.clearedInvalid
    }

    var resultMessage: String {
        "人工操作重新驗證完成：保留 \(retained) 筆、冗餘清除 \(clearedRedundant) 筆、無法成立清除 \(clearedInvalid) 筆。"
    }
}
