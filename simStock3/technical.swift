//
//  simTechnicalRequest.swift
//  simStock21
//
//  Created by peiyu on 2021/5/22.
//  Copyright © 2021 peiyu. All rights reserved.
//

import Foundation
import SwiftData
import Combine

nonisolated enum YahooValueParser {
    static func labeledValue(_ label: String, inHTML html: String) -> String? {
        let escapedLabel = NSRegularExpression.escapedPattern(for: label)
        let pattern = ">\(escapedLabel)</span><span[^>]*>([^<]+)"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(
                in: html,
                range: NSRange(html.startIndex..., in: html)
              ),
              let valueRange = Range(match.range(at: 1), in: html) else {
            return nil
        }
        return String(html[valueRange])
    }

    static func number(_ rawValue: String, strippingHTML: Bool = false) -> Double? {
        let text = strippingHTML
            ? rawValue.replacingOccurrences(
                of: "<[^>]+>",
                with: "",
                options: .regularExpression
            )
            : rawValue
        let normalized = text
            .replacingOccurrences(of: ",", with: "")
            .replacingOccurrences(of: "%", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Double(normalized), value.isFinite else { return nil }
        return value
    }

    static func price(_ rawValue: String, strippingHTML: Bool = false) -> Double? {
        guard let value = number(rawValue, strippingHTML: strippingHTML), value > 0 else {
            return nil
        }
        return value
    }

    static func volume(_ rawValue: String, strippingHTML: Bool = false) -> Double? {
        guard let value = number(rawValue, strippingHTML: strippingHTML), value >= 0 else {
            return nil
        }
        return value
    }
}

/// Only immutable transport values leave the main actor; never Stock/Trade/ModelContext.
nonisolated private struct YahooStockHTTPResult: Sendable {
    let index: Int
    let data: Data
    let statusCode: Int
    let failure: String?
}

nonisolated class StockCalculationCore {
#if DEBUG
    private static let internalBacktestArguments = ProcessInfo.processInfo.arguments
    private static let internalBacktestGWS01 =
        internalBacktestArguments.contains("--candidate-gw-s01")
    private static let internalBacktestGWS01b =
        internalBacktestArguments.contains("--candidate-gw-s01b")
    private static let internalBacktestGWA01 =
        internalBacktestArguments.contains("--candidate-gw-a01")
    private static let internalBacktestGWA02 =
        internalBacktestArguments.contains("--candidate-gw-a02")
    private static let internalBacktestGWA02b =
        internalBacktestArguments.contains("--candidate-gw-a02b")
    private static let internalBacktestGWS02 =
        internalBacktestArguments.contains("--candidate-gw-s02")
    private static let internalBacktestRemoveST01g =
        internalBacktestArguments.contains("--candidate-remove-st01g")
    private static let internalBacktestST01aROIThreshold =
        internalBacktestArguments.contains("--candidate-st01a-roi20") ? 20.0
        : (internalBacktestArguments.contains("--candidate-st01a-roi25") ? 25.0 : 22.5)
    private static let internalBacktestST01aHighScoreThreshold =
        internalBacktestArguments.contains("--candidate-st01a-edge-score") ? 1.0
        : (internalBacktestArguments.contains("--candidate-st01a-high-score-m1") ? -1.0
        : (internalBacktestArguments.contains("--candidate-st01a-high-score-1") ? 1.0 : 0.0)
        )
    private static let internalBacktestST01aGeneralScoreThreshold =
        internalBacktestArguments.contains("--candidate-st01a-general-score-0") ? 0.0
        : (internalBacktestArguments.contains("--candidate-st01a-general-score-2") ? 2.0 : 1.0)
    private static let internalBacktestST01aLowScoreThreshold: Double? =
        internalBacktestArguments.contains("--candidate-st01a-edge-score") ? 0.0 : nil
    private static let internalBacktestST01cScoreThreshold =
        internalBacktestArguments.contains("--candidate-st01c-score4") ? 4.0
        : (internalBacktestArguments.contains("--candidate-st01c-score6") ? 6.0 : 4.0)
    private static let internalBacktestST01cLowROIThreshold =
        internalBacktestArguments.contains("--candidate-st01c-low-roi10") ? 1.0
        : (internalBacktestArguments.contains("--candidate-st01c-low-roi20") ? 2.0 : 1.5)
    private static let internalBacktestST01eDaysThreshold =
        internalBacktestArguments.contains("--candidate-st01e-days60") ? 60.0
        : (internalBacktestArguments.contains("--candidate-st01e-days90") ? 90.0 : 68.0)
    private static let internalBacktestST01cOtherROIThreshold =
        (internalBacktestArguments.contains("--candidate-st01c-low-roi10")
            || internalBacktestArguments.contains("--candidate-st01c-low-roi20")
            || internalBacktestArguments.contains("--candidate-st01c-score4")
            || internalBacktestArguments.contains("--candidate-st01c-score6")) ? 2.5
        : ((internalBacktestArguments.contains("--candidate-st01c-other-roi20")
            || internalBacktestArguments.contains("--candidate-st01c-weak-or-better-roi20")
            || internalBacktestArguments.contains("--candidate-st01c-grade-tiered-roi")
            || internalBacktestArguments.contains("--candidate-st01c-wow25-weak20")
            || internalBacktestArguments.contains("--candidate-st01c-wow25-weak15")
            || internalBacktestArguments.contains("--candidate-st01c-middle20-wow225")) ? 2.0
        : ((internalBacktestArguments.contains("--candidate-st01c-other-roi225")
            || internalBacktestArguments.contains("--candidate-st01c-middle225-wow20")) ? 2.25
            : (internalBacktestArguments.contains("--candidate-st01c-other-roi30") ? 3.0 : 2.0)))
    private static let internalBacktestST01cWeakUsesOtherROIThreshold =
        internalBacktestArguments.contains("--candidate-st01c-weak-or-better-roi20")
        || internalBacktestArguments.contains("--candidate-st01c-grade-tiered-roi")
        || internalBacktestArguments.contains("--candidate-st01c-wow25-weak20")
    private static let internalBacktestST01cHighROIThreshold: Double? = {
        if internalBacktestArguments.contains("--candidate-st01c-middle225-wow20") {
            return 2.0
        }
        if internalBacktestArguments.contains("--candidate-st01c-middle20-wow225") {
            return 2.25
        }
        if internalBacktestArguments.contains("--candidate-st01c-grade-tiered-roi")
            || internalBacktestArguments.contains("--candidate-st01c-wow25-weak20")
            || internalBacktestArguments.contains("--candidate-st01c-wow25-weak15") {
            return 2.5
        }
        if internalBacktestArguments.contains(where: {
            [
                "--candidate-st01c-low-roi10", "--candidate-st01c-low-roi20",
                "--candidate-st01c-score4", "--candidate-st01c-score6",
                "--candidate-st01c-other-roi20", "--candidate-st01c-other-roi225",
                "--candidate-st01c-other-roi30", "--candidate-st01c-weak-or-better-roi20"
            ].contains($0)
        }) {
            return nil
        }
        return 2.25
    }()
    private static let internalBacktestST01cHighROIStartsAtWow: Bool = {
        if internalBacktestArguments.contains("--candidate-st01c-wow25-weak20")
            || internalBacktestArguments.contains("--candidate-st01c-wow25-weak15")
            || internalBacktestArguments.contains("--candidate-st01c-middle225-wow20")
            || internalBacktestArguments.contains("--candidate-st01c-middle20-wow225") {
            return true
        }
        if internalBacktestST01cHighROIThreshold == nil
            || internalBacktestArguments.contains("--candidate-st01c-grade-tiered-roi") {
            return false
        }
        return true
    }()
    private static let internalBacktestUseInvestCooldown45 =
        internalBacktestArguments.contains("--candidate-invest-cooldown45")
    private static let internalBacktestRemoveInvestCooldown =
        internalBacktestArguments.contains("--candidate-no-invest-cooldown")
    private static let internalBacktestUseScoreGradeSellCompatibility =
        internalBacktestArguments.contains("--candidate-score-grade-s-compatibility")
        || internalBacktestArguments.contains("--candidate-score-grade-all-compatibility")
    private static let internalBacktestUseScoreGradeAllCompatibility =
        internalBacktestArguments.contains("--candidate-score-grade-all-compatibility")
    private static let internalBacktestUseScoreGradeUpperCompatibility =
        internalBacktestArguments.contains("--candidate-score-grade-upper-compatibility")
    private static let internalBacktestRemoveHN06 =
        internalBacktestArguments.contains("--candidate-remove-hn06")
    private static let internalBacktestRemoveHN06a =
        internalBacktestArguments.contains("--candidate-hn06-remove-ma20-branch")
    private static let internalBacktestRemoveHN06b =
        internalBacktestArguments.contains("--candidate-hn06-remove-ma60-branch")
    private static let internalBacktestRemoveHN02b =
        internalBacktestArguments.contains("--candidate-remove-hn02b")
    private static let internalBacktestRemoveHN01a =
        internalBacktestArguments.contains("--candidate-remove-hn01a")
    private static let internalBacktestHN03Threshold =
        internalBacktestArguments.contains("--candidate-hn03-m07") ? -0.7
        : (internalBacktestArguments.contains("--candidate-hn03-m03") ? -0.3 : -0.5)
    private static let internalBacktestHP01LowerOffset =
        internalBacktestArguments.contains("--candidate-hp01-lower-loose") ? -0.1
        : (internalBacktestArguments.contains("--candidate-hp01-lower-strict") ? 0.1 : 0)
    private static let internalBacktestHP01LowGradeUpperOffset =
        internalBacktestArguments.contains("--candidate-hp01-low-upper-19") ? -0.1
        : (internalBacktestArguments.contains("--candidate-hp01-low-upper-21") ? 0.1
            : (internalBacktestArguments.contains("--candidate-hp01-low-upper-15") ? -0.5
                : (internalBacktestArguments.contains("--candidate-hp01-low-upper-25") ? 0.5 : 0)))
    private static let internalBacktestHP01OtherGradeUpperOffset =
        internalBacktestArguments.contains("--candidate-hp01-other-upper-24") ? -0.1
        : (internalBacktestArguments.contains("--candidate-hp01-other-upper-26") ? 0.1
            : (internalBacktestArguments.contains("--candidate-hp01-other-upper-20") ? -0.5
                : (internalBacktestArguments.contains("--candidate-hp01-other-upper-30") ? 0.5 : 0)))
    private static let internalBacktestHP04WeakThreshold =
        internalBacktestArguments.contains("--candidate-hp04-weak-threshold-19") ? 1.9
        : (internalBacktestArguments.contains("--candidate-hp04-weak-threshold-21") ? 2.1
            : (internalBacktestArguments.contains("--candidate-hp04-weak-threshold-15") ? 1.5
                : (internalBacktestArguments.contains("--candidate-hp04-weak-threshold-25") ? 2.5 : 2)))
    private static let internalBacktestHT01WantThreshold =
        internalBacktestArguments.contains("--candidate-ht01-want-threshold-m1") ? -1.0
        : (internalBacktestArguments.contains("--candidate-ht01-want-threshold-1") ? 1.0 : 0.0)
    private static let internalBacktestHT01WeakOrBelowThreshold1 =
        internalBacktestArguments.contains("--candidate-ht01-weak-or-below-threshold-1")
    private static let internalBacktestHT01LowOnlyThreshold1 =
        internalBacktestArguments.contains("--candidate-ht01-low-only-threshold-1")
    private static let internalBacktestHP03LowBoundaryLow =
        internalBacktestArguments.contains("--candidate-hp03-low-boundary-low")
    private static let internalBacktestHP03LowBoundaryFine =
        internalBacktestArguments.contains("--candidate-hp03-low-boundary-fine")
    private static let internalBacktestHP03OtherThreshold =
        internalBacktestArguments.contains("--candidate-hp03-other-threshold-m025") ? -0.25
        : (internalBacktestArguments.contains("--candidate-hp03-other-threshold-p025") ? 0.25
            : (internalBacktestArguments.contains("--candidate-hp03-other-threshold-m05") ? -0.5
                : (internalBacktestArguments.contains("--candidate-hp03-other-threshold-p05") ? 0.5 : 0.0)))
    private static let internalBacktestHP03RatedThreshold: Double? =
        internalBacktestArguments.contains("--candidate-hp03-rated-threshold-m025") ? -0.25
        : (internalBacktestArguments.contains("--candidate-hp03-rated-threshold-p025") ? 0.25
            : (internalBacktestArguments.contains("--candidate-hp03-rated-threshold-m05") ? -0.5
                : (internalBacktestArguments.contains("--candidate-hp03-rated-threshold-p05") ? 0.5 : nil)))
    private static let internalBacktestHP03LowerThreshold =
        internalBacktestArguments.contains("--candidate-hp03-lower-threshold-m075") ? -0.75
        : (internalBacktestArguments.contains("--candidate-hp03-lower-threshold-m025") ? -0.25
            : (internalBacktestArguments.contains("--candidate-hp03-lower-threshold-m10") ? -1.0
                : (internalBacktestArguments.contains("--candidate-hp03-lower-threshold-00") ? 0 : -0.5)))
    private static let internalBacktestHN01aGradeWeakOrBelow =
        internalBacktestArguments.contains("--candidate-hn01a-grade-weak-or-below")
    private static let internalBacktestHN01aGradeBelowWow =
        internalBacktestArguments.contains("--candidate-hn01a-grade-below-wow")
    private static let internalBacktestHN01bThreshold =
        internalBacktestArguments.contains("--candidate-hn01b-threshold-17") ? 1.7
        : (internalBacktestArguments.contains("--candidate-hn01b-threshold-19") ? 1.9 : 1.8)
    private static let internalBacktestHN02aThreshold =
        internalBacktestArguments.contains("--candidate-hn02a-threshold-m09") ? -0.9
        : (internalBacktestArguments.contains("--candidate-hn02a-threshold-m07") ? -0.7 : -0.8)
    private static let internalBacktestHN02bHighBoundaryLow =
        internalBacktestArguments.contains("--candidate-hn02b-high-boundary-low")
    private static let internalBacktestHN02bHighBoundaryFine =
        internalBacktestArguments.contains("--candidate-hn02b-high-boundary-fine")
    private static let internalBacktestHN05GradeWeakOrBetter =
        internalBacktestArguments.contains("--candidate-hn05-grade-weak-or-better")
    private static let internalBacktestHN05GradeAll =
        internalBacktestArguments.contains("--candidate-hn05-grade-all")
    private static let internalBacktestHN08Threshold =
        internalBacktestArguments.contains("--candidate-hn08-threshold-15") ? 1.5
        : (internalBacktestArguments.contains("--candidate-hn08-threshold-17") ? 1.7
            : (internalBacktestArguments.contains("--candidate-hn08-threshold-12") ? 1.2
                : (internalBacktestArguments.contains("--candidate-hn08-threshold-20") ? 2.0 : 1.6)))
    private static let internalBacktestHN06GradeBoundaryLow =
        internalBacktestArguments.contains("--candidate-hn06-grade-boundary-low")
    private static let internalBacktestHN06GradeBoundaryFine =
        internalBacktestArguments.contains("--candidate-hn06-grade-boundary-fine")
    private static let internalBacktestHN06MA20Threshold =
        internalBacktestArguments.contains("--candidate-hn06-ma20-threshold-55") ? 5.5
        : (internalBacktestArguments.contains("--candidate-hn06-ma20-threshold-65") ? 6.5 : 6.0)
    private static let internalBacktestHN06MA60Threshold =
        internalBacktestArguments.contains("--candidate-hn06-ma60-threshold-65") ? 6.5
        : (internalBacktestArguments.contains("--candidate-hn06-ma60-threshold-75") ? 7.5 : 7.0)
    private static let internalBacktestHN07MA20Threshold =
        internalBacktestArguments.contains("--candidate-hn07-ma20-threshold-55") ? 5.5
        : (internalBacktestArguments.contains("--candidate-hn07-ma20-threshold-65") ? 6.5 : 6.0)
    private static let internalBacktestHC01GradeBoundaryLow =
        internalBacktestArguments.contains("--candidate-hc01-grade-boundary-low")
    private static let internalBacktestHC01GradeBoundaryFine =
        internalBacktestArguments.contains("--candidate-hc01-grade-boundary-fine")
    private static let internalBacktestHC02GradeBoundaryLow =
        internalBacktestArguments.contains("--candidate-hc02-grade-boundary-low")
    private static let internalBacktestHC02GradeBoundaryFine =
        internalBacktestArguments.contains("--candidate-hc02-grade-boundary-fine")
    private static let internalBacktestHC02EarlyStart0216 =
        internalBacktestArguments.contains("--candidate-hc02-early-start-0216")
    private static let internalBacktestHC02EarlyStart0226 =
        internalBacktestArguments.contains("--candidate-hc02-early-start-0226")
    private static let internalBacktestHC03RemoveOverlap =
        internalBacktestArguments.contains("--candidate-hc03-remove-overlap")
    private static let internalBacktestHC03RemoveLate =
        internalBacktestArguments.contains("--candidate-hc03-remove-late")
    private static let internalBacktestHC04RemoveOverlap =
        internalBacktestArguments.contains("--candidate-hc04-remove-overlap")
    private static let internalBacktestHC04RemoveLate =
        internalBacktestArguments.contains("--candidate-hc04-remove-late")
    private static let internalBacktestLC03RemoveC01Overlap =
        internalBacktestArguments.contains("--candidate-lc03-remove-c01-overlap")
    private static let internalBacktestLC03RemoveC02Overlap =
        internalBacktestArguments.contains("--candidate-lc03-remove-c02-overlap")
    private static let internalBacktestLC03RemoveC01OverlapFineOrBetter =
        internalBacktestArguments.contains("--candidate-lc03-remove-c01-overlap-fine-or-better")
    private static let internalBacktestLC03RemoveC01OverlapNoneOrBelow =
        internalBacktestArguments.contains("--candidate-lc03-remove-c01-overlap-none-or-below")
    private static let internalBacktestLC03RemoveC01OverlapFineOnly =
        internalBacktestArguments.contains("--candidate-lc03-remove-c01-overlap-fine-only")
    private static let internalBacktestLC03RemoveC01OverlapHighOrBetter =
        internalBacktestArguments.contains("--candidate-lc03-remove-c01-overlap-high-or-better")
    private static let internalBacktestLC03RemoveMiddle =
        internalBacktestArguments.contains("--candidate-lc03-remove-middle")
    private static let internalBacktestLC01Remove =
        internalBacktestArguments.contains("--candidate-lc01-remove")
    private static let internalBacktestLP07MA60Threshold =
        internalBacktestArguments.contains("--candidate-lp07-ma60-threshold-m06") ? -0.6
        : (internalBacktestArguments.contains("--candidate-lp07-ma60-threshold-m04") ? -0.4
            : (internalBacktestArguments.contains("--candidate-lp07-ma60-threshold-m10") ? -1.0
                : (internalBacktestArguments.contains("--candidate-lp07-ma60-threshold-00") ? 0.0 : -0.5)))
    private static let internalBacktestLP09MA60Threshold =
        internalBacktestArguments.contains("--candidate-lp09-ma60-threshold-m25") ? -25.0
        : (internalBacktestArguments.contains("--candidate-lp09-ma60-threshold-m35") ? -35.0 : -30.0)
    private static let internalBacktestLP09MA20Threshold =
        internalBacktestArguments.contains("--candidate-lp09-ma20-threshold-m25") ? -25.0
        : (internalBacktestArguments.contains("--candidate-lp09-ma20-threshold-m35") ? -35.0 : -30.0)
    private static let internalBacktestLP03KZ125Threshold =
        internalBacktestArguments.contains("--candidate-lp03-k-z125-threshold-m10") ? -1.0
        : (internalBacktestArguments.contains("--candidate-lp03-k-z125-threshold-m08") ? -0.8 : -0.9)
    private static let internalBacktestLP03KZ250Threshold =
        internalBacktestArguments.contains("--candidate-lp03-k-z250-threshold-m10") ? -1.0
        : (internalBacktestArguments.contains("--candidate-lp03-k-z250-threshold-m08") ? -0.8 : -0.9)
    private static let internalBacktestLP04DZ125Threshold =
        internalBacktestArguments.contains("--candidate-lp04-d-z125-threshold-m10") ? -1.0
        : (internalBacktestArguments.contains("--candidate-lp04-d-z125-threshold-m08") ? -0.8 : -0.9)
    private static let internalBacktestLP04DZ250Threshold =
        internalBacktestArguments.contains("--candidate-lp04-d-z250-threshold-m10") ? -1.0
        : (internalBacktestArguments.contains("--candidate-lp04-d-z250-threshold-m08") ? -0.8
            : (internalBacktestArguments.contains("--candidate-lp04-d-z250-threshold-m11") ? -1.1
                : (internalBacktestArguments.contains("--candidate-lp04-d-z250-threshold-m07") ? -0.7 : -0.9)))
    private static let internalBacktestLP05OscZ125Threshold =
        internalBacktestArguments.contains("--candidate-lp05-osc-z125-threshold-m10") ? -1.0
        : (internalBacktestArguments.contains("--candidate-lp05-osc-z125-threshold-m08") ? -0.8
            : (internalBacktestArguments.contains("--candidate-lp05-osc-z125-threshold-m11") ? -1.1
                : (internalBacktestArguments.contains("--candidate-lp05-osc-z125-threshold-m07") ? -0.7 : -0.9)))
    private static let internalBacktestLP05OscZ250Threshold =
        internalBacktestArguments.contains("--candidate-lp05-osc-z250-threshold-m10") ? -1.0
        : (internalBacktestArguments.contains("--candidate-lp05-osc-z250-threshold-m08") ? -0.8 : -0.9)
    private static let internalBacktestLP08HighThreshold =
        internalBacktestArguments.contains("--candidate-lp08-high-threshold-m14") ? -1.4
        : (internalBacktestArguments.contains("--candidate-lp08-high-threshold-m10") ? -1.0
            : (internalBacktestArguments.contains("--candidate-lp08-high-threshold-m13") ? -1.3
                : (internalBacktestArguments.contains("--candidate-lp08-high-threshold-m11") ? -1.1 : -1.2)))
    private static let internalBacktestLP08LowThreshold =
        internalBacktestArguments.contains("--candidate-lp08-low-threshold-m16") ? -1.6
        : (internalBacktestArguments.contains("--candidate-lp08-low-threshold-m14") ? -1.4 : -1.5)
    private static let internalBacktestLP08MiddleThreshold =
        internalBacktestArguments.contains("--candidate-lp08-middle-threshold-m155") ? -1.55
        : (internalBacktestArguments.contains("--candidate-lp08-middle-threshold-m115") ? -1.15
            : (internalBacktestArguments.contains("--candidate-lp08-middle-threshold-m145") ? -1.45
                : (internalBacktestArguments.contains("--candidate-lp08-middle-threshold-m125") ? -1.25 : -1.35)))
    private static let internalBacktestRemoveLP08 =
        internalBacktestArguments.contains("--candidate-remove-lp08")
    private static let internalBacktestLN01MA20DaysThreshold =
        internalBacktestArguments.contains("--candidate-ln01-ma20-days-threshold-m18") ? -18.0
        : (internalBacktestArguments.contains("--candidate-ln01-ma20-days-threshold-m22") ? -22.0 : -20.0)
    private static let internalBacktestLN02DamnOnly =
        internalBacktestArguments.contains("--candidate-ln02-damn-only")
    private static let internalBacktestLN02WowOnly =
        internalBacktestArguments.contains("--candidate-ln02-wow-only")
    private static let internalBacktestLT01WantThreshold =
        internalBacktestArguments.contains("--candidate-lt01-want-threshold4") ? 4.0
        : (internalBacktestArguments.contains("--candidate-lt01-want-threshold6") ? 6.0 : 5.0)
    private static let internalBacktestLT01FineOrBetterThreshold6 =
        internalBacktestArguments.contains("--candidate-lt01-fine-or-better-threshold6")
    private static let internalBacktestLT01HighOrBetterThreshold6 =
        internalBacktestArguments.contains("--candidate-lt01-high-or-better-threshold6")
    private static let internalBacktestLT01WowThreshold6 =
        internalBacktestArguments.contains("--candidate-lt01-wow-threshold6")
    private static let internalBacktestRemoveSP06a =
        internalBacktestArguments.contains("--candidate-sp06-remove-a-branch")
    private static let internalBacktestRemoveSP06b =
        internalBacktestArguments.contains("--candidate-sp06-remove-b-branch")
    private static let internalBacktestSP06aUpperLowThreshold =
        internalBacktestArguments.contains("--candidate-sp06a-upper-low-threshold06") ? 0.6
        : (internalBacktestArguments.contains("--candidate-sp06a-upper-low-threshold10") ? 1.0 : 0.8)
    private static let internalBacktestSP06aUpperHighThreshold =
        internalBacktestArguments.contains("--candidate-sp06a-upper-high-threshold-m02") ? -0.2
        : (internalBacktestArguments.contains("--candidate-sp06a-upper-high-threshold-p02") ? 0.2
            : (internalBacktestArguments.contains("--candidate-sp06a-upper-high-threshold-m04") ? -0.4
                : (internalBacktestArguments.contains("--candidate-sp06a-upper-high-threshold-p04") ? 0.4 : 0.0)))
    private static let internalBacktestSP06bLowerThreshold =
        internalBacktestArguments.contains("--candidate-sp06b-lower-threshold10") ? 1.0
        : (internalBacktestArguments.contains("--candidate-sp06b-lower-threshold14") ? 1.4
            : (internalBacktestArguments.contains("--candidate-sp06b-lower-threshold08") ? 0.8
                : (internalBacktestArguments.contains("--candidate-sp06b-lower-threshold16") ? 1.6 : 1.2)))
    private static let internalBacktestRemoveSN01a =
        internalBacktestArguments.contains("--candidate-sn01-remove-a-branch")
    private static let internalBacktestRemoveSN01b =
        internalBacktestArguments.contains("--candidate-sn01-remove-b-branch")
    private static let internalBacktestRemoveST02b =
        internalBacktestArguments.contains("--candidate-st02-remove-b-branch")
    private static let internalBacktestST02bRangeThreshold =
        internalBacktestArguments.contains("--candidate-st02b-range-threshold25") ? 25.0
        : (internalBacktestArguments.contains("--candidate-st02b-range-threshold35") ? 35.0 : 30.0)
    private static let internalBacktestRemoveST02c =
        internalBacktestArguments.contains("--candidate-st02-remove-c-branch")
    private static let internalBacktestRemoveST02aScoreGate =
        internalBacktestArguments.contains("--candidate-st02-remove-score-gate")
    private static let internalBacktestRemoveAP01a =
        internalBacktestArguments.contains("--candidate-remove-ap01a")
    private static let internalBacktestRemoveAP01b =
        internalBacktestArguments.contains("--candidate-remove-ap01b")
    private static let internalBacktestAP01bLowBoundary =
        !internalBacktestArguments.contains("--candidate-ap01b-weak-boundary")
    private static let internalBacktestAP02WowMinimumCount =
        internalBacktestArguments.contains("--candidate-ap02-wow-minimum2") ? 2
        : (internalBacktestArguments.contains("--candidate-ap02-wow-minimum4") ? 4 : 3)
    private static let internalBacktestAP05DiffThreshold =
        internalBacktestArguments.contains("--candidate-ap05-diff-threshold-m175") ? -17.5
        : (internalBacktestArguments.contains("--candidate-ap05-diff-threshold-m225") ? -22.5 : -20.0)
    private static let internalBacktestAP06MA20ZThreshold =
        internalBacktestArguments.contains("--candidate-ap06-ma20-z-threshold-m23") ? -2.3
        : (internalBacktestArguments.contains("--candidate-ap06-ma20-z-threshold-m27") ? -2.7
            : (internalBacktestArguments.contains("--candidate-ap06-ma20-z-threshold-m21") ? -2.1
                : (internalBacktestArguments.contains("--candidate-ap06-ma20-z-threshold-m29") ? -2.9 : -2.5)))
    private static let internalBacktestAP06MA60ZThreshold =
        internalBacktestArguments.contains("--candidate-ap06-ma60-z-threshold-m26") ? -2.6
        : (internalBacktestArguments.contains("--candidate-ap06-ma60-z-threshold-m30") ? -3.0 : -2.8)
    private static let internalBacktestAP07MA20DiffThreshold =
        internalBacktestArguments.contains("--candidate-ap07-ma20-diff-threshold-m7") ? -7.0
        : (internalBacktestArguments.contains("--candidate-ap07-ma20-diff-threshold-m9") ? -9.0
            : (internalBacktestArguments.contains("--candidate-ap07-ma20-diff-threshold-m6") ? -6.0
                : (internalBacktestArguments.contains("--candidate-ap07-ma20-diff-threshold-m10") ? -10.0 : -8.0)))
    private static let internalBacktestAT01WantThreshold =
        internalBacktestArguments.contains("--candidate-at01-want-threshold2") ? 2.0
        : (internalBacktestArguments.contains("--candidate-at01-want-threshold4") ? 4.0
            : (internalBacktestArguments.contains("--candidate-at01-want-threshold1") ? 1.0
                : (internalBacktestArguments.contains("--candidate-at01-want-threshold5") ? 5.0 : 3.0)))
    private static let internalBacktestAT01ShortDaysThreshold =
        internalBacktestArguments.contains("--candidate-at01-short-days150") ? 150.0
        : (internalBacktestArguments.contains("--candidate-at01-short-days210") ? 210.0 : 180.0)
    private static let internalBacktestAT01LongDaysThreshold =
        internalBacktestArguments.contains("--candidate-at01-long-days330") ? 330.0
        : (internalBacktestArguments.contains("--candidate-at01-long-days390") ? 390.0 : 360.0)
    private static let internalBacktestAT01ROIThresholdOverride: Double? =
        internalBacktestArguments.contains("--candidate-at01-roi-threshold-m275") ? -27.5
        : (internalBacktestArguments.contains("--candidate-at01-roi-threshold-m325") ? -32.5
            : (internalBacktestArguments.contains("--candidate-at01-roi-threshold-m3125") ? -31.25
                : (internalBacktestArguments.contains("--candidate-at01-roi-threshold-m35") ? -35.0 : nil)))
    private static let internalBacktestAT01Wow35Other325 =
        internalBacktestArguments.contains("--candidate-at01-wow35-other325")
    private static let internalBacktestAT01Wow35Middle325Low30 =
        internalBacktestArguments.contains("--candidate-at01-wow35-middle325-low30")
    private static let internalBacktestAE01CooldownDays =
        internalBacktestArguments.contains("--candidate-ae01-cooldown-days20") ? 20
        : (internalBacktestArguments.contains("--candidate-ae01-cooldown-days30") ? 30
            : (internalBacktestArguments.contains("--candidate-ae01-cooldown-days60") ? 60
                : (internalBacktestArguments.contains("--candidate-ae01-cooldown-days15") ? 15
                    : (internalBacktestArguments.contains("--candidate-ae01-cooldown-days75") ? 75
                        : 38))))
    private static let internalBacktestAE03LimitOverride: Double? =
        internalBacktestArguments.contains("--candidate-ae03-limit1") ? 1
        : (internalBacktestArguments.contains("--candidate-ae03-limit3") ? 3 : nil)
    private static let internalBacktestAE04ROIThreshold =
        internalBacktestArguments.contains("--candidate-ae04-roi-threshold-m45") ? -45.0
        : (internalBacktestArguments.contains("--candidate-ae04-roi-threshold-m55") ? -55.0 : -50.0)
    private static let internalBacktestRemoveAE02 =
        internalBacktestArguments.contains("--candidate-remove-ae02")
    private static let internalBacktestRemoveAN02 =
        internalBacktestArguments.contains("--candidate-remove-an02")
    private static let internalBacktestAN01Penalty =
        internalBacktestArguments.contains("--candidate-an01-penalty-m3") ? -3.0
        : (internalBacktestArguments.contains("--candidate-an01-control")
            || internalBacktestArguments.contains("--candidate-an01-fine-boundary")
            || internalBacktestArguments.contains("--candidate-an01-fine-penalty-m1")
            || internalBacktestArguments.contains("--candidate-an01-fine-penalty-m1-no-none")
            || internalBacktestArguments.contains("--candidate-an01-fine-penalty-m3")
            || internalBacktestArguments.contains("--candidate-an01-high-penalty-m3")
            ? -2.0 : -1.0)
    private static let internalBacktestAN01FineBoundary =
        internalBacktestArguments.contains("--candidate-an01-fine-boundary")
    private static let internalBacktestAN01FinePenaltyM1 =
        internalBacktestArguments.contains("--candidate-an01-fine-penalty-m1")
    private static let internalBacktestAN01FinePenaltyM1NoNone =
        internalBacktestArguments.contains("--candidate-an01-fine-penalty-m1-no-none")
    private static let internalBacktestAN01FinePenaltyM1LowBelowM1 =
        internalBacktestArguments.contains("--candidate-an01-fine-penalty-m1-low-below-m1")
    private static let internalBacktestAN01FinePenaltyM1LowBelowP1 =
        internalBacktestArguments.contains("--candidate-an01-fine-penalty-m1-low-below-p1")
    private static let internalBacktestAN01FinePenaltyM3 =
        internalBacktestArguments.contains("--candidate-an01-fine-penalty-m3")
    private static let internalBacktestAN01HighPenaltyM3 =
        internalBacktestArguments.contains("--candidate-an01-high-penalty-m3")
    private static let internalBacktestSN0203FineHighGroup =
        internalBacktestArguments.contains("--candidate-sn0203-fine-high-group")
    private static let internalBacktestSN0203HighGeneralGroup =
        internalBacktestArguments.contains("--candidate-sn0203-high-general-group")
    private static let internalBacktestSN02WowThreshold =
        internalBacktestArguments.contains("--candidate-sn02-wow-threshold625") ? 6.25
        : (internalBacktestArguments.contains("--candidate-sn02-wow-threshold875") ? 8.75 : 7.5)
    private static let internalBacktestSN02WowCapWithSN05 =
        internalBacktestArguments.contains("--candidate-sn02-wow-cap-with-sn05")
    private static let internalBacktestSN05WeakOrBetter =
        internalBacktestArguments.contains("--candidate-sn05-weak-or-better")
    private static let internalBacktestHN09Offset =
        internalBacktestArguments.contains("--candidate-hn09-strict") ? -0.1
        : (internalBacktestArguments.contains("--candidate-hn09-loose") ? 0.1 : 0)
    private static let internalBacktestHN09UseHigh081313 =
        internalBacktestArguments.contains("--candidate-hn09-high-081313")
    private static let internalBacktestHN09UseHigh081315 =
        internalBacktestArguments.contains("--candidate-hn09-high-081315")
    private static let internalBacktestHN09UseHigh081520 =
        internalBacktestArguments.contains("--candidate-hn09-high-081520")
    private static let internalBacktestHN09UseHigh081515 =
        internalBacktestArguments.contains("--candidate-hn09-high-081515")
    private static let internalBacktestHN09UseLow081215 =
        internalBacktestArguments.contains("--candidate-hn09-low-081215")
    private static let internalBacktestHN09HighOnly =
        internalBacktestArguments.contains("--candidate-hn09-high-only")
    private static let internalBacktestHN09UseLow051218 =
        internalBacktestArguments.contains("--candidate-hn09-low-051218")
    private static let internalBacktestHN09LowGradeHighOffset =
        internalBacktestArguments.contains("--candidate-hn09-low-grade-high-strict") ? -0.1
        : (internalBacktestArguments.contains("--candidate-hn09-low-grade-high-loose") ? 0.1
            : (internalBacktestArguments.contains("--candidate-hn09-low-grade-high06") ? 0.2
                : (internalBacktestArguments.contains("--candidate-hn09-low-grade-high08") ? 0.4
                    : (internalBacktestArguments.contains("--candidate-hn09-low-grade-high10") ? 0.6
                        : (internalBacktestArguments.contains("--candidate-hn09-low-grade-high12") ? 0.8 : 0)))))
#else
    private static let internalBacktestGWS01 = false
    private static let internalBacktestGWS01b = false
    private static let internalBacktestGWA01 = false
    private static let internalBacktestGWA02 = false
    private static let internalBacktestGWA02b = false
    private static let internalBacktestGWS02 = false
    private static let internalBacktestRemoveST01g = false
    private static let internalBacktestST01aROIThreshold = 22.5
    private static let internalBacktestST01aHighScoreThreshold = 0.0
    private static let internalBacktestST01aGeneralScoreThreshold = 1.0
    private static let internalBacktestST01aLowScoreThreshold: Double? = nil
    private static let internalBacktestST01cScoreThreshold = 4.0
    private static let internalBacktestST01cLowROIThreshold = 1.5
    private static let internalBacktestST01cOtherROIThreshold = 2.0
    private static let internalBacktestST01cWeakUsesOtherROIThreshold = false
    private static let internalBacktestST01cHighROIThreshold: Double? = 2.25
    private static let internalBacktestST01cHighROIStartsAtWow = true
    private static let internalBacktestUseInvestCooldown45 = false
    private static let internalBacktestRemoveInvestCooldown = false
    private static let internalBacktestUseScoreGradeSellCompatibility = false
    private static let internalBacktestUseScoreGradeAllCompatibility = false
    private static let internalBacktestUseScoreGradeUpperCompatibility = false
    private static let internalBacktestRemoveHN06 = false
    private static let internalBacktestRemoveHN06a = false
    private static let internalBacktestRemoveHN06b = false
    private static let internalBacktestRemoveHN02b = false
    private static let internalBacktestRemoveHN01a = false
    private static let internalBacktestHN03Threshold = -0.5
    private static let internalBacktestHP01LowerOffset = 0.0
    private static let internalBacktestHP01LowGradeUpperOffset = 0.0
    private static let internalBacktestHP01OtherGradeUpperOffset = 0.0
    private static let internalBacktestHP04WeakThreshold = 2.0
    private static let internalBacktestHT01WantThreshold = 0.0
    private static let internalBacktestHT01WeakOrBelowThreshold1 = false
    private static let internalBacktestHT01LowOnlyThreshold1 = false
    private static let internalBacktestHP03LowBoundaryLow = false
    private static let internalBacktestHP03LowBoundaryFine = false
    private static let internalBacktestHP03OtherThreshold = 0.0
    private static let internalBacktestHP03RatedThreshold: Double? = nil
    private static let internalBacktestHP03LowerThreshold = -0.5
    private static let internalBacktestHN01aGradeWeakOrBelow = false
    private static let internalBacktestHN01aGradeBelowWow = false
    private static let internalBacktestHN01bThreshold = 1.8
    private static let internalBacktestHN02aThreshold = -0.8
    private static let internalBacktestHN02bHighBoundaryLow = false
    private static let internalBacktestHN02bHighBoundaryFine = false
    private static let internalBacktestHN05GradeWeakOrBetter = false
    private static let internalBacktestHN05GradeAll = false
    private static let internalBacktestHN08Threshold = 1.6
    private static let internalBacktestHN06GradeBoundaryLow = false
    private static let internalBacktestHN06GradeBoundaryFine = false
    private static let internalBacktestHN06MA20Threshold = 6.0
    private static let internalBacktestHN06MA60Threshold = 7.0
    private static let internalBacktestHN07MA20Threshold = 6.0
    private static let internalBacktestHC01GradeBoundaryLow = false
    private static let internalBacktestHC01GradeBoundaryFine = false
    private static let internalBacktestHC02GradeBoundaryLow = false
    private static let internalBacktestHC02GradeBoundaryFine = false
    private static let internalBacktestHC02EarlyStart0216 = false
    private static let internalBacktestHC02EarlyStart0226 = false
    private static let internalBacktestHC03RemoveOverlap = false
    private static let internalBacktestHC03RemoveLate = false
    private static let internalBacktestHC04RemoveOverlap = false
    private static let internalBacktestHC04RemoveLate = false
    private static let internalBacktestLC03RemoveC01Overlap = false
    private static let internalBacktestLC03RemoveC02Overlap = false
    private static let internalBacktestLC03RemoveC01OverlapFineOrBetter = false
    private static let internalBacktestLC03RemoveC01OverlapNoneOrBelow = false
    private static let internalBacktestLC03RemoveC01OverlapFineOnly = false
    private static let internalBacktestLC03RemoveC01OverlapHighOrBetter = false
    private static let internalBacktestLC03RemoveMiddle = false
    private static let internalBacktestLC01Remove = false
    private static let internalBacktestLC02Remove = false
    private static let internalBacktestLP07MA60Threshold = -0.5
    private static let internalBacktestLP09MA60Threshold = -30.0
    private static let internalBacktestLP09MA20Threshold = -30.0
    private static let internalBacktestLP03KZ125Threshold = -0.9
    private static let internalBacktestLP03KZ250Threshold = -0.9
    private static let internalBacktestLP04DZ125Threshold = -0.9
    private static let internalBacktestLP04DZ250Threshold = -0.9
    private static let internalBacktestLP05OscZ125Threshold = -0.9
    private static let internalBacktestLP05OscZ250Threshold = -0.9
    private static let internalBacktestLP08HighThreshold = -1.2
    private static let internalBacktestLP08LowThreshold = -1.5
    private static let internalBacktestLP08MiddleThreshold = -1.35
    private static let internalBacktestRemoveLP08 = false
    private static let internalBacktestLN01MA20DaysThreshold = -20.0
    private static let internalBacktestLN02DamnOnly = false
    private static let internalBacktestLN02WowOnly = false
    private static let internalBacktestLT01WantThreshold = 5.0
    private static let internalBacktestLT01FineOrBetterThreshold6 = false
    private static let internalBacktestLT01HighOrBetterThreshold6 = false
    private static let internalBacktestLT01WowThreshold6 = false
    private static let internalBacktestRemoveSP06a = false
    private static let internalBacktestRemoveSP06b = false
    private static let internalBacktestSP06aUpperLowThreshold = 0.8
    private static let internalBacktestSP06aUpperHighThreshold = 0.0
    private static let internalBacktestSP06bLowerThreshold = 1.2
    private static let internalBacktestRemoveSN01a = false
    private static let internalBacktestRemoveSN01b = false
    private static let internalBacktestRemoveST02b = false
    private static let internalBacktestST02bRangeThreshold = 30.0
    private static let internalBacktestRemoveST02c = false
    private static let internalBacktestRemoveST02aScoreGate = false
    private static let internalBacktestEnableST02f = false
    private static let internalBacktestRemoveAP01a = false
    private static let internalBacktestRemoveAP01b = false
    private static let internalBacktestAP01bLowBoundary = true
    private static let internalBacktestAP02WowMinimumCount = 3
    private static let internalBacktestAP05DiffThreshold = -20.0
    private static let internalBacktestAP06MA20ZThreshold = -2.5
    private static let internalBacktestAP06MA60ZThreshold = -2.8
    private static let internalBacktestAP07MA20DiffThreshold = -8.0
    private static let internalBacktestAT01WantThreshold = 3.0
    private static let internalBacktestAT01ShortDaysThreshold = 180.0
    private static let internalBacktestAT01LongDaysThreshold = 360.0
    private static let internalBacktestAT01ROIThresholdOverride: Double? = nil
    private static let internalBacktestAT01Wow35Other325 = false
    private static let internalBacktestAT01Wow35Middle325Low30 = false
    private static let internalBacktestAE01CooldownDays = 38
    private static let internalBacktestAE03LimitOverride: Double? = nil
    private static let internalBacktestAE04ROIThreshold = -50.0
    private static let internalBacktestRemoveAE02 = false
    private static let internalBacktestRemoveAN02 = false
    private static let internalBacktestAN01Penalty = -1.0
    private static let internalBacktestAN01FineBoundary = false
    private static let internalBacktestAN01FinePenaltyM1 = false
    private static let internalBacktestAN01FinePenaltyM1NoNone = false
    private static let internalBacktestAN01FinePenaltyM1LowBelowM1 = false
    private static let internalBacktestAN01FinePenaltyM1LowBelowP1 = false
    private static let internalBacktestAN01FinePenaltyM3 = false
    private static let internalBacktestAN01HighPenaltyM3 = false
    private static let internalBacktestSN0203FineHighGroup = false
    private static let internalBacktestSN0203HighGeneralGroup = false
    private static let internalBacktestSN02WowThreshold = 7.5
    private static let internalBacktestSN02WowCapWithSN05 = false
    private static let internalBacktestSN05WeakOrBetter = false
    private static let internalBacktestHN09Offset = 0.0
    private static let internalBacktestHN09UseHigh081313 = false
    private static let internalBacktestHN09UseHigh081315 = false
    private static let internalBacktestHN09UseHigh081520 = false
    private static let internalBacktestHN09UseHigh081515 = false
    private static let internalBacktestHN09UseLow081215 = false
    private static let internalBacktestHN09HighOnly = false
    private static let internalBacktestHN09UseLow051218 = false
    private static let internalBacktestHN09LowGradeHighOffset = 0.0
#endif

    struct YahooUpdateSummary {
        var requestedStocks = 0
        var updatedStocks = 0
        var successfulStockIDs: Set<String> = []
        var marketUpdated = false
        var marketFailed = false
        var marketCalculationDeferred = false
        var quoteDates: [Date] = []
        var previousMarketQuoteDate: Date?
        var pausedForDay = false
    }

    struct YahooQuoteResult {
        let succeeded: Bool
        let updated: Bool
        var quoteDate: Date? = nil
    }

    // Version 2 unifies every volume-derived field on the same inclusive
    // sequence of authoritative TWSE daily observations. Version 3 persists
    // the causal 20-day price-path phase and its rolling continuation state;
    // existing stores must replay technical values and downstream simulation.
    // T4 separates ordinary mature-preservation from bounded-250 price paths,
    // and rebuilds only the configured visible window. Candidate until P5/E1/P6.
    fileprivate static let currentTechnicalStateVersion = 4
    // Version 11 adopts S-T01c at four agreeing sell signals instead of five.
    // Existing live stores rerun the full simulation with the S10 replay
    // semantics, retaining effective reversals and manual investments.
    // Version 12 lowers S-T01c ROI to 2.0% for none through high while wow
    // uses 2.25%; weak and below remain at 1.5%.
    // Version 13 shortens the S-T01e long-hold profit exit from 75 to 68 days.
    // Version 14 shortens the A-E01 automatic-investment cooldown from 45 to
    // 38 days while preserving the existing deep-loss exemptions and cap.
    // Version 15 narrows the A-P01b unconditional low-grade add vote from
    // weak-or-below to low-or-below; A-P01a still supplies the technical vote.
    // Version 16 requires a deeper A-T01 loss for none-or-better stocks while
    // preserving the existing -30% threshold for weak-or-lower stocks.
    // Version 17 requires one positive H vote when the trade-time Grade is
    // exactly low; every other Grade keeps the existing zero-vote threshold.
    // Version 18 suppresses the A-P08 vote at the adopted wow early boundary.
    // Version 19 fixes duplicate capital withdrawal after a reversed sell and
    // clamps calculated buy quantities so they cannot become negative.
    // Version 20 persists the Grade fit 20/125 EMA state for historical UI
    // display and offline calibration without changing any trading decision.
    // Version 21 extends L-N02 to low Grade when the previous trading day's
    // completed Grade fit trend is clearly improving or worsening.
    // Version 23 adopts H-N11: weak-or-lower Grade with a worsening warning or
    // confirmed fit trend reduces the H-buy score by one. Version 24 adopts
    // L-P10: exact weak Grade receives one L-buy point after confirmed worsening
    // clears and until worsening warns again. Version 25 adopts S-P07: a
    // worsening warning or confirmed fit trend adds one sell point. Version 26
    // extends L-P10 to exact fine while continuing to exclude none. S28 lets
    // exact wow ignore the S-N05 hold-back vote while fit trend is worsening.
    // S29 adopts S-T02e: after 90 days, existing sell votes may use an earlier
    // loss-taking eligibility boundary routed by the current valid Grade.
    // S30 keeps A-P05 for every Grade except exact wow while the decision-time
    // strategy-fit trend is in worsening warning or worsening confirmation.
    // S32 restarts worsening-confirmed bottom seeking when a rebound day's
    // fit trend drops by more than 0.3 from the previous official trade day.
    // S33 raises the shared confirmed-phase turn threshold from 0.1 to 0.3;
    // the worsening rebound reset remains a separate daily-drop threshold.
    // S34 adopts S-T02g. S35 adopts G-M02, whose rolling loss-close state
    // lowers the decision Grade during worsening-confirmed bottom seeking.
    // S36 adopts L-P11: exact wow receives one L-buy point while the
    // decision-time fit trend is in worsening-confirmed rebound.
    // S37 adopts H-N12: after the latest valid automatic full close is a loss,
    // an empty-position exact damn decision loses one H-buy point.
    // S38 adopts S-T02h: after 120 days, a position with ROI between -25% and
    // 0% and an efficiency score below -10 may use existing sell votes when
    // there has been no investment during the previous 60 trading days.
    // S39 adopts A-N03: exact wow loses one add point when A-P02 is absent and
    // the warmed decision-time fit trend is not worsening-confirmed bottom seeking.
    // S40 adopts S-P08: high-or-wow Grade receives one sell point when both the
    // stock and the latest completed market day strictly before the decision
    // are in late peak-seeking price paths.
    // S41 adopts S-P09: early bottom-seeking adds one independent sell point.
    // S42 adopts S-N01c: the prior market low equals its inclusive nine-session
    // low, for valid non-wow Grade except late peak-seeking fine/high.
    // These rules change simUpdate decisions, so existing simulation state must
    // be replayed from its start.
    // S43 adopts the HP04-H9-S4 vote suppression using the same decision preview.
    // S46 suppresses H-P02 in rated sideways phases unless H-P01 gives a vote.
    // S48 limits the H-P03a pullback suppression to a peak-late prior market day.
    // S49 adds H-N13 for flat wow peak-early decisions with both K and J Z125 > 1.8.
    // S50 adopts the frozen M3 S-T01c threshold in warmed improving pullbacks.
    // S51 adopts L-P12: flat late-rebound L confirmation after H fails.
    // S53 adds guarded local warning release in the same payload column; trading stays unchanged.
    // S55 uses same-day market OHLC, rolling extrema and price-path state in all five market votes.
    // S56: MA-confirmed local warning release and post-release price-bottom prewarning.
    // S57: recent Grade/profit stability adds a local warning-release path.
    // S58 adopts H-E01 (HC-Q10-12-F1) and requires market technical v3.
    // S60 adds S-E01 (SD-F01-R3), requiring market technical v5.
    // S61 adds S-E02 (frozen F03-R1), requiring market technical v6.
    // S62 removes L-C02 only; L-C03 and all Grade/H rules remain unchanged.
    // S64 isolates live prior-market fallback, provenance and provisional user intent.
    // Historical decisions keep exact-day market inputs.
    // S65 makes the visible first-price anniversary, T-to-S coverage and
    // partial-input completion contract persistent. Market v7 / S-E01 125+125
    // still use the old thresholds for isolated P5 diagnostics, not release.
    fileprivate static let currentSimulationStateVersion = 65
    static var technicalRuleVersion: String {
        "T\(currentTechnicalStateVersion)"
    }
    static var simulationRuleVersion: String {
        "S\(currentSimulationStateVersion)"
    }
    static var dataRuleVersion: String {
        "\(technicalRuleVersion)/\(simulationRuleVersion)"
    }
    fileprivate let context: ModelContext
    fileprivate var marketPricePathLookup: MarketPricePathLookup
    fileprivate let hasInjectedMarketLookup: Bool
    private var workerUsesSavedMarket = false
    private(set) var marketLookupReloadCount = 0
    var marketLookupObservationCount: Int { marketPricePathLookup.observations.count }
    fileprivate var marketLookupNeedsReload = false
    private var marketLookupEpoch: UInt64 = 0
    private var marketLookupRange: ClosedRange<Date>?
    fileprivate var stockCount = 0
    fileprivate var stockProgress = 0

    @MainActor init(mainContext: ModelContext, marketLookup: MarketPricePathLookup?) {
        context = mainContext
        hasInjectedMarketLookup = marketLookup != nil
        marketPricePathLookup = marketLookup ?? MarketPricePathLookup()
        marketLookupEpoch = MarketDataStore.lookupEpoch(in: mainContext)
    }

#if DEBUG
    private func researchOnMain<R: Sendable>(fallback: @autoclosure () -> R, _ operation: @MainActor () -> R) -> R {
        if context.author == "simStock3.worker-replay" { return fallback() }
        return MainActor.assumeIsolated { operation() }
    }
#endif

    // Feasibility-only context: no timer, observers, scheduling receipts or
    // persistent writes. The surrounding worker owns its own context.
    init(workerContext: ModelContext, marketLookup: MarketPricePathLookup, useSavedMarketSemantics: Bool = false) {
        self.context = workerContext
        self.hasInjectedMarketLookup = true
        self.marketPricePathLookup = marketLookup
        self.recalculationSave = {}
        self.workerUsesSavedMarket = useSavedMarketSemantics
    }

    @MainActor
    func reloadMarketPricePathLookup() {
        guard !hasInjectedMarketLookup else { return }
        guard let range = marketLookupRange else {
            marketLookupNeedsReload = false
            marketLookupEpoch = MarketDataStore.lookupEpoch(in: context)
            return
        }
        let loaded = try? MarketPricePathLookup(modelContext: context,
            from: range.lowerBound, through: range.upperBound)
        marketPricePathLookup = loaded ?? MarketPricePathLookup()
        marketLookupNeedsReload = loaded == nil
        marketLookupEpoch = MarketDataStore.lookupEpoch(in: context)
        marketLookupReloadCount += 1
    }

    /// S consumes persisted same-day values, plus the preceding stock row for
    /// its delta gate. Live fallback supplies an explicit previous market day.
    /// This is independent of the raw 250-observation market technical window.
    func prepareMarketPricePathLookup(from start: Date, through end: Date,
                                     checkPendingChanges: Bool = false) {
        guard !hasInjectedMarketLookup else { return }
        MainActor.assumeIsolated {
            let lower = twDateTime.startOfDay(start)
            let upper = twDateTime.time1330(end)
            guard lower <= upper else { return }
            let changed = marketLookupNeedsReload
                || marketLookupEpoch != MarketDataStore.lookupEpoch(in: context)
                || (checkPendingChanges && Self.hasPendingMarketChanges(in: context))
            if let range = marketLookupRange, !changed,
               range.lowerBound <= lower, range.upperBound >= upper { return }
            // Grow only for consumers in this pass; a market revision starts a new
            // requested range instead of reloading unrelated former stock windows.
            if let range = marketLookupRange, !changed {
                marketLookupRange = min(range.lowerBound, lower)...max(range.upperBound, upper)
            } else { marketLookupRange = lower...upper }
            reloadMarketPricePathLookup()
        }
    }

    func invalidateMarketPricePathLookup() {
        marketLookupNeedsReload = true
        checkedMarketObservations.removeAll()
    }

    fileprivate static func hasPendingMarketChanges(in context: ModelContext) -> Bool {
        context.insertedModelsArray.contains { $0 is MarketDay }
            || context.changedModelsArray.contains { $0 is MarketDay }
            || context.deletedModelsArray.contains { $0 is MarketDay }
    }

    @MainActor
    func reloadMarketPricePathLookupIfNeeded() {
        if !hasInjectedMarketLookup,
           marketLookupNeedsReload || marketLookupEpoch != MarketDataStore.lookupEpoch(in: context)
            || Self.hasPendingMarketChanges(in: context) {
            reloadMarketPricePathLookup()
        }
    }

    struct LiveMarketContext: Sendable {
        let asOf: Date
        let previousTradingDay: Date
    }
    var liveMarketContext: LiveMarketContext?
    // Set only from a successful, saved TWSE receipt for the current source scope.
    // Missing dates use the last actual official state; dates/prices are never cloned.
    var checkedMarketSequence: ClosedRange<Date>? {
        didSet { checkedMarketObservations.removeAll() }
    }
    private var checkedMarketObservations: [Date: MarketPricePathLookup.Observation] = [:]

    private func checkedMarketObservation(on date: Date) -> MarketPricePathLookup.Observation? {
        let key = twDateTime.startOfDay(date)
        guard let range = checkedMarketSequence, range.contains(key) else { return nil }
        // Source absence may use the prior state; a present row whose technical
        // save failed is unfinished work, not an absent source observation.
        if (!hasInjectedMarketLookup || workerUsesSavedMarket),
           (try? MarketDay.fetchSameDay(as: date, in: context)) != nil { return nil }
        if let saved = checkedMarketObservations[key] { return saved }
        let result: MarketPricePathLookup.Observation?
        if hasInjectedMarketLookup && !workerUsesSavedMarket {
            result = marketPricePathLookup.observation(before: key)
        } else if let row = try? MarketDay.fetchOfficialRawPredecessors(before: key, in: context, limit: 1).last,
                  let stocks = try? Stock.fetchGrouped(in: context),
                  let floor = MarketDataStore.requiredStartMonth(for: stocks),
                  row.dateTime >= floor, row.hasCurrentTechnicalValues {
            result = try? MarketPricePathLookup(modelContext: context, from: row.dateTime, through: row.dateTime).observation(on: row.dateTime)
        } else { result = nil }
        guard let result, result.isOfficial, result.hasSimulationValues else { return nil }
        checkedMarketObservations[key] = result
        return result
    }


    func marketObservation(on date: Date) -> MarketPricePathLookup.Observation? {
        let previous = liveMarketContext.flatMap {
            twDateTime.startOfDay(date) == twDateTime.startOfDay($0.asOf) ? $0.previousTradingDay : nil
        }
        prepareMarketPricePathLookup(from: min(date, previous ?? date), through: date)
        guard let liveMarketContext else { return marketPricePathLookup.observation(on: date) ?? checkedMarketObservation(on: date) }
        return marketPricePathLookup.liveObservation(on: date, asOf: liveMarketContext.asOf,
            previousTradingDay: liveMarketContext.previousTradingDay) ?? checkedMarketObservation(on: date)
    }

    /// Readiness and source metadata need at most the requested market day and
    /// its explicit live fallback, not the history lookup used by S/P10.
    /// Fetch current models so pending MarketDay edits cannot reuse stale values.
    func marketReadinessObservation(on date: Date) -> MarketPricePathLookup.Observation? {
        if hasInjectedMarketLookup && !workerUsesSavedMarket {
            guard let liveMarketContext else { return marketPricePathLookup.observation(on: date) ?? checkedMarketObservation(on: date) }
            return marketPricePathLookup.liveObservation(on: date, asOf: liveMarketContext.asOf,
                previousTradingDay: liveMarketContext.previousTradingDay)
        }

        func exactDay(_ dayDate: Date) -> MarketPricePathLookup.Observation? {
            guard let day = try? MarketDay.fetchSameDay(as: dayDate, in: context),
                  !context.deletedModelsArray.contains(where: { ($0 as? MarketDay) === day }),
                  day.hasCurrentTechnicalValues else { return nil }
            // Keep the same persisted inputs as MarketPricePathLookup; callers
            // still apply hasSimulationValues, including the maturity gate.
            return .init(date: day.dateTime, phase: day.pricePathPhase,
                isOfficial: day.isOfficial, quoteTime: day.quoteTime,
                indexLow: day.indexLow, indexLowMin9: day.indexLowMin9,
                indexHigh: day.indexHigh, indexHighMax9: day.indexHighMax9,
                indexLowDiffZ125: day.indexLowDiffZ125, ma20DiffMax9: day.ma20DiffMax9,
                indexHighDiffZ125: day.indexHighDiffZ125, oscZ125: day.oscZ125,
                indexHighDiff250: day.indexHighDiff250, kdJZ250: day.kdJZ250,
                priceObservationCount: day.priceObservationCount ?? 0)
        }

        let current = exactDay(date)
        guard let liveMarketContext, twDateTime.isSameDay(date, liveMarketContext.asOf) else {
            return current ?? checkedMarketObservation(on: date)
        }
        if let current,
           current.isOfficial || (current.quoteTime.map {
               $0 <= liveMarketContext.asOf.addingTimeInterval(twDateTime.quoteFutureTolerance)
           } ?? false) { return current }
        guard let previous = exactDay(liveMarketContext.previousTradingDay), previous.isOfficial,
              twDateTime.startOfDay(previous.date) < twDateTime.startOfDay(liveMarketContext.asOf) else { return nil }
        return previous
    }

    /*
     action         | tUpdate | simUpdate | simReset
     ---------------+---------+-----------+----------
     realtime       |    v    |     v     |
     newTrades      |    v    |     v     |
     allTrades      |    v    |     v     |    v
     tUpdateAll     |    v    |     v     |    v
     simTesting     |         |     v     |    v
     simUpdateAll   |         |     v     |
     simResetAll    |    v    |     v     |    v
     */

    var countTWSE:Int? = nil
    var progressTWSE:Int? = nil
    var errorTWSE:Int = 0
    fileprivate(set) var lastRecalculationTrace = RecalculationTrace()

    @discardableResult
    func recalculate(stock: Stock, plan requestedPlan: RecalculationPlan) throws -> RecalculationTrace {
        let trades = try Trade.fetchCalculationWindow(in: context, for: stock)
        return try recalculate(stock: stock, plan: requestedPlan, verifiedWindow: trades)
    }

    fileprivate func recalculate(stock: Stock, plan requestedPlan: RecalculationPlan,
                             verifiedWindow trades: [Trade]) throws -> RecalculationTrace {
        var plan = requestedPlan
        guard !trades.isEmpty else {
            lastRecalculationTrace = RecalculationTrace()
            return lastRecalculationTrace
        }

        plan = includingCompletedHistory(in: plan, stock: stock, trades: trades)

        if plan.technical != .none && stock.technicalDirtyFrom == .distantPast { plan.technical = .all }
        let dates = trades.map(\.dateTime)
        let work = resolvedTechnicalWork(stock: stock, plan: plan, trades: trades)
        let technicalWrites = work.allDates(in: dates)
        let ordinaryWrites = Set(work.ordinaryDates(in: dates))
        let pathWrites = Set(work.pricePathDates(in: dates))
        let statisticWrites = work.statisticWrites(in: dates)
        func firstIndex(onOrAfter date: Date) -> Int? {
            trades.firstIndex { $0.dateTime >= date }
        }
        if plan.technical != .none && !work.isEmpty {
            stock.technicalPendingWork = try work.encoded()
        }
        RecalculationInvalidation.stockTechnical(stock, writes: technicalWrites, trades: trades)
        if plan.technical != .none || plan.simulation != .none {
            if stock.simulationDirtyFrom == .distantPast {
                plan.simulation = .all
                plan.resetDerivedSimulationState = true
            } else {
                plan.simulation = plan.simulation.including(stock.simulationDirtyFrom)
            }
        }
        mergePendingRecalculation(stock: stock, plan: plan, trades: trades)
        let pendingTechnical = stock.technicalDirtyFrom
        let pendingTechnicalWork = stock.technicalPendingWork
        let pendingSimulation = stock.simulationDirtyFrom
        let pendingManualValidation = stock.manualIntentValidationFrom
        let technicalVersion = stock.technicalStateVersion
        let simulationVersion = stock.simulationStateVersion
        let rollingOriginBeforeReplay = stock.technicalRollingOrigin
        let userActionsBeforeReplay = trades.map { ($0, $0.simReversed, $0.simInvestByUser) }
        var completed = false
        defer {
            if !completed {
                // Restore the registered pending work, never the clean state
                // from before this request. This also protects same-process retry.
                stock.technicalDirtyFrom = pendingTechnical
                stock.technicalPendingWork = pendingTechnicalWork
                stock.simulationDirtyFrom = pendingSimulation
                stock.manualIntentValidationFrom = pendingManualValidation
                stock.technicalStateVersion = technicalVersion
                stock.simulationStateVersion = simulationVersion
                stock.technicalRollingOrigin = rollingOriginBeforeReplay
                // Validation may clear a redundant/invalid action. Until the
                // transaction saves, the original intent is still authoritative
                // for retry in this process as well as after reopening the store.
                for (trade, reversal, investment) in userActionsBeforeReplay {
                    trade.simReversed = reversal
                    trade.simInvestByUser = investment
                }
                stock.rebuildUserActionSummary(from: trades)
            }
        }
        if plan.saveResults && (pendingTechnical != nil || pendingSimulation != nil) {
            try saveRecalculation()
        }
        if Task.isCancelled {
            var trace = RecalculationTrace()
            trace.simulationDependencyIssue = .interrupted
            lastRecalculationTrace = trace
            completed = true
            return trace
        }

        var userActionSummary = UserActionRecalculationSummary()
        if !plan.deferSimulation && (plan.technical != .none || plan.simulation != .none) {
            for trade in trades where trade.isBeforeSimulationStart {
                if context.author == "simStock3.worker-replay", trade.hasNormalizedPreSimulationValues {
                    continue
                }
                let reversal = trade.simReversed
                let investment = trade.simInvestByUser
                let deferIntent = plan.resetPolicy == .preserveUserActions
                    && !trade.isBeforeConfiguredSimulationStart
                if plan.resetPolicy == .preserveUserActions && !deferIntent {
                    if !reversal.isEmpty { userActionSummary.record(.clearedInvalid) }
                    if investment != 0 { userActionSummary.record(.clearedInvalid) }
                }
                trade.setDefaultValues()
                trade.simRule = "_"
                if deferIntent {
                    trade.simReversed = reversal
                    trade.simInvestByUser = investment
                }
            }
        }
        if plan.resetPolicy == .clearUserActions && !plan.deferSimulation {
            for trade in trades where plan.simulationEnd.map({ trade.dateTime <= $0 }) ?? true {
                trade.simReversed = ""
                if trade.simInvestByUser != 0 { trade.resetInvestByUser() }
            }
            stock.simReversed = false
        }

        var trace = RecalculationTrace()
        var technicalContext = TechnicalRollingContext()
        var lastPathIndex: Int?
        for index in trades.indices {
            if Task.isCancelled { break }
            if ordinaryWrites.contains(trades[index].dateTime) {
                if index == 0 { trades[index].resetHistoricalTechnicalValues(includePricePath: false) }
                autoreleasepool { self.tUpdateOrdinary(trades, index: index) }
                trace.ordinaryTechnicalDates.append(trades[index].dateTime)
            } else if let fields = statisticWrites[trades[index].dateTime], !fields.isEmpty {
                OrdinaryTechnicalStatistic.update(fields, trades: trades, index: index)
                trace.ordinaryStatisticWrites[trades[index].dateTime] = fields
            }
            if pathWrites.contains(trades[index].dateTime) {
                if lastPathIndex != index - 1 {
                    technicalContext = .seeded(before: index, in: trades)
                }
                technicalContext.update(after: trades[index])
                lastPathIndex = index
                trace.pricePathDates.append(trades[index].dateTime)
            }
        }
        let remainingTechnicalWork = work.remaining(ordinaryDone: trace.ordinaryTechnicalDates,
            pricePathDone: trace.pricePathDates, allDates: dates, statisticsDone: trace.ordinaryStatisticWrites)
        let remainingTechnicalDirty = plan.technical == .none ? pendingTechnical
            : RecalculationCoverage.remainingDirty(pendingTechnical,
                completed: trace.technicalDates, requiredDates: technicalWrites)
        if case .all = plan.technical, plan.saveResults,
           remainingTechnicalWork.isEmpty, remainingTechnicalDirty == nil {
            stock.technicalStateVersion = Self.currentTechnicalStateVersion
        }

        let simulationStart: Int?
        if let effectiveStart = stock.effectiveSimulationStart {
            switch plan.simulation {
            case .none: simulationStart = nil
            case .all: simulationStart = firstIndex(onOrAfter: effectiveStart)
            case .from(let date): simulationStart = firstIndex(onOrAfter: max(date, effectiveStart))
            }
        } else {
            simulationStart = nil
        }
        if let simulationStart, !plan.deferSimulation {
            // Refresh once for the range this replay actually consumes. Check
            // unsaved market edits at this boundary, not for every S row.
            let firstDependency = trades[max(0, simulationStart - 1)].dateTime
            let lastDependency = min(trades.last!.dateTime, plan.simulationEnd ?? trades.last!.dateTime)
            prepareMarketPricePathLookup(from: min(firstDependency,
                liveMarketContext?.previousTradingDay ?? firstDependency), through: lastDependency,
                checkPendingChanges: true)
            var rollingContext = ReplayRollingContext.seeded(before: simulationStart, in: trades)
            for index in simulationStart..<trades.count {
                if let simulationEnd = plan.simulationEnd, trades[index].dateTime > simulationEnd { break }
                let issue: SimulationDependencyIssue? = Task.isCancelled ? .interrupted
                    : simulationDependencyIssue(trades: trades, index: index,
                        technicalPendingFrom: remainingTechnicalDirty,
                        technicalVersionIsCurrent: stock.technicalStateVersion == Self.currentTechnicalStateVersion
                            || (plan.technical == .all && remainingTechnicalDirty == nil))
                if let issue {
                    trace.blockedSimulationDate = trades[index].dateTime
                    trace.simulationDependencyIssue = issue
                    break
                }
                if trace.simulationDates.isEmpty && plan.resetDerivedSimulationState {
                    stock.simMoneyLacked = false
                    stock.simInvestExceed = 0
                }
                autoreleasepool {
                    let validation = self.simUpdate(trades, index: index, simulationContext: rollingContext.simulation)
                    self.updateStrategyFitState(trades, index: index)
                    rollingContext.simulation.update(after: trades[index])
                    if plan.resetPolicy == .preserveUserActions { userActionSummary.record(validation) }
                }
                trace.simulationDates.append(trades[index].dateTime)
            }
        }

        // Trade fields are the source of truth. Rebuild the Stock-level badges
        // after every replay so cleared or retained actions cannot leave stale
        // counters behind.
        stock.rebuildUserActionSummary(from: trades)
        trace.userActions = userActionSummary

        if plan.saveResults {
            if plan.technical != .none {
                stock.technicalPendingWork = remainingTechnicalWork.isEmpty ? nil : try remainingTechnicalWork.encoded()
                stock.technicalDirtyFrom = remainingTechnicalDirty
            }
            // S computed over a still-dirty T cannot settle its dependency.
            if stock.technicalDirtyFrom == nil {
                stock.simulationDirtyFrom = RecalculationCoverage.remainingDirty(
                    pendingSimulation, completed: trace.simulationDates,
                    requiredDates: trades.filter { !$0.isBeforeSimulationStart }.map(\.dateTime))
            }
            if case .all = plan.simulation, !plan.deferSimulation,
               stock.simulationDirtyFrom == nil, stock.technicalDirtyFrom == nil {
                stock.simulationStateVersion = Self.currentSimulationStateVersion
            }
            // T completion is independent of market/S availability. Commit the
            // origin with the actual full rolling result, never before it.
            if ordinaryWrites.count == trades.count,
               trace.ordinaryTechnicalDates.count == trades.count,
               remainingTechnicalWork.isEmpty, stock.technicalDirtyFrom == nil,
               let origin = stock.rollingOrigin(for: trades, version: Self.currentTechnicalStateVersion) {
                stock.technicalRollingOrigin = try JSONEncoder().encode(origin)
            }
            // Consume the reason only with a successfully saved complete replay.
            // Partial/failed/cancelled work retains it for the next dispatcher or restart.
            if stock.simulationDirtyFrom == nil && stock.technicalDirtyFrom == nil,
               !plan.deferSimulation, !trace.simulationDates.isEmpty {
                stock.manualIntentValidationFrom = nil
            }
            try saveRecalculation()
        }
        completed = true
        lastRecalculationTrace = trace
        return trace
    }

    @discardableResult
    func recalculate(stock: Stock, changes: TradeChangeSet) throws -> RecalculationTrace {
        let plan = try recalculationPlan(stock: stock, changes: changes)
        return try recalculate(stock: stock, plan: plan)
    }

    func recalculationPlan(stock: Stock, changes: TradeChangeSet) throws -> RecalculationPlan {
        let trades = try Trade.fetchCalculationWindow(in: context, for: stock)
        let firstStableDate = trades.first(where: \.tUpdated)?.dateTime
        // Monthly downloads may include retained rows outside the day-precise
        // setting window. Those rows do not invalidate this calculation.
        var changes = changes
        let lowerBound = twDateTime.startOfDay(stock.dateRequestStart)
        changes.insertedDates = changes.insertedDates.filter { $0 >= lowerBound }
        changes.modifiedDates = changes.modifiedDates.filter { $0 >= lowerBound }
        let insertedDays = Set(changes.insertedDates.map { twDateTime.startOfDay($0) })
        let previousRows = trades.filter { !insertedDays.contains(twDateTime.startOfDay($0.dateTime)) }
        changes.previousFirstDate = previousRows.first?.dateTime
        changes.previousLastDate = previousRows.last?.dateTime
        let effectiveStart = stock.effectiveSimulationStart ?? stock.dateStart
        var plan = changes.plan(
            simulationStart: effectiveStart,
            firstStableTechnicalDate: firstStableDate
        )

        if !changes.isEmpty,
           changes.previousFirstDate != trades.first?.dateTime
            || changes.modifiedDates.contains(where: { $0 <= (trades.first?.dateTime ?? .distantPast) }) {
            plan.simulation = .all
            plan.resetDerivedSimulationState = true
        }

        // Existing stores predate the working tUpdated marker. Migrate each stock
        // once before incremental ranges are trusted.
        if stock.technicalStateVersion < Self.currentTechnicalStateVersion,
           !changes.isEmpty {
            plan = RecalculationPlan(
                technical: .all,
                simulation: .all,
                resetDerivedSimulationState: true
            )
        } else if trades.count >= 250, firstStableDate == nil, !changes.isEmpty {
            plan = RecalculationPlan(
                technical: .all,
                simulation: .all,
                resetDerivedSimulationState: true
            )
        } else if stock.simulationStateVersion < Self.currentSimulationStateVersion,
                  !changes.isEmpty {
            plan.simulation = .all
            plan.resetDerivedSimulationState = true
        }
        if plan.technical != .none {
            if plan.technical == .all {
                plan.technicalWork = plannedTechnicalWork(stock: stock, scope: .all, trades: trades)
            } else if let first = changes.previousFirstDate, let last = changes.previousLastDate {
                // One response can contain both older history and a new tail.
                // Decompose raw changes before merging work, so grouping the
                // same inputs into one or several download batches is immaterial.
                let before = changes.insertedDates.filter { twDateTime.startOfDay($0) < twDateTime.startOfDay(first) }
                let after = changes.insertedDates.filter { twDateTime.startOfDay($0) > twDateTime.startOfDay(last) }
                let middle = changes.modifiedDates.union(changes.insertedDates.subtracting(before).subtracting(after))
                var work = plannedTechnicalWork(stock: stock, scope: .none, trades: trades)
                for (dates, isBackfill) in [(before, true), (after, false), (middle, false)] {
                    guard let start = dates.min() else { continue }
                    work.merge(plannedTechnicalWork(stock: stock,
                        scope: isBackfill ? .backfill(from: start) : .from(start),
                        trades: trades, changedDates: dates))
                }
                plan.technicalWork = work
            } else {
                plan.technicalWork = plannedTechnicalWork(stock: stock, scope: plan.technical,
                    trades: trades, changedDates: changes.changedDates)
            }
        }
        return plan
    }

    // The save seam is used only by isolated persistence-failure fixtures.
    var recalculationSave: (() throws -> Void)?
    fileprivate func saveRecalculation() throws {
        if let recalculationSave { try recalculationSave() } else { try context.save() }
    }

    /// Save source evidence before the downloader or its pending counter uses it.
    /// No technical version is required: market raw input and stock T are independent.
    func adoptLegacyHistoryCoverage(for stock: Stock, trades: [Trade], marketDays: [MarketDay]) throws {
        var coverage = stock.confirmedHistory
        guard coverage.legacyAdoptionCompleted != true else { return }
        let official = trades.filter(\.hasUsableOfficialPrice)
        let stockDates = Set(official.map { twDateTime.startOfDay($0.dateTime) })
        let marketDates = Set(marketDays.filter { $0.isOfficial && $0.hasUsableRawValues }
            .map { twDateTime.startOfDay($0.dateTime) })
        coverage.adoptLegacy(stockDates: stockDates, marketDates: marketDates,
            requestStart: max(stock.requiredTWSEHistoryStartMonth, twDateTime.startOfDay(stock.dateRequestStart)),
            through: official.last?.dateTime ?? stock.dateRequestStart)
        let previous = stock.twseHistoryCoverage
        stock.twseHistoryCoverage = try JSONEncoder().encode(coverage)
        do { try saveRecalculation() }
        catch { stock.twseHistoryCoverage = previous; throw error }
    }

    private func mergePendingRecalculation(stock: Stock, plan: RecalculationPlan, trades: [Trade]) {
        let firstTradeDate = trades.first?.dateTime
        let firstSimulationDate = trades.first { !$0.isBeforeSimulationStart }?.dateTime
        let technicalDate: Date?
        switch plan.technical {
        case .none: technicalDate = nil
        case .all: technicalDate = firstTradeDate
        case .from(let date), .backfill(let date): technicalDate = date
        }
        if let technicalDate {
            stock.technicalDirtyFrom = min(stock.technicalDirtyFrom ?? technicalDate, technicalDate)
        }
        switch plan.simulation {
        case .none: break
        case .all: RecalculationInvalidation.simulation(stock, from: firstSimulationDate ?? stock.effectiveSimulationStart ?? firstTradeDate)
        case .from(let date): RecalculationInvalidation.simulation(stock, from: date)
        }
    }

    private func includingCompletedHistory(in requestedPlan: RecalculationPlan,
                                          stock: Stock, trades: [Trade]) -> RecalculationPlan {
        var plan = requestedPlan
        if stock.needsCompletedHistoryReplay(trades: trades, version: Self.currentTechnicalStateVersion) {
            // A raw correction may already rebuild every ordinary value while
            // correctly limiting the separate bounded path. Do not enlarge
            // that valid path plan merely to establish the rolling receipt.
            let coversOrdinary = plan.technical == .all || (plan.technical != .none
                && plan.technicalWork?.ordinaryDates(in: trades.map(\.dateTime)).count == trades.count)
            if !coversOrdinary { plan.technical = .all }
            plan.simulation = .all
            plan.resetDerivedSimulationState = true
        }
        return plan
    }

    func persistDirtyState(for stock: Stock, plan requestedPlan: RecalculationPlan) throws {
        let trades = try Trade.fetchCalculationWindow(in: context, for: stock)
        let plan = includingCompletedHistory(in: requestedPlan, stock: stock, trades: trades)
        let work = resolvedTechnicalWork(stock: stock, plan: plan, trades: trades)
        if plan.technical != .none && !work.isEmpty { stock.technicalPendingWork = try work.encoded() }
        RecalculationInvalidation.stockTechnical(stock, writes: work.allDates(in: trades.map(\.dateTime)), trades: trades)
        mergePendingRecalculation(stock: stock, plan: plan, trades: trades)
        try saveRecalculation()
    }

    /// A quote replacing only the final visible day, with a verified unchanged
    /// rolling origin and no earlier pending T, has exactly one write day.
    /// Persist the identical durable work without loading the whole history.
    /// Every uncertain/migration case uses the original planner.
    func persistOrdinaryQuoteCheckpoint(stock: Stock, quote: Trade, day: Date) throws -> Bool {
        guard stock.technicalStateVersion == Self.currentTechnicalStateVersion,
              stock.simulationStateVersion == Self.currentSimulationStateVersion,
              stock.technicalDirtyFrom == nil, stock.technicalPendingWork == nil,
              !stock.requiresHistoryRebuild,
              let first = stock.calculationWindow.firstPriceDate,
              stock.savedRollingOrigin == TechnicalRollingOrigin(
                requestStart: twDateTime.startOfDay(stock.dateRequestStart),
                firstPrice: first, version: Self.currentTechnicalStateVersion)
        else { return false }
        let tail = try Trade.marketDependencyTail(in: context, for: stock, from: day)
        guard tail.count == 1, tail.first === quote,
              twDateTime.startOfDay(quote.dateTime) == day else { return false }
        let plan = RecalculationPlan(technical: .from(day), simulation: .none)
        // All ordinary and path outputs are on the final day; any derived
        // statistic dependency can only target a later, non-ordinary row.
        let work = plannedTechnicalWork(stock: stock, scope: plan.technical, trades: tail)
        stock.technicalPendingWork = try work.encoded()
        RecalculationInvalidation.stockTechnical(stock, writes: work.allDates(in: tail.map(\.dateTime)), trades: tail)
        mergePendingRecalculation(stock: stock, plan: plan, trades: tail)
        try saveRecalculation()
        return true
    }

    private func plannedTechnicalWork(stock: Stock, scope: TechnicalRecalculationScope,
                                      trades: [Trade], changedDates: Set<Date>? = nil) -> TechnicalReplayWork {
        let dates = trades.map(\.dateTime)
        var ordinary: [Date] = []
        var path: [Date] = []
        let start: Int?
        switch scope {
        case .none: start = nil
        case .all: start = trades.isEmpty ? nil : 0
        case .from(let date), .backfill(let date): start = trades.firstIndex { $0.dateTime >= date }
        }
        if let start {
            var last = trades.count - 1
            if case .backfill = scope {
                last = OrdinaryTechnicalPreservation.stopIndex(in: trades) ?? last
            }
            if start <= last { ordinary = Array(dates[start...last]) }
            if case .all = scope {
                path = dates
            } else if let changedDates {
                var indices: Set<Int> = []
                for changed in changedDates {
                    let day = twDateTime.startOfDay(changed)
                    guard let index = dates.firstIndex(where: { twDateTime.startOfDay($0) >= day }) else { continue }
                    let hasCurrentRow = twDateTime.startOfDay(dates[index]) == day
                    let last = min(trades.count - 1, index + (hasCurrentRow ? 249 : 248))
                    if index <= last { indices.formUnion(index...last) }
                }
                path = indices.sorted().map { dates[$0] }
            } else {
                // An explicit/legacy request lacks a raw-input change set.
                path = Array(dates[start...])
            }
        }
        return TechnicalReplayWork(version: Self.currentTechnicalStateVersion, configuredStart: stock.dateStart,
            ordinary: ordinary, pricePath: path, allDates: dates).includingStatisticDependencies(trades: trades)
    }

    private func resolvedTechnicalWork(stock: Stock, plan: RecalculationPlan, trades: [Trade]) -> TechnicalReplayWork {
        let empty = plannedTechnicalWork(stock: stock, scope: .none, trades: trades)
        guard plan.technical != .none else { return empty }
        if plan.technical == .all || stock.technicalDirtyFrom == .distantPast {
            return plannedTechnicalWork(stock: stock, scope: .all, trades: trades)
        }
        let known = TechnicalReplayWork.decode(stock.technicalPendingWork,
            version: Self.currentTechnicalStateVersion, configuredStart: stock.dateStart)
        if plan.resumePendingTechnicalWork, let known { return known.includingStatisticDependencies(trades: trades) }
        var request = plan.technicalWork ?? plannedTechnicalWork(stock: stock, scope: plan.technical, trades: trades)
        if let known {
            request.merge(known)
        } else if let dirty = stock.technicalDirtyFrom {
            // A pre-migration/unknown pending start has no mature-stop contract
            // to recover. Conservatively replay it without dropping the request.
            request.merge(plannedTechnicalWork(stock: stock, scope: .from(dirty), trades: trades))
        }
        return request.includingStatisticDependencies(trades: trades)
    }

    fileprivate struct RecalculationRequirements {
        let historyRebuild: Bool
        let technicalHistoryRebuild: Bool
        let completedHistoryReplay: Bool
        let technicalMigration: Bool
        let technicalVersionMigration: Bool
        let volumeStatisticsMigration: Bool
        let simulationMigration: Bool
        let isPending: Bool

        init(stock: Stock, trades: [Trade]) {
            completedHistoryReplay = stock.needsCompletedHistoryReplay(trades: trades,
                version: StockCalculationCore.currentTechnicalStateVersion)
            historyRebuild = stock.requiresHistoryRebuild
            technicalHistoryRebuild = stock.technicalDirtyFrom == .distantPast
            technicalMigration = trades.count >= 250 && !trades.contains(where: \.tUpdated)
            technicalVersionMigration = stock.technicalStateVersion
                < StockCalculationCore.currentTechnicalStateVersion
            volumeStatisticsMigration = trades.count > 1
                && trades.contains { OrdinaryTechnicalPreservation.eligibleVolume($0) && $0.volumeClose > 0 }
                && trades.dropFirst().allSatisfy { $0.vMa20 == 0 && $0.vMa60 == 0 }
            simulationMigration = stock.simulationStateVersion < StockCalculationCore.currentSimulationStateVersion
            isPending = !trades.isEmpty && (
                stock.technicalDirtyFrom != nil || stock.simulationDirtyFrom != nil
                    || completedHistoryReplay || technicalMigration || technicalVersionMigration
                    || volumeStatisticsMigration || simulationMigration
            )
        }
        func plan(for stock: Stock) -> RecalculationPlan {
            RecalculationPlan(
                technical: completedHistoryReplay || technicalHistoryRebuild || technicalMigration || technicalVersionMigration
                    || volumeStatisticsMigration ? .all : stock.technicalDirtyFrom.map { .from($0) } ?? .none,
                simulation: completedHistoryReplay || historyRebuild || technicalVersionMigration || simulationMigration
                    ? .all : stock.simulationDirtyFrom.map { .from($0) } ?? .none,
                resetDerivedSimulationState: completedHistoryReplay || technicalVersionMigration
                    || simulationMigration || stock.simulationDirtyFrom != nil,
                resumePendingTechnicalWork: true)
        }
    }

    /// Count actual replay work after all official inputs have been collected.
    /// Keep legacy-data detection identical to recovery, even without dirty flags.
    //== 五檔價格試算建議 ==
    struct P10: Sendable {
        var rule:String? = nil
        var action:String? = nil
        var date:Date? = nil
        var L:[String] = []
        var H:[String] = []
    }

    /// Shared P10 math: exact same historical tail, dependency check,
    /// independent trial values and final formal restoration on the caller's
    /// context. The main path supplies its existing ledger's cached rows.
    func calculatePriceScenarios(_ stock: Stock, trades: [Trade], onStarted: () -> Void) -> P10 {
        var p10 = P10()
        if trades.count > 0 {
            let trade = trades[trades.count - 1]
            let prior = trades[max(0, trades.count - 2)].dateTime
            prepareMarketPricePathLookup(from: min(prior,
                liveMarketContext?.previousTradingDay ?? prior), through: trade.dateTime,
                checkPendingChanges: true)
            guard !trade.isBeforeSimulationStart,
                  simulationDependencyIssue(trades: trades, index: trades.count - 1,
                    technicalPendingFrom: stock.technicalDirtyFrom,
                    technicalVersionIsCurrent: stock.technicalStateVersion == Self.currentTechnicalStateVersion) == nil else {
                return p10
            }
            let price = trade.priceClose
            let originalHigh = trade.priceHigh
            let originalLow = trade.priceLow
            let originalHighDiff = trade.tHighDiff
            let originalLowDiff = trade.tLowDiff
            let originalReversal = trade.simReversed
            let originalManualInvestment = trade.simInvestByUser
            let rollingContext = (
                try? ReplayRollingContext.seeded(
                    before: trade.dateTime,
                    for: stock,
                    in: context
                )
            ) ?? ReplayRollingContext.seeded(before: trades.count - 1, in: trades)
            guard price.isFinite, price > 0 else {
                simLog.addLog("P10 略過 \(stock.sId)\(stock.sName)：成交價無效 \(price)")
                return p10
            }
            onStarted()
            let diff = priceDiff(price)
            defer {
                // P10 temporarily tries ten nearby prices on the live Trade.
                // Recalculate once with the real quote so no scenario value or
                // derived simulation field can leak into persistent storage.
                trade.priceClose = price
                trade.priceHigh = originalHigh
                trade.priceLow = originalLow
                trade.simReversed = originalReversal
                trade.simInvestByUser = originalManualInvestment
                var formalContext = rollingContext.fork()
                tUpdate(
                    trades,
                    index: trades.count - 1,
                    technicalContext: &formalContext.technical
                )
                simUpdate(
                    trades,
                    index: trades.count - 1,
                    simulationContext: formalContext.simulation
                )
                updateStrategyFitState(trades, index: trades.count - 1)
                formalContext.simulation.update(after: trade)
                // The price trial only loads 251 rows. Older surviving manual
                // actions still contribute to the stock's badges.
                _ = try? Stock.repairUserActionSummaries(for: [stock], in: context,
                    saveChanges: context.author != "simStock3.worker-replay")
            }
            p10.date = trade.date
            for i in 1...10 {
                let d = Double(i > 5 ? i - 5 : i - 6) //-5到-1，1到5
                // Every quote is an independent what-if run. A previous
                // quote may have found an action redundant, but must not
                // remove it from the remaining quote trials.
                trade.simReversed = originalReversal
                trade.simInvestByUser = originalManualInvestment
                trade.priceHigh = originalHigh
                trade.priceLow = originalLow
                trade.priceClose = price + (d * diff)
                let overHL:Bool = (originalHighDiff == 10 && trade.priceClose > originalHigh) || (originalLowDiff == 10 && trade.priceClose < originalLow)
                if overHL {
                    continue //超過漲停或跌停的檔次就不用試算了
                }
                var scenarioContext = rollingContext.fork()
                tUpdate(
                    trades,
                    index: trades.count - 1,
                    technicalContext: &scenarioContext.technical
                )
                simUpdate(
                    trades,
                    index: trades.count - 1,
                    simulationContext: scenarioContext.simulation
                )
                updateStrategyFitState(trades, index: trades.count - 1)
                scenarioContext.simulation.update(after: trade)
                let simQty = trade.simQty
                if (simQty.action == "買" || simQty.action == "賣") {
                    let close = String(format: "%.2f", trade.priceClose)
                    let value = (simQty.action == "買" ? String(format:"%.0f",simQty.qty) : String(format:"%.1f%%",simQty.roi))
                    if trade.priceClose < price {
                        p10.L.append("\(close)\(simQty.action)\(value)")
                    } else {
                        p10.H.append("\(close)\(simQty.action)\(value)")
                    }
                    if p10.rule == nil {
                        let effectiveReversal = trade.simProvisionalEffectiveReversal ?? trade.simReversed
                        if effectiveReversal.contains("+") {
                            p10.rule = String(effectiveReversal.prefix(1))
                        } else {
                            p10.rule = trade.simRuleBuy
                        }
                    }
                    if p10.action == nil {
                        p10.action = simQty.action
                    }
                }
            }
        }
        return p10
    }

    private func priceDiff(_ price:Double) -> Double {  //每檔差額
        switch price {
        case let p where p < 10:
            return 0.01
        case let p where p < 50:
            return 0.05
        case let p where p < 100:
            return 0.1
        case let p where p < 500:
            return 0.5
        case let p where p < 1000:
            return 1
        default:
            return 5    //1000元以上檔位
        }
    }


















    private func tUpdate(
        _ trades: [Trade],
        index: Int,
        technicalContext: inout TechnicalRollingContext
    ) {
        tUpdateOrdinary(trades, index: index)
        technicalContext.update(after: trades[index])
    }

    private func tUpdateOrdinary(_ trades: [Trade], index: Int) {
        let trade = trades[index]
        let demandIndex:Double = (trade.priceHigh + trade.priceLow + (trade.priceClose * 2)) / 4    //算macd用的
        if index > 0 {
            let prev = trades[index - 1]
            let d9  = tradeIndex(9, index:index)
            let d20 = tradeIndex(20, index:index)
            let d60 = tradeIndex(60, index:index)
            //250天約是1年，375是1年半，125天是半年
            let d125 = tradeIndex(125, index: index)
            let d250 = tradeIndex(250, index: index)

            let maxDouble:Double = Double.greatestFiniteMagnitude
            let minDouble:Double = Double.leastNormalMagnitude

            var sum60:Double = 0
            var sum20:Double = 0
            //高低價本是下載股價無須置疑，但是五檔試算時，高低界線需要隨試算價而調整
            if trade.priceClose < trade.priceLow {
                trade.priceLow = trade.priceClose
            }
            if trade.priceClose > trade.priceHigh {
                trade.priceHigh = trade.priceClose
            }
            //9天最高價最低價  <-- 要先提供9天高低價計算RSV，然後才能算K,D,J
            var ma60Sum:Double = 0
            trade.tHighMax9 = trade.priceHigh
            trade.tLowMin9  = trade.priceLow
            for (i,t) in trades[d60.thisIndex...index].enumerated() {
                sum60 += t.priceClose
                if i + d60.thisIndex >= d20.thisIndex {
                    sum20 += t.priceClose
                }
                if i + d60.thisIndex >= d9.thisIndex {
                    if t.priceHigh > trade.tHighMax9 {
                        trade.tHighMax9 = t.priceHigh
                    }
                    if t.priceLow < trade.tLowMin9 {
                        trade.tLowMin9 = t.priceLow
                    }
                }
                ma60Sum += t.tMa60Diff  //但是自己的ma60Diff還是0
            }
            //最高價差、最低價差
            let nextLow  = 100 * (prev.priceClose - trade.priceLow + priceDiff(trade.priceLow)) / prev.priceClose
            let nextHigh = 100 * (trade.priceHigh + priceDiff(trade.priceHigh) - prev.priceClose) / prev.priceClose
            trade.tLowDiff  = (nextLow > 10 ? 10 : 100 * (prev.priceClose - trade.priceLow) / prev.priceClose)
            trade.tHighDiff = (nextHigh > 10 ? 10 : 100 * (trade.priceHigh - prev.priceClose) / prev.priceClose)

            //ma60,ma20
            trade.tMa60 = sum60 / d60.thisCount
            trade.tMa20 = sum20 / d20.thisCount
            trade.tMa60Diff    = round(10000 * (trade.priceClose - trade.tMa60) / trade.priceClose) / 100
            trade.tMa20Diff    = round(10000 * (trade.priceClose - trade.tMa20) / trade.priceClose) / 100

            //9天最高價最低價  <-- 要先提供9天高低價計算RSV，然後才能算K,D,J
            var kdRSV:Double = 50
            if trade.tHighMax9 != trade.tLowMin9 {
                kdRSV = 100 * (trade.priceClose - trade.tLowMin9) / (trade.tHighMax9 - trade.tLowMin9)
            }

            //k, d, j
            trade.tKdK = ((2 * prev.tKdK / 3) + (kdRSV / 3))
            trade.tKdD = ((2 * prev.tKdD / 3) + (trade.tKdK / 3))
            trade.tKdJ = ((3 * trade.tKdK) - (2 * trade.tKdD))

            //MACD
            let doubleDI:Double = 2 * demandIndex
            trade.tOscEma12 = ((11 * prev.tOscEma12) + doubleDI) / 13
            trade.tOscEma26 = ((25 * prev.tOscEma26) + doubleDI) / 27
            let dif:Double = trade.tOscEma12 - trade.tOscEma26
            let doubleDif:Double = 2 * dif
            trade.tOscMacd9 = ((8 * prev.tOscMacd9) + doubleDif) / 10
            trade.tOsc = dif - trade.tOscMacd9

            //半年、1年、1年半內的最高價、最低價到今天跌或漲了多少
            func priceHighAndLow (_ dIndex:(prevIndex:Int,prevCount:Double,thisIndex:Int,thisCount:Double)) -> (highDiff:Double, lowDiff:Double) {
                var high:Double = minDouble
                var low:Double = maxDouble
                for t in trades[dIndex.thisIndex...index] {
                    if t.priceHigh > high {
                        high = t.priceHigh
                    }
                    if t.priceLow < low {
                        low = t.priceLow
                    }
                }
                let highDiff:Double = 100 * (trade.priceClose - high) / high
                let lowDiff:Double  = 100 * (trade.priceClose - low) / low
                return (highDiff,lowDiff)
            }
            let pDiff125  = priceHighAndLow(d125)
            let pDiff250  = priceHighAndLow(d250)
            trade.tHighDiff125 = pDiff125.highDiff
            trade.tHighDiff250 = pDiff250.highDiff
            trade.tLowDiff125  = pDiff125.lowDiff
            trade.tLowDiff250  = pDiff250.lowDiff

            OrdinaryTechnicalStatistic.update(OrdinaryTechnicalStatistic.priceFields, trades: trades, index: index)

            var ma20DaysBefore: Double = 0
            if prev.tMa20Days < 0 && prev.tMa20Days > -5 && index >= Int(0 - prev.tMa20Days + 1) {
                ma20DaysBefore = trades[index - Int(0 - prev.tMa20Days + 1)].tMa20Days
            } else if prev.tMa20Days > 0 && prev.tMa20Days < 5 && index > Int(prev.tMa20Days + 1) {
                ma20DaysBefore = trades[index - Int(prev.tMa20Days + 1)].tMa20Days
            }
            if trade.tMa20 > prev.tMa20 {
                if prev.tMa20Days < 0  {
                    if prev.tMa20Days > -5 && ma20DaysBefore > 0 {
                        trade.tMa20Days = ma20DaysBefore + 1
                    } else {
                        trade.tMa20Days = 1
                    }
                } else {
                    trade.tMa20Days = prev.tMa20Days + 1
                }
            } else if trade.tMa20 < prev.tMa20 {
                if prev.tMa20Days > 0  {
                    if prev.tMa20Days < 5 && ma20DaysBefore < 0 {
                        trade.tMa20Days = ma20DaysBefore - 1
                    } else {
                        trade.tMa20Days = -1
                    }
                } else {
                    trade.tMa20Days = prev.tMa20Days - 1
                }
            } else {
                if prev.tMa20Days > 0 {
                    trade.tMa20Days = prev.tMa20Days + 1
                } else if prev.tMa20Days < 0 {
                    trade.tMa20Days = prev.tMa20Days - 1
                } else {
                    trade.tMa20Days = 0
                }
            }


            var ma60DaysBefore: Double = 0
            if prev.tMa60Days < 0 && prev.tMa60Days > -5 && index >= Int(0 - prev.tMa60Days + 1) {
                ma60DaysBefore = trades[index - Int(0 - prev.tMa60Days + 1)].tMa60Days
            } else if prev.tMa60Days > 0 && prev.tMa60Days < 5 && index >= Int(prev.tMa60Days + 1) {
                ma60DaysBefore = trades[index - Int(prev.tMa60Days + 1)].tMa60Days
            }
            if trade.tMa60 > prev.tMa60 {
                if prev.tMa60Days < 0  {
                    if prev.tMa60Days > -5 && ma60DaysBefore > 0 {
                        trade.tMa60Days = ma60DaysBefore + 1
                    } else {
                        trade.tMa60Days = 1
                    }
                } else {
                    trade.tMa60Days = prev.tMa60Days + 1
                }
            } else if trade.tMa60 < prev.tMa60 {
                if prev.tMa60Days > 0  {
                    if prev.tMa60Days < 5 && ma60DaysBefore < 0 {
                        trade.tMa60Days = ma60DaysBefore - 1
                    } else {
                        trade.tMa60Days = -1
                    }
                } else {
                    trade.tMa60Days = prev.tMa60Days - 1
                }
            } else {
                if prev.tMa60Days > 0 {
                    trade.tMa60Days = prev.tMa60Days + 1
                } else if prev.tMa60Days < 0 {
                    trade.tMa60Days = prev.tMa60Days - 1
                } else {
                    trade.tMa60Days = 0
                }
            }
            if d250.thisCount >= 250 {
                trade.tUpdated = true
            } else {
                trade.tUpdated = false
            }
        } else {
            trade.tKdK = 50
            trade.tKdD = 50
            trade.tKdJ = 50
            trade.tOscEma12 = demandIndex
            trade.tOscEma26 = demandIndex
            trade.tUpdated = false
        }

        vUpdate(trades, index: index)
    }

    /// Calculates every volume indicator from the same sequence of authoritative
    /// TWSE daily observations, including the target Trade when it is TWSE data.
    /// Yahoo intraday rows retain the most recent TWSE statistics without
    /// advancing any volume window.
    private func vUpdate(_ trades: [Trade], index: Int) {
        let trade = trades[index]

        func clear() {
            trade.vMax9 = 0
            trade.vMin9 = 0
            trade.vMa20 = 0
            trade.vMa20Days = 0
            trade.vMa20Diff = 0
            trade.vMa20DiffMax9 = 0
            trade.vMa20DiffMin9 = 0
            trade.vMa20DiffZ125 = 0
            trade.vMa20DiffZ250 = 0
            trade.vMa60 = 0
            trade.vMa60Days = 0
            trade.vMa60Diff = 0
            trade.vMa60DiffMax9 = 0
            trade.vMa60DiffMin9 = 0
            trade.vMa60DiffZ125 = 0
            trade.vMa60DiffZ250 = 0
            trade.vZ125 = 0
            trade.vZ250 = 0
        }

        let observationTargets = eligibleVolumeIndices(
            in: trades,
            through: index,
            limit: 250
        )
        guard observationTargets.first == index else {
            if index > 0 {
                copyVolumeStatistics(from: trades[index - 1], to: trade)
            } else {
                clear()
            }
            return
        }
        guard !observationTargets.isEmpty else {
            clear()
            return
        }

        func averageVolume(_ count: Int) -> Double {
            let values = observationTargets.prefix(count).map { trades[$0].volumeClose }
            return values.reduce(0, +) / Double(values.count)
        }

        let endpointVolume = trade.volumeClose
        trade.vMa20 = averageVolume(20)
        trade.vMa60 = averageVolume(60)
        trade.vMa20Diff = roundedPercentDifference(endpointVolume, trade.vMa20)
        trade.vMa60Diff = roundedPercentDifference(endpointVolume, trade.vMa60)

        if observationTargets.count > 1 {
            let previous = trades[observationTargets[1]]
            trade.vMa20Days = volumeTrendDays(
                current: trade.vMa20,
                previous: previous.vMa20,
                previousDays: previous.vMa20Days,
                observationTargets: observationTargets,
                trades: trades,
                days: \.vMa20Days
            )
            trade.vMa60Days = volumeTrendDays(
                current: trade.vMa60,
                previous: previous.vMa60,
                previousDays: previous.vMa60Days,
                observationTargets: observationTargets,
                trades: trades,
                days: \.vMa60Days
            )
        } else {
            trade.vMa20Days = 0
            trade.vMa60Days = 0
        }

        OrdinaryTechnicalStatistic.update(OrdinaryTechnicalStatistic.volumeFields, trades: trades, index: index)
    }

    private func eligibleVolumeIndices(
        in trades: [Trade],
        through index: Int,
        limit: Int
    ) -> [Int] {
        guard index >= 0, !trades.isEmpty, limit > 0 else { return [] }
        var result: [Int] = []
        for candidate in stride(from: min(index, trades.count - 1), through: 0, by: -1) {
            let observation = trades[candidate]
            if isEligibleVolumeObservation(observation) {
                result.append(candidate)
                if result.count == limit {
                    break
                }
            }
        }
        return result
    }

    private func isEligibleVolumeObservation(_ trade: Trade) -> Bool {
        OrdinaryTechnicalPreservation.eligibleVolume(trade)
    }

    private func roundedPercentDifference(_ value: Double, _ average: Double) -> Double {
        guard value != 0 else { return 0 }
        return round(10000 * (value - average) / value) / 100
    }

    private func copyVolumeStatistics(from source: Trade, to target: Trade) {
        target.vMax9 = source.vMax9
        target.vMin9 = source.vMin9
        target.vMa20 = source.vMa20
        target.vMa20Days = source.vMa20Days
        target.vMa20Diff = source.vMa20Diff
        target.vMa20DiffMax9 = source.vMa20DiffMax9
        target.vMa20DiffMin9 = source.vMa20DiffMin9
        target.vMa20DiffZ125 = source.vMa20DiffZ125
        target.vMa20DiffZ250 = source.vMa20DiffZ250
        target.vMa60 = source.vMa60
        target.vMa60Days = source.vMa60Days
        target.vMa60Diff = source.vMa60Diff
        target.vMa60DiffMax9 = source.vMa60DiffMax9
        target.vMa60DiffMin9 = source.vMa60DiffMin9
        target.vMa60DiffZ125 = source.vMa60DiffZ125
        target.vMa60DiffZ250 = source.vMa60DiffZ250
        target.vZ125 = source.vZ125
        target.vZ250 = source.vZ250
    }

    private func volumeTrendDays(
        current: Double,
        previous: Double,
        previousDays: Double,
        observationTargets: [Int],
        trades: [Trade],
        days: KeyPath<Trade, Double>
    ) -> Double {
        var daysBeforeRun = 0.0
        let runLength = Int(abs(previousDays))
        if runLength > 0,
           runLength < 5,
           observationTargets.indices.contains(runLength + 1) {
            daysBeforeRun = trades[observationTargets[runLength + 1]][keyPath: days]
        }

        if current > previous {
            if previousDays < 0 {
                return previousDays > -5 && daysBeforeRun > 0 ? daysBeforeRun + 1 : 1
            }
            return previousDays + 1
        }
        if current < previous {
            if previousDays > 0 {
                return previousDays < 5 && daysBeforeRun < 0 ? daysBeforeRun - 1 : -1
            }
            return previousDays - 1
        }
        if previousDays > 0 { return previousDays + 1 }
        if previousDays < 0 { return previousDays - 1 }
        return 0
    }

    private func volumeZScore(_ values: [Double]) -> Double {
        guard let current = values.first, !values.isEmpty else { return 0 }
        let average = values.reduce(0, +) / Double(values.count)
        let variance = values.reduce(0) { $0 + pow($1 - average, 2) } / Double(values.count)
        let standardDeviation = sqrt(variance)
        return standardDeviation == 0 ? 0 : (current - average) / standardDeviation
    }

    func tradeIndex(_ count:Double, index:Int) ->  (prevIndex:Int,prevCount:Double,thisIndex:Int,thisCount:Double) {
        let cnt:Double = (count < 1 ? 1 : round(count)) //count最小是1
        var prevIndex:Int = 0       //前第幾筆的Index不包含自己
        var prevCount:Double = 0    //前第幾筆的總筆數不包含自己
        var thisIndex:Int = 0       //前第幾筆的Index有包含自己
        var thisCount:Double = 0    //前第幾筆的總筆數有包含自己
        if index >= Int(cnt) {
            prevCount = cnt //前1天那筆開始算往前有幾筆用來平均ma60，含前1天自己
            prevIndex = index - Int(cnt)   //是自第幾筆起算
            thisCount = cnt
            thisIndex = prevIndex + 1
        } else {
            prevCount = Double(index)
            thisCount = prevCount + 1
            thisIndex = 0
            prevIndex = 0
        }
        return (prevIndex,prevCount,thisIndex,thisCount)
    }




























    @discardableResult
    private func simUpdate(
        _ trades: [Trade],
        index: Int,
        simulationContext: SimulationRollingContext = SimulationRollingContext()
    ) -> UserActionValidation {
        let trade = trades[index]
        let requestedReversal = trade.simReversed
        let requestedManualInvestment = trade.simInvestByUser
        trade.simProvisionalEffectiveInvestment = nil
        trade.simProvisionalEffectiveReversal = nil
        let marketInput = marketObservation(on: trade.dateTime)
        let isLive = liveMarketContext.map { twDateTime.startOfDay($0.asOf) == twDateTime.startOfDay(trade.dateTime) } ?? false
        let isProvisional = isLive && (trade.dataSource != "TWSE" || marketInput?.isOfficial != true
            || marketInput.map { twDateTime.startOfDay($0.date) != twDateTime.startOfDay(trade.dateTime) } == true)
        let validatesManualChange = trade.stock.manualIntentValidationFrom.map {
            twDateTime.startOfDay(trade.dateTime) >= twDateTime.startOfDay($0)
        } ?? false
        let preservesProvisionalIntent = isProvisional && !validatesManualChange
        defer {
            trade.simMarketSourceDate = marketInput?.date
            trade.simMarketQuoteTime = marketInput?.quoteTime
            trade.simMarketIsProvisional = isProvisional
            if isProvisional {
                trade.simProvisionalEffectiveInvestment = trade.simInvestByUser
                trade.simProvisionalEffectiveReversal = trade.simReversed
            }
            // Only ordinary live-price recalculation preserves an ineffective intent.
            // Explicit user changes are durable reasons, independent of the dispatcher.
            if preservesProvisionalIntent {
                trade.simReversed = requestedReversal
                trade.simInvestByUser = requestedManualInvestment
            }
        }
        var validation = UserActionValidation()
        if index == 0 || trade.isBeforeSimulationStart {
            if requestedReversal != "" {
                validation.reversal = .clearedInvalid
            }
            if requestedManualInvestment != 0 {
                validation.manualInvestment = .clearedInvalid
            }
            trade.setDefaultValues()
            trade.simRule = "_"
            if index == trades.count - 1 {
                trade.stock.simMoneyLacked = false
                trade.stock.simInvestExceed = 0
            }
            return preservesProvisionalIntent ? UserActionValidation(reversal: requestedReversal.isEmpty ? .none : .retained,
                manualInvestment: requestedManualInvestment == 0 ? .none : .retained) : validation
        }
        let prev = trades[index - 1]
        trade.resetSimValues()
        trade.simMoneyLackedCumulative = prev.simMoneyLackedCumulative
        trade.simInvestExceedCumulative = prev.simInvestExceedCumulative
        trade.rollDays = prev.rollDays
        //cost,profit,roi:等最後面更新才有效，但grade會參考到，故...
        trade.rollAmtCost = prev.rollAmtCost
        trade.rollAmtProfit = prev.rollAmtProfit
        trade.rollAmtRoi = prev.rollAmtRoi
        //cost,profit,roi:需跟著上一筆更動，期間變動重算模擬時，判斷條件才會一致
        trade.simAmtBalance = (prev.simRule == "_" ? trade.stock.moneyBase : prev.simAmtBalance)
        trade.simInvestTimes = prev.simInvestTimes
        trade.rollRounds = prev.rollRounds
        var rollAmtCost = prev.rollAmtCost * prev.rollDays
        if prev.simQtyInventory > 0 { //前筆有庫存，更新結餘
            trade.simAmtCost = prev.simAmtCost
            trade.simQtyInventory = prev.simQtyInventory
            trade.simUnitCost = prev.simUnitCost
            trade.simUnitRoi = 100 * (trade.priceClose - trade.simUnitCost) / trade.simUnitCost
            let intervalDays = Double(twDateTime.calendarDays(from: prev.date, to: trade.date))
            trade.simDays = prev.simDays + intervalDays
            trade.rollDays += intervalDays
            trade.simRuleBuy = prev.simRuleBuy
            rollAmtCost -= (prev.simAmtCost * prev.simDays)
        } else { //前筆沒有庫存，就沒有成本什麼的
            if prev.simQtySell > 0 {
                if trade.simInvestTimes > 1 {
                    trade.simInvestAdded = 1 - trade.simInvestTimes
                } else {
                    trade.simInvestAdded = 0
                    trade.simInvestTimes = 1
                }
            } else {
                trade.simInvestTimes = 1
            }
        }

//        if twDateTime.stringFromDate(trade.dateTime) == "2021/06/24" && trade.stock.sId == "1590" {
//            NSLog("\(trade.stock.sId)\(trade.stock.sName) tracking... ")
//        }

        let ma20d = trade.tMa20DiffMax9 - trade.tMa20DiffMin9
        let ma60d = trade.tMa60DiffMax9 - trade.tMa60DiffMin9

        let min9s:Int = (trade.tMa60Diff == trade.tMa60DiffMin9 ? 1 : 0) + (trade.tMa20Diff == trade.tMa20DiffMin9 ? 1 : 0) + (trade.tKdK == trade.tKdKMin9 ? 1 : 0) + (trade.tOsc == trade.tOscMin9 ? 1 : 0)

        // 決策前趨勢只作當日規則輸入；買賣完成後仍由
        // updateStrategyFitState 從同一份前日狀態產生並保存最終趨勢。
        let decisionStrategyFitTrend = previewStrategyFitTrend(trades, index: index)
        let lP10RecoveryBuyBonus = simulationContext.lP10RecoveryBuyBonus(
            decisionPhase: decisionStrategyFitTrend.phase,
            observationCount: decisionStrategyFitTrend.observationCount
        )

        let gradeLossCutPenaltyApplies =
            decisionStrategyFitTrend.phase == .worseningConfirmedSeekingBottom
        let decisionGrade = trade.grade(
            applyingSimulationGradeLossCutPenalty: gradeLossCutPenaltyApplies
                ? simulationContext.gradeLossCutPenaltyLevel : 0
        )
#if DEBUG
        let gradeActivationPassed = trade.gradeActivationPassed
        let pendingGradeDecision = researchOnMain(fallback: nil) { InternalBacktestDecisionRecorder.makeGradePending(
            trade: trade,
            grade: decisionGrade,
            activationPassed: gradeActivationPassed
        ) }
        var pendingHDecision: InternalBacktestDecisionRecorder.PendingEvent?
        var pendingLDecision: InternalBacktestDecisionRecorder.PendingEvent?
        var pendingSellDecision: InternalBacktestDecisionRecorder.PendingEvent?
        var pendingAddDecision: InternalBacktestDecisionRecorder.PendingEvent?
#endif

        //*** Z=P? ***
        //0=0.5 0.26=0.6026 [0.5=0.6915]
        //0.84=0.7995 0.85=0.8023 [1=0.8413] 1.04=0.8508 1.3=0.9032 1.45=0.9265 [1.5=0.9332]
        //1.55=0.9394 1.65=0.9505 [2=0.9772] [2.5=0.9938] [3=0.9987] [3.5=0.9998] [4=0.99997]
        //-0.84=0.2005 -0.85=0.1977 -0.67=0.2514 -0.68=0.2483

        //== 高買 ==================================================
        let gradeLowCompatibilityBoundary: Trade.Grade? = Self.internalBacktestUseScoreGradeAllCompatibility ? .fine : nil
        let gradeThreeValueHighCompatibilityBoundary: Trade.Grade? =
            (Self.internalBacktestUseScoreGradeAllCompatibility || Self.internalBacktestUseScoreGradeUpperCompatibility)
            ? .wow : nil
        let gradeWeakCompatibilityBoundary: Trade.Grade = Self.internalBacktestUseScoreGradeAllCompatibility ? .fine : .weak
        var wantH:Double = 0
#if DEBUG
        var hVotes: [InternalBacktestDecisionRecorder.Vote] = []
#endif
        func addH(_ ruleID: String, _ contribution: Double) {
            wantH += contribution
#if DEBUG
            if contribution != 0 {
                hVotes.append(.init(ruleID: ruleID, contribution: contribution))
            }
#endif
        }
        func addHCapped(_ matches: [(String, Bool)], _ total: Double) {
            let matched = matches.filter(\.1)
            guard !matched.isEmpty else { return }
            wantH += total
#if DEBUG
            let credited = total / Double(matched.count)
            hVotes.append(contentsOf: matched.map { .init(ruleID: $0.0, contribution: credited) })
#endif
        }
        let hp01LowerThreshold = trade.byGrade(grade: decisionGrade,
            lower: 0.85,
            standard: 0.75,
            unrated: gradeLowCompatibilityBoundary == .fine ? 0.85 : 0.75,
            lowerThrough: gradeLowCompatibilityBoundary ?? .weak
        ) + Self.internalBacktestHP01LowerOffset
        let hp01UpperThreshold = trade.byGrade(grade: decisionGrade,
            lower: 2,
            standard: 2.5,
            unrated: 2.5,
            lowerThrough: .low
        )
            + (decisionGrade <= .low
                ? Self.internalBacktestHP01LowGradeUpperOffset
                : Self.internalBacktestHP01OtherGradeUpperOffset)
        let hp03LowBoundary: Trade.Grade? = Self.internalBacktestHP03LowBoundaryLow
            ? .low
            : (Self.internalBacktestHP03LowBoundaryFine ? .fine : gradeLowCompatibilityBoundary)
        let hp03Threshold = trade.byGrade(grade: decisionGrade,
            lower: Self.internalBacktestHP03LowerThreshold,
            standard: Self.internalBacktestHP03RatedThreshold
                ?? Self.internalBacktestHP03OtherThreshold,
            unrated: Self.internalBacktestHP03RatedThreshold == nil
                ? (hp03LowBoundary == .fine ? -0.5 : Self.internalBacktestHP03OtherThreshold)
                : 0,
            lowerThrough: hp03LowBoundary ?? .weak
        )
        let hp01Applies = trade.tMa60DiffZ125 > hp01LowerThreshold && trade.tMa60DiffZ125 < hp01UpperThreshold
        addH("H-P01", hp01Applies ? 1 : 0) // H-P01：MA60 位於適合追高的強勢區間
        let hp02Applies = trade.tMa20Diff - trade.tMa60Diff > 1 && trade.tMa20Days > 0
        addH("H-P02", hp02Applies && !FlatHighBuyRule.suppressesVote(
            grade: decisionGrade, pricePhase: trade.pricePathPhase, hp01Applies: hp01Applies
        ) ? 1 : 0) // H-P02：短均線領先向上；有效 Grade 盤整時須 H-P01 支持
        addHCapped([
            ("H-P03a", trade.tMa60Diff > hp03Threshold && trade.tMa20Diff > hp03Threshold
                && !PullbackHighBuyRule.suppressesVote(grade: decisionGrade,
                    pricePhase: trade.pricePathPhase, decisionTrend: decisionStrategyFitTrend,
                    marketPhase: marketObservation(on: trade.dateTime)?.phase)),
            ("H-P03b", decisionGrade == .damn)
        ], 1) // H-P03a/b：均線強勢；damn 反彈容許，合計最多一分
        var hp04Vote = prev.vZ125 > (decisionGrade <= gradeWeakCompatibilityBoundary ? Self.internalBacktestHP04WeakThreshold : 1.5) ? 1.0 : 0.0
        if MarketHigh9BuyRule.suppressesVote(market: marketObservation(on: trade.dateTime),
            grade: decisionGrade, decisionPhase: decisionStrategyFitTrend.phase) { hp04Vote = 0 }
        addH("H-P04", hp04Vote) // H-P04：前一完整 TWSE 日爆量後仍維持強勢
        addH("H-N10", trade.volumeClose == trade.vMin9 ? -1 : 0) // H-N10：當日成交量創九日低點時避免追高

//        wantH += (trade.tKdJ > 105 && decisionGrade <= .weak ? -1 : 0)    //tKdJZ125也無效
        let gradeHighProtectionBoundary: Trade.Grade =
            (Self.internalBacktestUseScoreGradeAllCompatibility || Self.internalBacktestUseScoreGradeUpperCompatibility)
            ? .wow : .high
        let hn01aWorseningHighGradeApplies = decisionGrade >= .high
            && decisionStrategyFitTrend.observationCount >= StrategyFitTrendClassifier.minimumObservationCount
            && (decisionStrategyFitTrend.phase == .worseningWarning
                || decisionStrategyFitTrend.phase.isWorseningConfirmed)
        let hn01aGradeApplies = (Self.internalBacktestHN01aGradeWeakOrBelow
            ? decisionGrade <= .weak
            : (Self.internalBacktestHN01aGradeBelowWow
                ? decisionGrade < .wow
                : decisionGrade < gradeHighProtectionBoundary))
            || hn01aWorseningHighGradeApplies
        let hn02bUsesHighThreshold = Self.internalBacktestHN02bHighBoundaryLow
            ? decisionGrade <= .low
            : (Self.internalBacktestHN02bHighBoundaryFine
                ? decisionGrade <= .fine
                : decisionGrade <= gradeWeakCompatibilityBoundary)
        let hn05GradeApplies = Self.internalBacktestHN05GradeAll
            || decisionGrade >= (Self.internalBacktestHN05GradeWeakOrBetter ? .weak : .low)
        let hn06GradeBoundary = Self.internalBacktestHN06GradeBoundaryLow
            ? Trade.Grade.low
            : (Self.internalBacktestHN06GradeBoundaryFine ? Trade.Grade.fine : gradeWeakCompatibilityBoundary)
        let hc01GradeBoundary = Self.internalBacktestHC01GradeBoundaryLow
            ? Trade.Grade.low
            : (Self.internalBacktestHC01GradeBoundaryFine ? Trade.Grade.fine : gradeWeakCompatibilityBoundary)
        let hc02GradeBoundary = Self.internalBacktestHC02GradeBoundaryLow
            ? Trade.Grade.low
            : (Self.internalBacktestHC02GradeBoundaryFine ? Trade.Grade.fine : gradeWeakCompatibilityBoundary)
        let hc02EarlyStart = Self.internalBacktestHC02EarlyStart0216
            ? "0216"
            : (Self.internalBacktestHC02EarlyStart0226 ? "0226" : "0221")
        addHCapped([
            ("H-N01a", !Self.internalBacktestRemoveHN01a && trade.tOscZ125 > 1.8 && trade.tKdJZ125 > 1.5 && hn01aGradeApplies),
            ("H-N01b", trade.tKdJZ125 > Self.internalBacktestHN01bThreshold)
        ], -1) // H-N01a/b：OSC+J 過熱，或 J 單獨極端過熱，合計最多扣一分
        addHCapped([
            ("H-N02a", trade.tKdKZ125 < Self.internalBacktestHN02aThreshold),
            ("H-N02b", !Self.internalBacktestRemoveHN02b && trade.tKdKZ125 > (hn02bUsesHighThreshold ? 2 : 1.8))
        ], -1) // H-N02a/b：K 過弱或過熱，合計最多扣一分
        addH("H-N03", trade.tOscZ125 < Self.internalBacktestHN03Threshold ? -1 : 0) // H-N03：OSC 偏弱
//        wantH += (trade.tMa60DiffZ125 < -2 || trade.tMa20DiffZ125 > 3 ? -1 : 0) // H-R03（原 H-N04）：H7b 驗證後移除
        addH("H-N05", (trade.tMa60Diff == trade.tMa60DiffMin9 || trade.tMa20Diff == trade.tMa20DiffMin9 || trade.tOsc == trade.tOscMin9 || trade.tKdK == trade.tKdKMin9) && hn05GradeApplies ? -1 : 0) // H-N05：指定 Grade 範圍內，任一技術指標落到九日低點
        let hn06MA20Applies = !Self.internalBacktestRemoveHN06a && ma20d > Self.internalBacktestHN06MA20Threshold
        let hn06MA60Applies = !Self.internalBacktestRemoveHN06b && ma60d > Self.internalBacktestHN06MA60Threshold
        addHCapped([
            ("H-N06a", !Self.internalBacktestRemoveHN06 && decisionGrade <= hn06GradeBoundary && hn06MA20Applies),
            ("H-N06b", !Self.internalBacktestRemoveHN06 && decisionGrade <= hn06GradeBoundary && hn06MA60Applies)
        ], -1) // H-N06a/b：指定 Grade 範圍內的 MA20／MA60 波動擴大，合計最多扣一分
        addH("H-N07", decisionGrade == .damn && (ma20d > Self.internalBacktestHN07MA20Threshold || ma60d > 7) ? -1 : 0) // H-N07：damn 額外再扣一分
        addH("H-N08", trade.tMa20DiffZ125 > Self.internalBacktestHN08Threshold && decisionGrade <= .damn ? -1 : 0) // H-N08：damn 股票的 MA20 過熱
//        wantH += (trade.tLowDiffZ125 - trade.tHighDiffZ125 > trade.byGrade(grade: decisionGrade,lower: 1.5, standard: 2, unrated: 2) ? -1 : 0)
//        wantH += (trade.tZ125 < -2 && decisionGrade >= .none ? -1 : 0)   //*** 有效的tZ125(兩則)取代高低價差
//        wantH += (trade.tZ125 > 0 && decisionGrade >= .none && trade.tZ125 < trade.byGrade(grade: decisionGrade,standard: 1, upper: 0.5, unrated: 1, upperFrom: .wow) ? -1 : 0)
        let hn09DecisionGrade = decisionGrade
        let hn09LowGradeHighOffset = decisionGrade <= gradeWeakCompatibilityBoundary
            ? Self.internalBacktestHN09LowGradeHighOffset : 0
        let hn09HighThresholds = Self.internalBacktestHN09UseHigh081520
            ? [0.8,1.5,2.0]
            : (Self.internalBacktestHN09UseHigh081515
                ? [0.8,1.5,1.5]
                : (Self.internalBacktestHN09UseHigh081315
                    ? [0.8,1.3,1.5]
                    : (Self.internalBacktestHN09UseHigh081313
                        ? [0.8,1.3,1.3] : [0.4,1.1,1.3])))
        let hn09HighThreshold = trade.byGrade(grade: decisionGrade,
            lower: hn09HighThresholds[0],
            standard: hn09HighThresholds[1],
            upper: hn09HighThresholds[2],
            unrated: gradeLowCompatibilityBoundary == .fine
                ? hn09HighThresholds[0] : hn09HighThresholds[1],
            lowerThrough: gradeLowCompatibilityBoundary ?? .weak,
            upperFrom: gradeThreeValueHighCompatibilityBoundary ?? .high
        ) + Self.internalBacktestHN09Offset + hn09LowGradeHighOffset
        let hn09LowThresholds = Self.internalBacktestHN09UseLow051218
            ? [0.5,1.2,1.8]
            : (Self.internalBacktestHN09UseLow081215
                ? [0.8,1.2,1.5] : [0.5,1.2,1.5])
        let hn09LowThreshold = trade.byGrade(grade: decisionGrade,
            lower: hn09LowThresholds[0],
            standard: hn09LowThresholds[1],
            upper: hn09LowThresholds[2],
            unrated: gradeLowCompatibilityBoundary == .fine
                ? hn09LowThresholds[0] : hn09LowThresholds[1],
            lowerThrough: gradeLowCompatibilityBoundary ?? .weak,
            upperFrom: gradeThreeValueHighCompatibilityBoundary ?? .high
        ) + Self.internalBacktestHN09Offset
        let hn09Triggered = trade.tHighDiffZ125 > hn09HighThreshold
            && (Self.internalBacktestHN09HighOnly || trade.tLowDiffZ125 > hn09LowThreshold)
        addH("H-N09", hn09Triggered ? -1 : 0) // H-N09：價格位置過高
        let mmdd = twDateTime.stringFromDate(trade.dateTime, format: "MMdd")
        addH("H-C01", mmdd >= (decisionGrade <= hc01GradeBoundary ? "0726" : "0801") && mmdd <= "0810" ? -1 : 0) // H-C01：夏季風險扣分
        addH("H-C02", mmdd >= (decisionGrade <= hc02GradeBoundary ? hc02EarlyStart : "0226") && mmdd <= "0305" ? -1 : 0) // H-C02：春季風險扣分
        let hc03Applies = mmdd >= "0801" && mmdd <= "0831"
            && !(Self.internalBacktestHC03RemoveOverlap && mmdd <= "0810")
            && !(Self.internalBacktestHC03RemoveLate && mmdd >= "0811")
        addH("H-C03", hc03Applies ? 1 : 0) // H-C03：八月追高加分
        let hc04Applies = mmdd >= "0301" && mmdd <= "0331"
            && !(Self.internalBacktestHC04RemoveOverlap && mmdd <= "0305")
            && !(Self.internalBacktestHC04RemoveLate && mmdd >= "0306")
        addH("H-C04", hc04Applies ? 1 : 0) // H-C04：三月追高加分
        let hN11WorseningTrendIsActive =
            decisionStrategyFitTrend.observationCount >= StrategyFitTrendClassifier.minimumObservationCount
            && (decisionStrategyFitTrend.phase == .worseningWarning
                || decisionStrategyFitTrend.phase.isWorseningConfirmed)
        let hN11GradeApplies =
            decisionGrade == .none || decisionGrade == .weak
            || decisionGrade == .low || decisionGrade == .damn
        addH("H-N11", hN11WorseningTrendIsActive && hN11GradeApplies ? -1 : 0) // H-N11：低評等股票適配趨勢惡化時降低追高意願
        let hN12LossReentryPenaltyApplies =
            simulationContext.gradeLossCutPenaltyLevel > 0
            && trade.simQtyInventory == 0
            && decisionGrade == .damn
        addH("H-N12", hN12LossReentryPenaltyApplies ? -1 : 0) // H-N12：虧損完整賣出後，空手且 exact damn 時降低 H 買意願
#if DEBUG
        if let marketVote = researchOnMain(fallback: nil, { InternalMarketVoteResearch.contribution(for: .hBuy, date: trade.dateTime) }) {
            addH(InternalMarketVoteResearch.ruleID, marketVote)
        }
        researchOnMain(fallback: ()) { InternalBacktestReport.recordHN09Diagnostic(
            trade: trade,
            grade: hn09DecisionGrade,
            highThreshold: hn09HighThreshold,
            lowThreshold: hn09LowThreshold,
            currentTrigger: hn09Triggered,
            wantHWithoutHN09: wantH + (hn09Triggered ? 1 : 0)
        ) }
#endif
//        wantH += (trade.tLowDiff125 > 200 && trade.tHighDiff125 > -15 && decisionGrade >= .high ? -1 : 0)
//        wantH += (trade.tLowDiffZ125 > 3.5 && trade.tHighDiffZ125 > 1.5 ? -1 : 0)
//        wantH += (trade.tHighDiffZ125 > 1 ? -1 : 0)
//        wantH += (mmdd >= "0210" && mmdd <= "0310" ? -1 : 0)
//        wantH += (mmdd >= "0710" && mmdd <= "0810" ? -1 : 0)
//        wantH += (trade.priceHigh == trade.tHighMax9 && trade.tHighDiff < 7.5 && decisionGrade <= .damn ? -1 : 0)

        addH("H-N13", HotKJHighBuyRule.penalty(
            inventory: trade.simQtyInventory, grade: decisionGrade,
            pricePhase: trade.pricePathPhase, kZ125: trade.tKdKZ125, jZ125: trade.tKdJZ125
        ))
        let ht01WantThreshold = decisionGrade == .low || (
            Self.internalBacktestHT01WeakOrBelowThreshold1 && decisionGrade <= .weak
        ) || (
            Self.internalBacktestHT01LowOnlyThreshold1 && decisionGrade == .low
        ) ? 1.0 : Self.internalBacktestHT01WantThreshold
        let marketH = marketObservation(on: trade.dateTime)
        let hEntryDeferred = HEntryDelayRule.canOpen(qualifiedH: wantH >= ht01WantThreshold,
            inventory: trade.simQtyInventory, previousSell: prev.simQtySell,
            previousReversal: prev.simReversed, requestedReversal: requestedReversal,
            balance: trade.simAmtBalance + trade.invested * trade.stock.moneyBase,
            budget: trade.stock.moneyBase, price: trade.priceClose)
            && HEntryDelayRule.matches(marketJZ250: marketH?.kdJZ250,
                marketPhaseRaw: marketH?.phase.rawValue,
                marketObservationCount: marketH?.priceObservationCount ?? 0,
                gradeRaw: decisionGrade.rawValue, ma60Diff: trade.tMa60Diff, stockMature: index >= 249)
        let hIncrementalDeferred = HEntryDelayRule.canOpen(
            qualifiedH: wantH >= ht01WantThreshold && !hEntryDeferred,
            inventory: trade.simQtyInventory, previousSell: prev.simQtySell,
            previousReversal: prev.simReversed, requestedReversal: requestedReversal,
            balance: trade.simAmtBalance + trade.invested * trade.stock.moneyBase,
            budget: trade.stock.moneyBase, price: trade.priceClose)
            && HEntryIncrementalDelayRule.matches(dZ125: trade.tKdDZ125,
                marketHighDiff250: marketH?.indexHighDiff250 ?? .nan,
                highDiff: trade.tHighDiff, lowDiffZ250: trade.tLowDiffZ250,
                mature: index >= 249 && (marketH?.priceObservationCount ?? 0) >= 250)
        let qualifiedH = wantH >= ht01WantThreshold && !hEntryDeferred && !hIncrementalDeferred
        if qualifiedH { // H-T01：追高成立門檻；H-E01 僅限原可成交空手新倉
            trade.simRule = "H"
//            if (decisionGrade <= .weak && prev.priceClose < trade.priceClose) && (prev.simRule == "H" || prev.simRule == "I") {
//                trade.simRule = "I"
//            } else {
//                trade.simRule = "H"
//            }
        }
#if DEBUG
        pendingHDecision = researchOnMain(fallback: nil) { InternalBacktestDecisionRecorder.makePending(
            trade: trade,
            grade: decisionGrade,
            phase: .hBuy,
            score: wantH,
            threshold: ht01WantThreshold,
            plannedAction: qualifiedH ? "H" : "NONE",
            votes: hVotes,
            passedGateIDs: hEntryDeferred ? ["H-E01"] : (hIncrementalDeferred ? ["H-E02"] : (qualifiedH ? ["H-T01"] : []))
        ) }
#endif

        var lWantForAdd = Double.infinity
        if trade.simRule == "" {
            //== 低買；E-01：H 不成立才評估 L ==========================
            var wantL:Double = 0
 #if DEBUG
            var lVotes: [InternalBacktestDecisionRecorder.Vote] = []
 #endif
            func addL(_ ruleID: String, _ contribution: Double) {
                wantL += contribution
 #if DEBUG
                if contribution != 0 {
                    lVotes.append(.init(ruleID: ruleID, contribution: contribution))
                }
#endif
            }
            func addLCapped(_ matches: [(String, Bool)], _ total: Double) {
                let matched = matches.filter(\.1)
                guard !matched.isEmpty else { return }
                wantL += total
#if DEBUG
                let credited = total / Double(matched.count)
                lVotes.append(contentsOf: matched.map { .init(ruleID: $0.0, contribution: credited) })
#endif
            }
            addLCapped([
                ("L-P01a", trade.tKdJ < -1),
                ("L-P01b", trade.tKdK < 9)
            ], 1) // L-P01a/b：J 或 K 進入低檔，合計最多一分
            addL("L-P02", trade.tKdJ < -7 ? 1 : 0) // L-P02：J 進入極端低檔
            let suppressLP03InFlat = FlatLowBuyRule.suppressesVote(
                inventory: trade.simQtyInventory, pricePhase: trade.pricePathPhase,
                grade: decisionGrade, trend: decisionStrategyFitTrend
            )
            addL(
                "L-P03",
                trade.tKdKZ125 < Self.internalBacktestLP03KZ125Threshold
                    && trade.tKdKZ250 < Self.internalBacktestLP03KZ250Threshold
                    && !suppressLP03InFlat ? 1 : 0
            ) // L-P03：K 的長短期 Z 值都偏低
            addL("L-P04", trade.tKdDZ125 < Self.internalBacktestLP04DZ125Threshold && trade.tKdDZ250 < Self.internalBacktestLP04DZ250Threshold ? 1 : 0) // L-P04：D 的長短期 Z 值都偏低
            addL("L-P05", trade.tOscZ125 < Self.internalBacktestLP05OscZ125Threshold && trade.tOscZ250 < Self.internalBacktestLP05OscZ250Threshold ? 1 : 0) // L-P05：OSC 的長短期 Z 值都偏低
            addL("L-P06", trade.vZ125 < trade.byGrade(grade: decisionGrade,
                lower: -0.2,
                standard: 0.3,
                unrated: gradeLowCompatibilityBoundary == .fine ? -0.2 : 0.3,
                lowerThrough: gradeLowCompatibilityBoundary ?? .weak
            ) ? 1 : 0) // L-P06：成交量偏低
            let gradePositiveCompatibilityBoundary: Trade.Grade = Self.internalBacktestUseScoreGradeAllCompatibility ? .high : .none
            addL("L-P07", min9s >= 2 && trade.tMa60DiffZ125 > Self.internalBacktestLP07MA60Threshold && decisionGrade >= gradePositiveCompatibilityBoundary ? 1 : 0) // L-P07：多項九日低點且 MA60 未過弱
            let lp08Contribution = !Self.internalBacktestRemoveLP08 && trade.tHighDiffZ125 < trade.byGrade(grade: decisionGrade,
                lower: Self.internalBacktestLP08LowThreshold,
                standard: Self.internalBacktestLP08MiddleThreshold,
                upper: Self.internalBacktestLP08HighThreshold,
                unrated: gradeLowCompatibilityBoundary == .fine ? -1.5 : Self.internalBacktestLP08MiddleThreshold,
                lowerThrough: gradeLowCompatibilityBoundary ?? .weak,
                upperFrom: gradeThreeValueHighCompatibilityBoundary ?? .high
            ) ? 1.0 : 0.0
#if DEBUG
            let adjustedLP08Contribution = researchOnMain(fallback: lp08Contribution) { InternalBacktestCounterfactual.overrideVoteIfNeeded(
                trade: trade,
                grade: decisionGrade,
                phase: "L_BUY",
                ruleID: "L-P08",
                normalContribution: lp08Contribution
            ) }
#else
            let adjustedLP08Contribution = lp08Contribution
#endif
            addL("L-P08", adjustedLP08Contribution) // L-P08：價格位於相對低檔

            addL("L-N01", trade.tMa20Days < Self.internalBacktestLN01MA20DaysThreshold ? -1 : 0) // L-N01：MA20 長期下彎
            let ln02LowTrendMatches: Bool = {
                guard decisionGrade == .low, index > 0 else { return false }
                switch trades[index - 1].strategyFitTrendClassification {
                case .improving, .worsening:
                    return true
                case .stable, .unavailable:
                    return false
                }
            }()
            let ln02GradeMatches = (
                Self.internalBacktestLN02DamnOnly
                    ? decisionGrade == .damn
                    : (Self.internalBacktestLN02WowOnly
                        ? decisionGrade == .wow
                        : (decisionGrade <= .damn || decisionGrade >= .wow || ln02LowTrendMatches))
            )
            addL("L-N02", trade.tMa60Diff == trade.tMa60DiffMin9 && trade.tMa20Diff == trade.tMa20DiffMin9 && trade.tOsc == trade.tOscMin9 && ln02GradeMatches ? -1 : 0) // L-N02：極端評等，或 low 且前日適配趨勢明確時，多項指標同創九日低點
            addL("L-C01", !Self.internalBacktestLC01Remove && mmdd >= (decisionGrade <= gradeWeakCompatibilityBoundary ? "0726" : "0801") && mmdd <= "0815" ? -1 : 0) // L-C01：夏季風險扣分
            // S62: L-C02 retired after the isolated five-sample validation.
            let lc03RemovesEarlyOverlapForGrade =
                (Self.internalBacktestLC03RemoveC01OverlapFineOrBetter && decisionGrade >= .fine)
                || (Self.internalBacktestLC03RemoveC01OverlapNoneOrBelow && decisionGrade <= .none)
                || (Self.internalBacktestLC03RemoveC01OverlapFineOnly && decisionGrade == .fine)
                || (Self.internalBacktestLC03RemoveC01OverlapHighOrBetter && decisionGrade >= .high)
            let lc03Applies = mmdd >= "0801" && mmdd <= "0831"
                && !((Self.internalBacktestLC03RemoveC01Overlap || lc03RemovesEarlyOverlapForGrade) && mmdd <= "0815")
                && !(Self.internalBacktestLC03RemoveMiddle && mmdd >= "0816" && mmdd <= "0820")
                && !(Self.internalBacktestLC03RemoveC02Overlap && mmdd >= "0821")
            addL("L-C03", lc03Applies ? 1 : 0) // L-C03：八月承低加分
            addL("L-P09", decisionGrade >= .weak && (trade.tMa60Diff < Self.internalBacktestLP09MA60Threshold || trade.tMa20Diff < Self.internalBacktestLP09MA20Threshold) ? 1 : 0) // L-P09：良好評等股票的強烈拉回

            let currentLP10Market = marketObservation(on: trade.dateTime)
            let lp10GradeApplies = RecoveryLowBuyRule.applies(
                grade: decisionGrade, inventory: trade.simQtyInventory,
                pricePhase: trade.pricePathPhase,
                marketHigh: currentLP10Market?.indexHigh,
                marketHighMax9: currentLP10Market?.indexHighMax9)
            addL("L-P10", lp10GradeApplies ? lP10RecoveryBuyBonus : 0)
            let lp11ReboundBonus =
                decisionGrade >= .wow
                && decisionStrategyFitTrend.observationCount >= StrategyFitTrendClassifier.minimumObservationCount
                && decisionStrategyFitTrend.phase == .worseningConfirmedRebounding
                    ? 1.0 : 0.0
            addL("L-P11", lp11ReboundBonus) // L-P11：wow 股在惡化反彈期增加一票低買確認
            addL("L-P12", LateReboundLowBuyRule.contribution(
                inventory: trade.simQtyInventory, pricePhase: trade.pricePathPhase))
#if DEBUG
            if let marketVote = researchOnMain(fallback: nil, { InternalMarketVoteResearch.contribution(for: .lBuy, date: trade.dateTime) }) {
                addL(InternalMarketVoteResearch.ruleID, marketVote)
            }

#endif

            let lWantThreshold = (Self.internalBacktestLT01FineOrBetterThreshold6 && decisionGrade >= .fine)
                || (Self.internalBacktestLT01HighOrBetterThreshold6 && decisionGrade >= .high)
                || (Self.internalBacktestLT01WowThreshold6 && decisionGrade == .wow)
                ? 6.0
                : Self.internalBacktestLT01WantThreshold
            lWantForAdd = wantL
            if wantL >= lWantThreshold { // L-T01：承低成立門檻；曾考慮依 Grade 使用 5 或 6
                trade.simRule = "L"
            }
#if DEBUG
            pendingLDecision = researchOnMain(fallback: nil) { InternalBacktestDecisionRecorder.makePending(
                trade: trade,
                grade: decisionGrade,
                phase: .lBuy,
                score: wantL,
                threshold: lWantThreshold,
                plannedAction: wantL >= lWantThreshold ? "L" : "NONE",
                votes: lVotes,
                passedGateIDs: wantL >= lWantThreshold ? ["L-T01"] : [],
                technicalObservation: InternalBacktestDecisionRecorder.makeLBuyTechnicalObservation(
                    trade: trade,
                    previousClose: prev.priceClose,
                    score: wantL
                )
            ) }
#endif
        }

        let hadInventoryForSellOrAdd = trade.simQtyInventory > 0
        if hadInventoryForSellOrAdd { // E-02：持有庫存才評估賣出與加碼
            //== 賣出 ==================================================
            var wantS:Double = 0
#if DEBUG
            var sVotes: [InternalBacktestDecisionRecorder.Vote] = []
#endif
            func addS(_ ruleID: String, _ contribution: Double) {
                wantS += contribution
#if DEBUG
                if contribution != 0 {
                    sVotes.append(.init(ruleID: ruleID, contribution: contribution))
                }
#endif
            }
            func addSCapped(_ matches: [(String, Bool)], _ total: Double) {
                let matched = matches.filter(\.1)
                guard !matched.isEmpty else { return }
                wantS += total
#if DEBUG
                let credited = total / Double(matched.count)
                sVotes.append(contentsOf: matched.map { .init(ruleID: $0.0, contribution: credited) })
#endif
            }
            addS("S-P01", trade.tKdJ > 101 ? 1 : 0) // S-P01：J 絕對過熱
            addS("S-P02", trade.tKdJZ125 > 1.0 && trade.tKdJZ250 > 1.0 ? 1 : 0) // S-P02：J 長短期相對過熱
            addS("S-P03", trade.tKdKZ125 > 0.9 ? 1 : 0) // S-P03：K 半年相對過熱
            addS("S-P04", trade.tKdDZ125 > 0.9 ? 1 : 0) // S-P04：D 半年相對過熱
            addS("S-P05", trade.tOscZ125 > 0.9 && trade.tOscZ250 > 0.9 ? 1 : 0) // S-P05：OSC 長短期相對過熱
            addS(
                MarketPricePathSellRule.ruleID,
                MarketPricePathSellRule.contribution(
                    marketPhase: marketObservation(on: trade.dateTime)?.phase,
                    stockPhase: trade.pricePathPhase,
                    grade: decisionGrade
                )
            ) // S-P08：high／wow 且個股與當日大盤同為探頂後期
            addS("S-P09", PricePathBottomSellRule.contribution(stockPhase: trade.pricePathPhase))
            // S-P09：個股價格探底前期，獨立增加一分賣出意願，不限定 Grade。
#if DEBUG
            researchOnMain(fallback: ()) { InternalMarketPricePathSellCandidate.recordFormalEvaluation(
                date: trade.dateTime,
                stockPhase: trade.pricePathPhase,
                grade: decisionGrade
            ) }
#endif
            let sp06aApplies = !Self.internalBacktestRemoveSP06a
                && trade.tHighDiffZ125 > trade.byGrade(grade: decisionGrade,
                    lower: -1,
                    standard: -0.5,
                    upper: Self.internalBacktestSP06aUpperHighThreshold,
                    unrated: -0.5
                )
                && trade.tLowDiffZ125 > trade.byGrade(grade: decisionGrade,
                    lower: -0.4,
                    standard: 0.1,
                    upper: Self.internalBacktestSP06aUpperLowThreshold,
                    unrated: 0.1
                )
            let sp06bApplies = !Self.internalBacktestRemoveSP06b
                && trade.tZ125 > trade.byGrade(grade: decisionGrade,
                    lower: Self.internalBacktestSP06bLowerThreshold,
                    standard: 1.5,
                    unrated: 1.5
                )
            addSCapped([("S-P06a", sp06aApplies), ("S-P06b", sp06bApplies)], 1) // S-P06a/b：合計最多一分
            let sp07WorseningTrendIsActive =
                decisionStrategyFitTrend.observationCount >= StrategyFitTrendClassifier.minimumObservationCount
                && (decisionStrategyFitTrend.phase == .worseningWarning
                    || decisionStrategyFitTrend.phase.isWorseningConfirmed)
            addS("S-P07", sp07WorseningTrendIsActive ? 1 : 0) // S-P07：適配趨勢惡化時提高賣出意願

            var gwS01bBaseScoreBonus = 0.0
            if Self.internalBacktestGWS01 || Self.internalBacktestGWS01b {
                let previousWarningWasVisible =
                    prev.simFitObservationCount >= StrategyFitTrendClassifier.minimumObservationCount
                    && prev.strategyFitTrendPhase == .worseningWarning
                let firstVisibleWorseningWarning =
                    decisionStrategyFitTrend.observationCount >= StrategyFitTrendClassifier.minimumObservationCount
                    && decisionStrategyFitTrend.phase == .worseningWarning
                    && !previousWarningWasVisible
                if Self.internalBacktestGWS01 {
                    addS("GW-S01", firstVisibleWorseningWarning ? 1 : 0)
                } else if firstVisibleWorseningWarning {
                    gwS01bBaseScoreBonus = 1
                }
            }
            if Self.internalBacktestGWS02 {
                let previousWarningWasVisible =
                    prev.simFitObservationCount >= StrategyFitTrendClassifier.minimumObservationCount
                    && prev.strategyFitTrendPhase == .improvingWarning
                let firstVisibleImprovingWarning =
                    decisionStrategyFitTrend.observationCount >= StrategyFitTrendClassifier.minimumObservationCount
                    && decisionStrategyFitTrend.phase == .improvingWarning
                    && !previousWarningWasVisible
                addS("GW-S02", firstVisibleImprovingWarning ? -1 : 0)
            }
            let sn01aApplies = !Self.internalBacktestRemoveSN01a
                && trade.tMa60Diff == trade.tMa60DiffMin9
            let sn01bApplies = !Self.internalBacktestRemoveSN01b
                && trade.tMa20Diff == trade.tMa20DiffMin9
            addSCapped([("S-N01a", sn01aApplies), ("S-N01b", sn01bApplies)], -1) // S-N01a/b：合計最多扣一分
            addS(MarketLow9SellRule.ruleID, MarketLow9SellRule.contribution(
                originalMatched: sn01aApplies || sn01bApplies,
                market: marketObservation(on: trade.dateTime),
                stockPhase: trade.pricePathPhase,
                grade: decisionGrade
            ))
            let useScoreGradeUpperBoundary = Self.internalBacktestUseScoreGradeSellCompatibility
                || Self.internalBacktestUseScoreGradeUpperCompatibility
            let sHighOrBetterForVolume = Self.internalBacktestSN05WeakOrBetter
                ? decisionGrade >= .weak
                : decisionGrade >= .high
            let sn05Applies = trade.vZ125 > 1 && sHighOrBetterForVolume
            let sn05WorseningTrendIsActive =
                decisionStrategyFitTrend.observationCount >= StrategyFitTrendClassifier.minimumObservationCount
                && (decisionStrategyFitTrend.phase == .worseningWarning
                    || decisionStrategyFitTrend.phase.isWorseningConfirmed)
            let sn05Contribution = sn05Applies
                && !(decisionGrade == .wow && sn05WorseningTrendIsActive)
                ? -1.0 : 0.0
            addS("S-N05", sn05Contribution) // S-N05：high 以上股票放量時惜賣；wow 惡化期取消惜賣票
            let closeGainFromPrevious = 100 * (trade.priceClose - prev.priceClose) / prev.priceClose
            let sHighOrBetter = Self.internalBacktestSN0203FineHighGroup
                ? decisionGrade >= .fine
                : (Self.internalBacktestSN0203HighGeneralGroup
                    ? decisionGrade > .high
                    : (useScoreGradeUpperBoundary ? decisionGrade > .high : decisionGrade > .fine))
            let sn02CloseGainThreshold = decisionGrade == .wow
                ? Self.internalBacktestSN02WowThreshold
                : 7.5
            let sn02Applies = sHighOrBetter && closeGainFromPrevious >= sn02CloseGainThreshold
            let sn02Contribution = sn02Applies
                ? trade.byGrade(grade: decisionGrade,standard: -2, upper: -1, unrated: -2, upperFrom: .wow)
                : 0
            let capsWowMomentumVotes = Self.internalBacktestSN02WowCapWithSN05
                && decisionGrade == .wow && sn05Applies
            addS("S-N02", capsWowMomentumVotes ? 0 : sn02Contribution) // S-N02：高評等股票收盤相對昨收大漲時惜賣
            let sGeneralGrade = !sHighOrBetter
            addS("S-N03", sGeneralGrade && trade.tHighDiff >= 9 ? -1 : 0) // S-N03：一般評等股票盤中最高價相對昨收大漲時惜賣
            addS("S-N04", trade.simInvestTimes >= 4 ? -1 : 0) // S-N04：多次投入後惜賣
#if DEBUG
            if let marketVote = researchOnMain(fallback: nil, { InternalMarketVoteResearch.contribution(for: .sell, date: trade.dateTime) }) {
                addS(InternalMarketVoteResearch.ruleID, marketVote)
            }
#endif

//            let weekendDays:Double = (twDateTime.calendar.component(.weekday, from: trade.dateTime) <= 2 ? 2 : 0)
            let sHighBoundary: Trade.Grade = useScoreGradeUpperBoundary ? .wow : .high
            let sLowBoundary: Trade.Grade? = Self.internalBacktestUseScoreGradeSellCompatibility ? .fine : nil
            let wantSForBase = wantS + gwS01bBaseScoreBonus
            let sRoi22 = trade.simUnitRoi > Self.internalBacktestST01aROIThreshold
                && wantSForBase > trade.byGrade(grade: decisionGrade,
                lower: Self.internalBacktestST01aLowScoreThreshold,
                standard: Self.internalBacktestST01aGeneralScoreThreshold,
                upper: Self.internalBacktestST01aHighScoreThreshold,
                unrated: Self.internalBacktestST01aGeneralScoreThreshold,
                lowerThrough: .weak,
                upperFrom: sHighBoundary
            ) // S-T01a
            let sRoi18 = trade.simUnitRoi > 15.5 && trade.simDays < trade.byGrade(grade: decisionGrade,
                standard: 40,
                upper: 60,
                unrated: 40,
                upperFrom: sHighBoundary
            ) // S-T01f
            let sRoi13 = trade.simUnitRoi > 9.5 && trade.simDays < trade.byGrade(grade: decisionGrade,
                standard: 20,
                upper: 30,
                unrated: 20,
                upperFrom: sHighBoundary
            ) // S-T01g
            let sRoi09 = trade.simUnitRoi > 6.5 && trade.simDays < trade.byGrade(grade: decisionGrade,
                lower: 45,
                standard: 10,
                unrated: sLowBoundary == .fine ? 45 : 10,
                lowerThrough: sLowBoundary ?? .weak
            ) // S-T01h
            let sRoi03 = trade.simUnitRoi > 3.5 && (trade.tKdKZ125 > 1.5 || trade.tKdDZ125 > 1.5)
            let sRoi02BaseThreshold = trade.byGrade(grade: decisionGrade,
                lower: Self.internalBacktestST01cLowROIThreshold,
                standard: Self.internalBacktestST01cOtherROIThreshold,
                upper: Self.internalBacktestST01cHighROIThreshold,
                unrated: sLowBoundary == .fine ? 1.5 : Self.internalBacktestST01cOtherROIThreshold,
                lowerThrough: Self.internalBacktestST01cWeakUsesOtherROIThreshold
                    ? .low
                    : (sLowBoundary ?? .weak),
                upperFrom: Self.internalBacktestST01cHighROIStartsAtWow ? .wow : sHighBoundary
            )
            let sRoi02 = trade.simUnitRoi > PullbackProfitSellRule.roiThreshold(
                base: sRoi02BaseThreshold, grade: decisionGrade, holdingDays: trade.simDays,
                pricePhase: trade.pricePathPhase, trend: decisionStrategyFitTrend
            )
            let sRoi00 = trade.simUnitRoi > 0.45 && trade.simDays > 1 //(1 + weekendDays)
            let sBase5 = wantSForBase >= 6 && sRoi00 // S-T01b
            let sBase4 = wantSForBase >= Self.internalBacktestST01cScoreThreshold && sRoi02 // S-T01c
#if DEBUG
            let st01eDaysThreshold = Self.internalBacktestST01eDaysThreshold
#else
            let st01eDaysThreshold = 68.0
#endif
            let sBase3 = wantSForBase >= 4
                && (sRoi03 || (sRoi00 && trade.simDays > st01eDaysThreshold)) // S-T01d/e
            let sBase2 = wantSForBase >= 3 && (
                sRoi18 || (!Self.internalBacktestRemoveST01g && sRoi13) || sRoi09
            ) // S-T01f/g/h；Debug 候選可獨立移除 S-T01g
            let sBase = sBase5 || sBase4 || sBase3 || sBase2 || sRoi22

            let noInvested60 = simulationContext.hasNoInvestment(inPreviousTradingDays: 60)
            let noInvested45 = simulationContext.hasNoInvestment(inPreviousTradingDays: 45)
            let noInvestedAE01 = simulationContext.hasNoInvestment(
                inPreviousTradingDays: Self.internalBacktestAE01CooldownDays
            )
            let cut1a = trade.tLowDiff125 - trade.tHighDiff125 < Self.internalBacktestST02bRangeThreshold // S-T02b
            let sWeakBoundary: Trade.Grade = Self.internalBacktestUseScoreGradeSellCompatibility ? .fine : .weak
            let cut1b = trade.simUnitRoi > -15 && (decisionGrade > sWeakBoundary)
            let cut1c = trade.simUnitRoi > -20 && (trade.simDays > 300 || decisionGrade <= sWeakBoundary)
            let cut1 = cut1a && (cut1b || cut1c)
                && trade.simDays > 240 // S-T02b
            let cut2 = trade.simDays > 400
                && trade.simUnitRoi > (decisionGrade <= sWeakBoundary ? -20 : -15) // S-T02c
            let noRecentInvestment = Self.internalBacktestRemoveInvestCooldown
                || (Self.internalBacktestUseInvestCooldown45 ? noInvested45 : noInvested60)
            let sCutUsesLowThreshold = Self.internalBacktestUseScoreGradeSellCompatibility
                ? decisionGrade > .fine
                : decisionGrade >= .none
            let st02bApplies = !Self.internalBacktestRemoveST02b && cut1
            let st02cApplies = !Self.internalBacktestRemoveST02c && cut2
            let st02aScoreGateApplies = Self.internalBacktestRemoveST02aScoreGate
                || wantS >= (sCutUsesLowThreshold && trade.simDays < 400 ? 1 : 2)
            let st02eROIThreshold = decisionGrade == .weak || decisionGrade == .fine
                ? -20.0 : -17.5
            let st02eApplies = decisionGrade != .none
                && trade.simDays > 90
                && trade.simUnitRoi > st02eROIThreshold
                && st02aScoreGateApplies
            let st02gApplies =
                decisionGrade >= .high
                && trade.simDays > 120
                && trade.simUnitRoi <= st02eROIThreshold
                && st02aScoreGateApplies
            let st02hApplies =
                trade.simDays > 120
                && trade.simUnitRoi > -25
                && trade.simUnitRoi < 0
                && trade.gradeEfficiencyScore < -10
                && st02aScoreGateApplies
                && noInvested60
            let normalSCut = ((st02aScoreGateApplies && (st02bApplies || st02cApplies))
                || st02eApplies)
                && noRecentInvestment
            let sCut = normalSCut || st02gApplies || st02hApplies
                // S-T02g 不受最近加碼限制；S-T02h 固定要求最近 60 個交易日未加碼。

            var sell:Bool = sBase || sCut
            let previousMarket = marketObservation(on: prev.dateTime)
            var sellDeferred = SellDelayF01Rule.shouldSuppress(
                technicalMatch: SellDelayF01Rule.matches(
                    marketHighZ125: marketH?.indexHighDiffZ125 ?? .nan,
                    oscMax9: trade.tOscMax9, stockOscDelta: trade.tOscZ125 - prev.tOscZ125,
                    marketOscDelta: MarketPricePathLookup.oscillatorDelta(current: marketH,
                        previous: previousMarket, decisionDate: trade.dateTime),
                    mature: index >= 249 && (marketH?.priceObservationCount ?? 0) >= 250
                        && (previousMarket?.priceObservationCount ?? 0) >= 125),
                normalSell: sell, profitExit: sBase, recoveryExit: sCut,
                gradeRaw: decisionGrade.rawValue, lowDiff: trade.tLowDiff)
            #if DEBUG
            if researchOnMain(fallback: false, { InternalSE01Research.enabled }) {
                sellDeferred = researchOnMain(fallback: sellDeferred) { InternalSE01Research.suppress(stock: trade.stock.sId, date: trade.dateTime,
                    newZ: marketH?.indexHighDiffZ125 ?? .nan, oscMax9: trade.tOscMax9,
                    stockDelta: trade.tOscZ125 - prev.tOscZ125,
                    marketDelta: MarketPricePathLookup.oscillatorDelta(current: marketH,
                        previous: previousMarket, decisionDate: trade.dateTime),
                    mature: index >= 249 && (marketH?.priceObservationCount ?? 0) >= 250
                        && (previousMarket?.priceObservationCount ?? 0) >= 125,
                    normalSell: sell, profitExit: sBase, recoveryExit: sCut,
                    grade: decisionGrade.rawValue, lowDiff: trade.tLowDiff, control: sellDeferred) }
            }
            #endif
            if sellDeferred { sell = false } // S-E01: only delay normal recovery exits.
            var passedSellGates: [String] = sellDeferred ? ["S-E01"] : []
            let f03Deferred = sell && trade.simQtyInventory > 0 && SellDelayF03Rule.matches(
                ma20Max9: marketH?.ma20DiffMax9 ?? .nan,
                marketPhase: marketH?.phase.rawValue ?? 0,
                stockHigh: trade.priceHigh, stockMax9: trade.tHighMax9,
                lowZ125: marketH?.indexLowDiffZ125 ?? .nan,
                mature: index >= 249 && (marketH?.priceObservationCount ?? 0) >= 250)
            if f03Deferred { sell = false; passedSellGates.append("S-E02") }

            if sRoi22 { passedSellGates.append("S-T01a") }
            if sBase5 { passedSellGates.append("S-T01b") }
            if sBase4 { passedSellGates.append("S-T01c") }
            if sBase3 && sRoi03 { passedSellGates.append("S-T01d") }
            if sBase3 && sRoi00 && trade.simDays > st01eDaysThreshold {
                passedSellGates.append("S-T01e")
            }
            if sBase2 && sRoi18 { passedSellGates.append("S-T01f") }
            if sBase2 && !Self.internalBacktestRemoveST01g && sRoi13 {
                passedSellGates.append("S-T01g")
            }
            if sBase2 && sRoi09 { passedSellGates.append("S-T01h") }
            if st02aScoreGateApplies && (st02bApplies || st02cApplies) {
                passedSellGates.append("S-T02")
            }
            if st02eApplies { passedSellGates.append("S-T02e") }
            if st02gApplies { passedSellGates.append("S-T02g") }
            if st02hApplies { passedSellGates.append("S-T02h") }

#if DEBUG
            sell = researchOnMain(fallback: sell) { InternalBacktestCounterfactual.overrideSellIfNeeded(
                trade: trade,
                grade: decisionGrade,
                normalSell: sell
            ) }
#endif

            //== 反轉賣：先判斷未套用人工操作的正常結果，再保留、
            //   清除冗餘或清除已無法成立的操作意圖。 ==
            if requestedReversal == "S-" {
                if sell {
                    sell = false
                    validation.reversal = .retained
                } else {
                    trade.simReversed = ""
                    validation.reversal = .clearedRedundant
                }
            } else if requestedReversal == "S+" {
                if sell {
                    trade.simReversed = ""
                    validation.reversal = .clearedRedundant
                } else {
                    sell = true
                    validation.reversal = .retained
                }
            } else if requestedReversal != ""
                        && requestedReversal != "B+"
                        && requestedReversal != "B-" {
                trade.simReversed = ""
                validation.reversal = .clearedInvalid
            }
#if DEBUG
            pendingSellDecision = researchOnMain(fallback: nil) { InternalBacktestDecisionRecorder.makePending(
                trade: trade,
                grade: decisionGrade,
                phase: .sell,
                score: wantS,
                threshold: nil,
                plannedAction: sell ? "SELL" : "HOLD",
                votes: sVotes,
                passedGateIDs: passedSellGates
            ) }
#endif

            if sell {
                trade.simQtySell = trade.simQtyInventory // E-04：賣出時一次結清
                trade.simQtyInventory = 0
            } else {
                //== 加碼；E-02：同日賣出優先於加碼 ======================
                var aWant:Double = 0
#if DEBUG
                var aVotes: [InternalBacktestDecisionRecorder.Vote] = []
#endif
                func addA(_ ruleID: String, _ contribution: Double) {
                    aWant += contribution
#if DEBUG
                    if contribution != 0 {
                        aVotes.append(.init(ruleID: ruleID, contribution: contribution))
                    }
#endif
                }
                func addACapped(_ matches: [(String, Bool)], _ total: Double) {
                    let matched = matches.filter(\.1)
                    guard !matched.isEmpty else { return }
                    aWant += total
#if DEBUG
                    let credited = total / Double(matched.count)
                    aVotes.append(contentsOf: matched.map { .init(ruleID: $0.0, contribution: credited) })
#endif
                }
                let z125a = (trade.tMa20DiffZ125 < -1 ? 1 : 0) + (trade.tMa60DiffZ125 < -1 ? 1 : 0) + (trade.tKdKZ125 < -1 ? 1 : 0) + (trade.tKdDZ125 < -1 ? 1 : 0) + (trade.tKdJZ125 < -1 ? 1 : 0) + (trade.tOscZ125 < -1 ? 1 :0)
                addACapped([
                    ("A-P01a", !Self.internalBacktestRemoveAP01a && z125a >= 2),
                    (
                        "A-P01b",
                        !Self.internalBacktestRemoveAP01b
                            && decisionGrade <= (Self.internalBacktestAP01bLowBoundary
                                ? .low : gradeWeakCompatibilityBoundary)
                    )
                ], 1) // A-P01a/b：合計最多一分
                let ap02Contribution = min9s >= (decisionGrade >= .wow
                    ? Self.internalBacktestAP02WowMinimumCount : 2) ? 1.0 : 0.0
                addA("A-P02", ap02Contribution) // A-P02
                let an03Applies =
                    decisionGrade == .wow
                    && decisionStrategyFitTrend.observationCount
                        >= StrategyFitTrendClassifier.minimumObservationCount
                    && decisionStrategyFitTrend.phase != .worseningConfirmedSeekingBottom
                    && ap02Contribution == 0
                addA("A-N03", an03Applies ? -1 : 0)
                addA("A-P03", trade.simUnitRoi < -35 ? 1 : 0) // A-P03
                let gradeAddHighBoundary: Trade.Grade =
                    (Self.internalBacktestUseScoreGradeAllCompatibility || Self.internalBacktestUseScoreGradeUpperCompatibility)
                    ? .wow : .high
                addA("A-P04", trade.tHighDiffZ125 < trade.byGrade(grade: decisionGrade,
                    standard: -2,
                    upper: -2.5,
                    unrated: -2,
                    upperFrom: gradeAddHighBoundary
                ) && trade.tLowDiffZ125 > trade.byGrade(grade: decisionGrade,
                    lower: -1,
                    standard: -2,
                    unrated: -2,
                    lowerThrough: .low
                ) ? 1 : 0) // A-P04
                let ap05DeepMovingAverageDropApplies =
                    trade.tMa20Diff < Self.internalBacktestAP05DiffThreshold
                    || trade.tMa60Diff < Self.internalBacktestAP05DiffThreshold
                let ap05WorseningTrendIsActive =
                    decisionStrategyFitTrend.observationCount >= StrategyFitTrendClassifier.minimumObservationCount
                    && (decisionStrategyFitTrend.phase == .worseningWarning
                        || decisionStrategyFitTrend.phase.isWorseningConfirmed)
                let ap05Contribution = ap05DeepMovingAverageDropApplies
                    && (decisionGrade != .wow || !ap05WorseningTrendIsActive)
                    ? 1.0 : 0.0
                addA("A-P05", ap05Contribution) // A-P05
                addA("A-P06", trade.tMa20DiffZ125 < Self.internalBacktestAP06MA20ZThreshold && trade.tMa60DiffZ125 < Self.internalBacktestAP06MA60ZThreshold ? 1 : 0) // A-P06
                addA("A-P07", trade.tMa20Diff < Self.internalBacktestAP07MA20DiffThreshold && trade.tMa60Diff < -8 ? 1 : 0) // A-P07
                // A-P08's formal 38-day boundary is independent of A-E01 cooldown candidates.
                let ap08WowEarlyBoundarySuppressed = decisionGrade >= .wow
                    && trade.simDays < 38
                    && lWantForAdd < 6
                let ap08Contribution = trade.simRule == "L"
                    && trade.simUnitRoi < -25
                    && !ap08WowEarlyBoundarySuppressed ? 1.0 : 0.0
#if DEBUG
                let adjustedAP08Contribution = researchOnMain(fallback: ap08Contribution) { InternalBacktestCounterfactual.overrideVoteIfNeeded(
                    trade: trade,
                    grade: decisionGrade,
                    phase: "ADD",
                    ruleID: "A-P08",
                    normalContribution: ap08Contribution
                ) }
#else
                let adjustedAP08Contribution = ap08Contribution
#endif
                addA("A-P08", adjustedAP08Contribution) // A-P08：L買深跌加分；wow 早期邊界訊號除外
                let gradeAddPenaltyBoundary: Trade.Grade = Self.internalBacktestUseScoreGradeAllCompatibility
                    ? .high
                    : ((Self.internalBacktestAN01FineBoundary
                        || Self.internalBacktestAN01FinePenaltyM1NoNone) ? .fine : .none)
                let gradeAddPenalty = (Self.internalBacktestAN01FinePenaltyM1
                    || Self.internalBacktestAN01FinePenaltyM1NoNone) && decisionGrade >= .fine
                    ? -1.0
                    : ((Self.internalBacktestAN01FinePenaltyM3 && decisionGrade >= .fine)
                        || (Self.internalBacktestAN01HighPenaltyM3 && decisionGrade >= .high)
                        ? -3.0 : Self.internalBacktestAN01Penalty)
                let an01Contribution = Self.internalBacktestAN01FinePenaltyM1LowBelowM1
                    ? ((decisionGrade <= .low || decisionGrade >= .fine) ? -1.0 : 0)
                    : (Self.internalBacktestAN01FinePenaltyM1LowBelowP1
                        ? (decisionGrade <= .low ? 1.0 : (decisionGrade >= .fine ? -1.0 : 0))
                        : (decisionGrade >= gradeAddPenaltyBoundary ? gradeAddPenalty : 0))
                addA("A-N01", an01Contribution) // A-N01
                addA(
                    "A-N02",
                    !Self.internalBacktestRemoveAN02 && trade.tLowDiff >= 8.5 && decisionGrade <= .low
                        ? -1 : 0
                ) // A-N02
                if Self.internalBacktestGWA01 {
                    let previousWarningWasVisible =
                        prev.simFitObservationCount >= StrategyFitTrendClassifier.minimumObservationCount
                        && prev.strategyFitTrendPhase == .improvingWarning
                    let firstVisibleImprovingWarning =
                        decisionStrategyFitTrend.observationCount >= StrategyFitTrendClassifier.minimumObservationCount
                        && decisionStrategyFitTrend.phase == .improvingWarning
                        && !previousWarningWasVisible
                    addA("GW-A01", firstVisibleImprovingWarning ? 1 : 0)
                }
                if Self.internalBacktestGWA02 || Self.internalBacktestGWA02b {
                    let previousWarningWasVisible =
                        prev.simFitObservationCount >= StrategyFitTrendClassifier.minimumObservationCount
                        && prev.strategyFitTrendPhase == .worseningWarning
                    let firstVisibleWorseningWarning =
                        decisionStrategyFitTrend.observationCount >= StrategyFitTrendClassifier.minimumObservationCount
                        && decisionStrategyFitTrend.phase == .worseningWarning
                        && !previousWarningWasVisible
                    let score = Self.internalBacktestGWA02b ? -2.0 : -1.0
                    addA(Self.internalBacktestGWA02b ? "GW-A02b" : "GW-A02", firstVisibleWorseningWarning ? score : 0)
                }
#if DEBUG
                if let marketVote = researchOnMain(fallback: nil, { InternalMarketVoteResearch.contribution(for: .add, date: trade.dateTime) }) {
                    addA(InternalMarketVoteResearch.ruleID, marketVote)
                }
#endif
                let aWantWithoutAN01 = aWant - an01Contribution

                let at01ROIThreshold: Double
                if let threshold = Self.internalBacktestAT01ROIThresholdOverride {
                    at01ROIThreshold = threshold
                } else if Self.internalBacktestAT01Wow35Middle325Low30 {
                    at01ROIThreshold = decisionGrade >= .wow ? -35.0 : (decisionGrade <= .weak ? -30.0 : -32.5)
                } else if Self.internalBacktestAT01Wow35Other325 {
                    at01ROIThreshold = decisionGrade >= .wow ? -35.0 : -32.5
                } else {
                    at01ROIThreshold = decisionGrade >= .none ? -32.5 : -30.0
                }
                let aRoi30 = trade.simUnitRoi < at01ROIThreshold
                let aRoi25 = trade.simUnitRoi < -25
                    && (trade.simDays < Self.internalBacktestAT01ShortDaysThreshold
                        || trade.simDays > Self.internalBacktestAT01LongDaysThreshold)
                let aRoi = (aRoi30 || aRoi25) && aWant >= Self.internalBacktestAT01WantThreshold // A-T01

                let aLow = trade.simUnitRoi > -10 && trade.simUnitRoi < 1 && trade.simRule == "L" && aWant >= (decisionGrade <= .low ? 2 : 3) && trade.simDays < 60 // A-T02

                let addInvest = aLow || aRoi

                if addInvest {
                    trade.simRuleInvest = "A"
                } else {
                    trade.simRuleInvest = ""
                }
                if trade.simRuleInvest == "A" {
                    // A-E01～04：38 日冷卻、-45% Grade 豁免、次數上限與 -50% 全豁免。
                    let gradeAddExemptionBoundary: Trade.Grade =
                        (Self.internalBacktestUseScoreGradeAllCompatibility || Self.internalBacktestUseScoreGradeUpperCompatibility)
                        ? .high : .fine
                    let ae03Limit = Self.internalBacktestAE03LimitOverride ?? trade.stock.simInvestAuto
                    let ae02Exempted = !Self.internalBacktestRemoveAE02
                        && trade.simUnitRoi < -45
                        && decisionGrade >= gradeAddExemptionBoundary
                    if trade.simUnitRoi < Self.internalBacktestAE04ROIThreshold || ((noInvestedAE01 || ae02Exempted) && (trade.stock.simInvestAuto > 9 || trade.simInvestTimes <= ae03Limit)) {
                        trade.simInvestAdded = 1
                        if trade.stock.simInvestAuto < 10 && trade.simInvestTimes > trade.stock.simInvestAuto {
                            trade.simInvestExceedCumulative += 1
                        }
                    }
                } else {
                    trade.simInvestAdded = 0
                }
#if DEBUG
                var passedAddGates: [String] = []
                if aRoi { passedAddGates.append("A-T01") }
                if aLow { passedAddGates.append("A-T02") }
                if trade.simInvestAdded != 0 { passedAddGates.append("A-E") }
                pendingAddDecision = researchOnMain(fallback: nil) { InternalBacktestDecisionRecorder.makePending(
                    trade: trade,
                    grade: decisionGrade,
                    phase: .add,
                    score: aWant,
                    threshold: nil,
                    plannedAction: addInvest ? "ADD" : "NONE",
                    votes: aVotes,
                    passedGateIDs: passedAddGates
                ) }
#endif
#if DEBUG
                researchOnMain(fallback: ()) { InternalBacktestReport.recordAN01Diagnostic(
                    trade: trade,
                    grade: decisionGrade,
                    aWantWithoutAN01: aWantWithoutAN01,
                    currentPenalty: an01Contribution,
                    actualCandidate: addInvest,
                    actualExecuted: trade.simInvestAdded != 0
                ) }
#endif
            }
        } else if requestedReversal == "S+" || requestedReversal == "S-" {
            trade.simReversed = ""
            validation.reversal = .clearedInvalid
        }

        // Manual +1 means "add once because the automatic rule did not";
        // -1 means "cancel the automatic addition". Validate against the
        // actually executable automatic result, not merely its rule signal.
        if requestedManualInvestment != 0 {
            if !hadInventoryForSellOrAdd || trade.simQtySell > 0 {
                trade.simInvestByUser = 0
                validation.manualInvestment = .clearedInvalid
            } else if requestedManualInvestment > 0 {
                if trade.simInvestAdded > 0 {
                    trade.simInvestByUser = 0
                    validation.manualInvestment = .clearedRedundant
                } else {
                    trade.simInvestByUser = 1
                    validation.manualInvestment = .retained
                }
            } else if trade.simInvestAdded > 0 {
                trade.simInvestByUser = -1
                validation.manualInvestment = .retained
            } else {
                trade.simInvestByUser = 0
                validation.manualInvestment = .clearedRedundant
            }
        }
        if trade.invested != 0 {  //若前筆賣股則這裡抽回加碼本金，或這裡加碼則增加本金
            trade.simInvestTimes += trade.invested
            trade.simAmtBalance += (trade.invested * trade.stock.moneyBase)
        }

        var buyIt:Bool = false
        if trade.simAmtBalance > 0 && trade.simQtySell == 0 {    //有可能之前賠超過1個本金而不夠買
            if prev.simQtySell > 0 && prev.simReversed == "" { // E-03：正常賣出後下一交易日不立即買回
                buyIt = false
                trade.simRuleBuy = ""
            } else if trade.simRuleBuy == "" && (trade.simRule == "H" || trade.simRule == "L") {
                trade.simRuleBuy = trade.simRule
                buyIt = true
            } else if trade.invested > 0 {
                buyIt = true
            }
        }

        let oneFee  = round(trade.priceClose * 1.425)    // E-06：1張的手續費
        let oneCost = (trade.priceClose * 1000) + (oneFee > 20 ? oneFee : 20)  //只買1張的成本
        if buyIt && trade.simAmtBalance < oneCost {
           //錢不夠先清除buyRule以簡化後面反轉的判斷規則
            buyIt = false
            trade.simMoneyLackedCumulative = true
        }

        //== 反轉買 ==
        if requestedReversal == "B+" || requestedReversal == "B-" {
            if trade.simQtyInventory != 0 || trade.simQtySell > 0 {
                trade.simReversed = ""
                validation.reversal = .clearedInvalid
            } else if requestedReversal == "B-" {
                if buyIt {
                    buyIt = false
                    validation.reversal = .retained
                } else {
                    trade.simReversed = ""
                    validation.reversal = .clearedRedundant
                }
            } else if buyIt {
                trade.simReversed = ""
                validation.reversal = .clearedRedundant
            } else {
                buyIt = true
                trade.simRuleBuy = "R"
                validation.reversal = .retained
            }
        } else if requestedReversal != "" && validation.reversal == .none {
            trade.simReversed = ""
            validation.reversal = .clearedInvalid
        }


        if buyIt {
            // E-05：每次投入一份 moneyBase 額度、按整張成交，並受現金餘額限制。
            // money 是本次買入的可用額度；補買時可把前次零頭餘額加入本次額度。
            var money:Double = (trade.simInvestTimes * trade.stock.moneyBase) - trade.simAmtCost
            if money > trade.simAmtBalance && (trade.simReversed == "" || trade.simAmtBalance > oneCost) {
                //money(本次額度)大於本金餘額(盈餘)時：只要不是反轉買，或是反轉買而餘額足以買1張時，不必給足money以免盈餘又虛增
                money = trade.simAmtBalance

            }
            if money < oneCost && trade.simReversed == "B+" { //玩家反轉買，錢又不夠時，給足初始本金的倍數使足以至少買1張
                let oneCostBase = ceil(oneCost / trade.stock.moneyBase)
                money = oneCostBase * trade.stock.moneyBase
                trade.simInvestTimes = oneCostBase
                simLog.addLog("(\(self.stockProgress)/\(self.stockCount))\(trade.stock.sId)\(trade.stock.sName) 給足\(String(format:"%.f",oneCostBase))倍起始本金\(String(format:"%.1f",money/10000))萬元買1張：成本單價\(String(format:"%.1f",oneCost/10000))萬元")
            }
            let unitCost:Double = trade.priceClose * 1000 * 1.001425 //每張含手續費的成本
            var estimateQty = max(0, floor(money / unitCost))     //則可以買這麼多張
            let feeQty:Double = ceil(20 / (trade.priceClose * 1.425))   //20元的手續費可買這麼多張
            //手續費最少20元，買不到feeQty張數則手續費要算20元
            if estimateQty < feeQty {
                estimateQty = max(0, floor((money - 20) / (trade.priceClose * 1000)))
            }
            trade.simQtyBuy = estimateQty

            if trade.simQtyBuy == 0 && money > oneCost {
                trade.simQtyBuy = 1    //剩餘資金剛好只夠購買1張，就買咩
            }
            if trade.simQtyBuy > 0 {
                if trade.simQtyInventory == 0 { //首次買入
                    trade.simDays = 1
                    trade.rollRounds += 1
                    trade.rollDays += 1
                }
                var cost = round(trade.priceClose * trade.simQtyBuy * 1000)
                var fee = round(trade.priceClose * trade.simQtyBuy * 1000 * 0.001425)
                if fee < 20 {
                    fee = 20
                }
                cost += fee
                trade.simAmtBalance -= cost
                trade.simAmtCost += cost
                trade.simQtyInventory += trade.simQtyBuy
            } else {
                trade.simMoneyLackedCumulative = true
            }
        }
        if trade.simQtyInventory > 0 || trade.simQtySell > 0 {  //不管有沒有買賣，因為收盤價變了就需要重算報酬率
            let qty = trade.simQtyInventory > 0 ? trade.simQtyInventory : trade.simQtySell
            var fee = round(trade.priceClose * qty * 1000 * 0.001425)
            if fee < 20 {   //這是賣時的手續費
                fee = 20
            }
            let tax = round(trade.priceClose * qty * 1000 * 0.003)
            trade.simAmtProfit = (trade.priceClose * qty * 1000) - trade.simAmtCost - fee - tax
            trade.simAmtRoi = 100 * trade.simAmtProfit / trade.simAmtCost
            trade.simUnitCost = trade.simAmtCost / (1000 * qty) //就是除以1000股然後四捨五入到小數2位
            trade.simUnitRoi = 100 * (trade.priceClose - trade.simUnitCost) / trade.simUnitCost
            if trade.simQtySell > 0 {
                trade.simAmtBalance += (trade.priceClose * trade.simQtySell * 1000) - fee - tax
            }
        }

        //== 更新累計數值 ==
//        if twDateTime.stringFromDate(trade.dateTime) == "2020/05/28" && trade.stock.sId == "1476" {
//            NSLog("\(trade.stock.sId)\(trade.stock.sName) debug ... ")
//        }
        if trade.rollDays > 0 {
            trade.rollAmtCost = (rollAmtCost + (trade.simAmtCost * trade.simDays)) / trade.rollDays
        }
        if trade.rollAmtCost > 0 {
            //即使simQtyInventory是0也可能是剛賣出，所以還是要重算累計損益
            //剛賣時損益已計入simAmtBalance故不要重複計算
            //算rollAmtProfit是先加總現值再扣本金，故需計入simAmtCost
            trade.rollAmtProfit = (trade.simQtyInventory == 0 ? 0 : (trade.simAmtProfit + trade.simAmtCost)) + trade.simAmtBalance - (trade.simInvestTimes * trade.stock.moneyBase)
            trade.rollAmtRoi = 100 * trade.rollAmtProfit / trade.rollAmtCost
        }
        trade.stock.simMoneyLacked = trade.simMoneyLackedCumulative
        trade.stock.simInvestExceed = trade.simInvestExceedCumulative
#if DEBUG
        researchOnMain(fallback: ()) { InternalBacktestDecisionRecorder.updateStrategyFitState(after: trade) }
        researchOnMain(fallback: ()) { InternalBacktestDecisionRecorder.append(
            pendingGradeDecision,
            executedAction: gradeActivationPassed ? "GRADE" : "NONE"
        ) }
        researchOnMain(fallback: ()) { InternalBacktestDecisionRecorder.append(
            pendingHDecision,
            executedAction: trade.simQtyBuy > 0 && trade.simRuleBuy == "H" ? "BUY" : "NONE"
        ) }
        researchOnMain(fallback: ()) { InternalBacktestDecisionRecorder.append(
            pendingLDecision,
            executedAction: trade.simQtyBuy > 0 && trade.simRuleBuy == "L" ? "BUY" : "NONE"
        ) }
        researchOnMain(fallback: ()) { InternalBacktestDecisionRecorder.append(
            pendingSellDecision,
            executedAction: trade.simQtySell > 0 ? "SELL" : "NONE"
        ) }
        researchOnMain(fallback: ()) { InternalBacktestDecisionRecorder.append(
            pendingAddDecision,
            executedAction: trade.simInvestAdded != 0 ? "ADD" : "NONE"
        ) }
#endif
        return preservesProvisionalIntent ? UserActionValidation(reversal: requestedReversal.isEmpty ? .none : .retained,
                manualInvestment: requestedManualInvestment == 0 ? .none : .retained) : validation
    }
}

/// One ordinary foreground stock at a time. Only IDs, values and saved
/// evidence cross executors. The main price lease remains held while awaiting
/// prepare/commit; the worker never shares its models or ModelContext.
actor IntradayReplayWorker {
    nonisolated let queue = DispatchSerialQueue(label: "simStock3.intraday.replay")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    private let container: ModelContainer
    private var pendingContext: ModelContext?
    init(container: ModelContainer) { self.container = container }

    struct Prepared: Sendable {
        let trace: RecalculationTrace
        let scenarioEvaluated: Bool
        let scenarioExecuted: Bool
        let scenarioCertified: Bool
        let changedDates: [Date]
        let window: CalculationWindow
        let latestOfficial: Date?
        let completedWork: Bool
    }

    func prepare(stockID: PersistentIdentifier, quoteID: PersistentIdentifier,
                 asOf: Date, live: StockCalculationCore.LiveMarketContext?,
                 checked: ClosedRange<Date>?, listingExclusion: Bool,
                 lookup: MarketPricePathLookup, injectedLookup: Bool,
                 scenarioIDs: [PersistentIdentifier]?, skipScenario: Bool,
                 ordinaryOnly: Bool = true) throws -> Prepared? {
        discard()
        let c = ModelContext(container)
        c.author = "simStock3.worker-replay"
        c.autosaveEnabled = false
        var keep = false
        defer { if !keep { c.rollback() } }
        try Task.checkCancellation()
        guard let stock = c.model(for: stockID) as? Stock,
              let quote = c.model(for: quoteID) as? Trade,
              quote.stock === stock,
              !ordinaryOnly || twDateTime.isSameDay(quote.dateTime, asOf) else { return nil }
        stock.workerExcludesPreListingMonths = listingExclusion
        let rows = try Trade.fetchCalculationWindow(in: c, for: stock)
        guard rows.last?.persistentModelID == quoteID,
              Set(rows.map(\.dateTime)).count == rows.count else { return nil }
        stock.installCalculationWindow(from: rows)
        let needs = StockCalculationCore.RecalculationRequirements(stock: stock, trades: rows)
        let today = twDateTime.startOfDay(asOf)
        guard !ordinaryOnly || (!needs.historyRebuild && !needs.completedHistoryReplay
              && !needs.technicalMigration && !needs.technicalVersionMigration
              && !needs.volumeStatisticsMigration && !needs.simulationMigration
              && stock.technicalDirtyFrom.map({ $0 >= today }) != false
              && stock.simulationDirtyFrom.map({ $0 >= today }) != false
              && stock.manualIntentValidationFrom.map({ $0 >= today }) != false) else { return nil }
        let workerLookup: MarketPricePathLookup
        if !ordinaryOnly, !injectedLookup, let first = rows.first, let last = rows.last {
            workerLookup = try MarketPricePathLookup(modelContext: c,
                from: min(twDateTime.startOfDay(first.dateTime), live?.previousTradingDay ?? first.dateTime),
                through: max(twDateTime.time1330(last.dateTime), live?.asOf ?? last.dateTime))
        } else { workerLookup = lookup }
        let technical = StockCalculationCore(workerContext: c, marketLookup: workerLookup,
                                             useSavedMarketSemantics: !injectedLookup)
        technical.liveMarketContext = live
        technical.checkedMarketSequence = checked
        let trace: RecalculationTrace
        if needs.isPending {
            let plan = needs.plan(for: stock)
            trace = try technical.recalculate(stock: stock, plan: plan, verifiedWindow: rows)
        } else { trace = RecalculationTrace() }
        try Task.checkCancellation()
        // Any unexpected historical replay stays on the established recovery
        // path; the worker context has not written even a pending marker.
        guard !ordinaryOnly || (trace.technicalDates + trace.simulationDates).allSatisfy({
            twDateTime.startOfDay($0) == today
        }) else { return nil }
        var executed = false
        var certified = false
        var evaluated = false
        if ordinaryOnly, live != nil, stock.technicalDirtyFrom == nil, stock.simulationDirtyFrom == nil,
           trace.simulationDependencyIssue == nil,
           technical.marketReadinessObservation(on: quote.dateTime)?.hasSimulationValues == true {
            if IntradayScenarioPolicy.permits(quote, asOf: asOf) {
                if !skipScenario || needs.isPending {
                    let tail = Array(rows.suffix(251))
                    // The main ledger keeps the preceding day's historical IDs.
                    // Materialize from the already loaded worker window and
                    // verify membership; a changed window may not reuse a receipt.
                    let cached = scenarioIDs.flatMap { ids -> [Trade]? in
                        let byID = Dictionary(uniqueKeysWithValues: tail.map { ($0.persistentModelID, $0) })
                        let restored = ids.compactMap { byID[$0] }
                        return restored.map(\.persistentModelID) == tail.map(\.persistentModelID) ? restored : nil
                    }
                    let p10 = technical.calculatePriceScenarios(stock, trades: cached ?? tail) { executed = true }
                    if p10.action != nil {
                        stock.p10Action = p10.action; stock.p10Date = p10.date
                        stock.p10L = p10.L.joined(separator: "|"); stock.p10H = p10.H.joined(separator: "|")
                        stock.p10Rule = p10.rule
                    } else if stock.p10Action != nil { stock.p10Reset() }
                    certified = p10.date != nil
                }
                evaluated = true
            } else {
                if stock.p10Date != nil || stock.p10Action != nil { stock.p10Reset() }
                evaluated = true
            }
        }
        try Task.checkCancellation()
        // A stock replay may never write a second stock or a MarketDay.
        guard c.insertedModelsArray.isEmpty, c.deletedModelsArray.isEmpty,
              c.changedModelsArray.allSatisfy({ model in
                  if let changed = model as? Trade { return changed.stock === stock }
                  return (model as? Stock) === stock
              }) else { return nil }
        let changedDates = c.changedModelsArray.compactMap { ($0 as? Trade)?.dateTime }
        pendingContext = c
        keep = true
        return Prepared(trace: trace, scenarioEvaluated: evaluated, scenarioExecuted: executed,
            scenarioCertified: certified, changedDates: changedDates,
            window: stock.calculationWindow,
            latestOfficial: rows.last(where: \.hasUsableOfficialPrice)?.dateTime,
            completedWork: !StockCalculationCore.RecalculationRequirements(stock: stock, trades: rows).isPending)
    }

    func commit() throws {
        guard let c = pendingContext else { throw CocoaError(.fileNoSuchFile) }
        defer { pendingContext = nil }
        do { try Task.checkCancellation(); if c.hasChanges { try c.save() } }
        catch { c.rollback(); throw error }
    }

    func discard() { pendingContext?.rollback(); pendingContext = nil }
}

// Network, timers, UI callbacks and the normal ModelContext stay MainActor.
// Workers can construct StockCalculationCore but never this facade.
@MainActor final class Technical {
    // The UI-facing facade owns its main-context core. The worker creates
    // an entirely separate core/context; no instance is ever shared.
    private let core: StockCalculationCore
    private var context: ModelContext { core.context }
    typealias YahooUpdateSummary = StockCalculationCore.YahooUpdateSummary
    typealias YahooQuoteResult = StockCalculationCore.YahooQuoteResult
    typealias LiveMarketContext = StockCalculationCore.LiveMarketContext
    typealias P10 = StockCalculationCore.P10
    private typealias RecalculationRequirements = StockCalculationCore.RecalculationRequirements
    nonisolated static var technicalRuleVersion: String { StockCalculationCore.technicalRuleVersion }
    nonisolated static var simulationRuleVersion: String { StockCalculationCore.simulationRuleVersion }
    nonisolated static var dataRuleVersion: String { StockCalculationCore.dataRuleVersion }
    private static var currentTechnicalStateVersion: Int { StockCalculationCore.currentTechnicalStateVersion }
    private static var currentSimulationStateVersion: Int { StockCalculationCore.currentSimulationStateVersion }
    var liveMarketContext: LiveMarketContext? {
        get { core.liveMarketContext }
        set { core.liveMarketContext = newValue }
    }
    var checkedMarketSequence: ClosedRange<Date>? {
        get { core.checkedMarketSequence }
        set { core.checkedMarketSequence = newValue }
    }
    var countTWSE: Int? {
        get { core.countTWSE }
        set { core.countTWSE = newValue }
    }
    var progressTWSE: Int? {
        get { core.progressTWSE }
        set { core.progressTWSE = newValue }
    }
    var errorTWSE: Int {
        get { core.errorTWSE }
        set { core.errorTWSE = newValue }
    }
    private(set) var lastRecalculationTrace: RecalculationTrace {
        get { core.lastRecalculationTrace }
        set { core.lastRecalculationTrace = newValue }
    }
    var recalculationSave: (() throws -> Void)? {
        get { core.recalculationSave }
        set { core.recalculationSave = newValue }
    }
    private var stockCount: Int {
        get { core.stockCount }
        set { core.stockCount = newValue }
    }
    private var stockProgress: Int {
        get { core.stockProgress }
        set { core.stockProgress = newValue }
    }
    private var marketLookupNeedsReload: Bool {
        get { core.marketLookupNeedsReload }
        set { core.marketLookupNeedsReload = newValue }
    }
    private static func hasPendingMarketChanges(in context: ModelContext) -> Bool {
        StockCalculationCore.hasPendingMarketChanges(in: context)
    }
    var marketLookupReloadCount: Int { core.marketLookupReloadCount }
    var marketLookupObservationCount: Int { core.marketLookupObservationCount }
    func reloadMarketPricePathLookup() { core.reloadMarketPricePathLookup() }
    func reloadMarketPricePathLookupIfNeeded() { core.reloadMarketPricePathLookupIfNeeded() }
    func invalidateMarketPricePathLookup() { core.invalidateMarketPricePathLookup() }
    func prepareMarketPricePathLookup(from start: Date, through end: Date, checkPendingChanges: Bool = false) {
        core.prepareMarketPricePathLookup(from: start, through: end, checkPendingChanges: checkPendingChanges)
    }
    func marketObservation(on date: Date) -> MarketPricePathLookup.Observation? { core.marketObservation(on: date) }
    func marketReadinessObservation(on date: Date) -> MarketPricePathLookup.Observation? { core.marketReadinessObservation(on: date) }
    func simulationDependencyIssue(trades: [Trade], index: Int,
                                   technicalPendingFrom: Date? = nil, technicalVersionIsCurrent: Bool = true) -> SimulationDependencyIssue? {
        core.simulationDependencyIssue(trades: trades, index: index,
            technicalPendingFrom: technicalPendingFrom, technicalVersionIsCurrent: technicalVersionIsCurrent)
    }
    @discardableResult
    func recalculate(stock: Stock, plan: RecalculationPlan) throws -> RecalculationTrace {
        try core.recalculate(stock: stock, plan: plan)
    }
    @discardableResult
    private func recalculate(stock: Stock, plan: RecalculationPlan, verifiedWindow: [Trade]) throws -> RecalculationTrace {
        try core.recalculate(stock: stock, plan: plan, verifiedWindow: verifiedWindow)
    }
    @discardableResult
    func recalculate(stock: Stock, changes: TradeChangeSet) throws -> RecalculationTrace {
        try core.recalculate(stock: stock, changes: changes)
    }
    func recalculationPlan(stock: Stock, changes: TradeChangeSet) throws -> RecalculationPlan {
        try core.recalculationPlan(stock: stock, changes: changes)
    }
    func persistDirtyState(for stock: Stock, plan: RecalculationPlan) throws {
        try core.persistDirtyState(for: stock, plan: plan)
    }
    func adoptLegacyHistoryCoverage(for stock: Stock, trades: [Trade], marketDays: [MarketDay]) throws {
        try core.adoptLegacyHistoryCoverage(for: stock, trades: trades, marketDays: marketDays)
    }
    private func saveRecalculation() throws { try core.saveRecalculation() }
    private func calculatePriceScenarios(_ stock: Stock, trades: [Trade], onStarted: () -> Void) -> P10 {
        core.calculatePriceScenarios(stock, trades: trades, onStarted: onStarted)
    }

    private(set) var backgroundIntradayReplayCount = 0
    private(set) var backgroundForegroundRecoveryCount = 0
    private(set) var ordinaryQuoteCheckpointCount = 0

    /// Returns nil only when the stock requires the existing non-ordinary
    /// recovery path. A failed save throws, so the saved dirty state is retried.
    func settleOrdinaryIntradayInBackground(_ stock: Stock, asOf: Date,
                      readSession: OfficialPriceReadSession, canUseLiveInputs: Bool,
                      sourceCutoff: Date?, ordinaryOnly: Bool = true,
                      refreshSourceProof: Bool = true) async throws -> Bool? {
#if DEBUG
        guard !ProcessInfo.processInfo.arguments.contains(where: {
            $0.hasPrefix("--candidate-") || $0.hasPrefix("--internal-backtest")
                || $0.hasPrefix("--run-internal-backtest") || $0.hasPrefix("--backtest")
        }) else { return nil }
#endif
        guard PriceUpdateLease.isBusy(context), recalculationSave == nil,
              stock.modelContext === context,
              let latest = try Trade.last(in: context, for: stock),
              !ordinaryOnly || (stock.isListed
                && stock.technicalStateVersion == Self.currentTechnicalStateVersion
                && stock.simulationStateVersion == Self.currentSimulationStateVersion
                && twDateTime.isSameDay(latest.dateTime, asOf)
                && latest.dataSource.lowercased() == "yahoo") else { return nil }
        let diagnosticStart = ProcessInfo.processInfo.systemUptime
        // The raw price and retry boundary were already saved by the quote
        // writer; a shared-market invalidation also needs a durable boundary.
        if context.hasChanges { try context.save() }
        readSession.refreshChanges()
        let ledger = readSession.ledger
        guard ledger.isReliable else { return nil }
        try ledger.confirmListingEvidenceAfterJournalRefresh(for: stock)
        let key = ledger.p10Key(for: stock, quote: latest)
        let stockID = stock.persistentModelID
        let quoteID = latest.persistentModelID
        let live = canUseLiveInputs ? liveMarketContext : nil
        let permitsScenario = ordinaryOnly && live != nil && IntradayScenarioPolicy.permits(latest, asOf: asOf)
        let skipScenario = permitsScenario && ledger.hasP10(stock, quote: latest)
        let scenarioIDs = permitsScenario && !skipScenario
            ? try ledger.scenarioRows(for: stock, quote: latest, asOf: asOf,
                                      loadedWindow: { readSession.cachedScenarioWindow(for: stock) })
                    .map(\.persistentModelID) : nil
        if ordinaryOnly {
            let previous = try Trade.windowEndpoint(in: context, for: stock, ascending: false,
                before: twDateTime.startOfDay(asOf))?.dateTime ?? asOf
            core.prepareMarketPricePathLookup(from: min(previous, live?.previousTradingDay ?? previous),
                                              through: asOf)
        }
        let worker = IntradayReplayWorker(container: context.container)
#if DEBUG
        print("WORKER_PREPARE_MAIN \(stock.sId) ms=\((ProcessInfo.processInfo.systemUptime-diagnosticStart)*1000)")
#endif
        guard let prepared = try await worker.prepare(stockID: stockID, quoteID: quoteID, asOf: asOf,
            live: live, checked: checkedMarketSequence,
            listingExclusion: ledger.listingProof(for: stock)?.hasEarlierOfficialPrice == false,
            lookup: core.marketPricePathLookup, injectedLookup: core.hasInjectedMarketLookup,
            scenarioIDs: scenarioIDs, skipScenario: skipScenario, ordinaryOnly: ordinaryOnly) else { return nil }
        // Workers bypass the main-context scalar setter. Preserve previous
        // visible results for every row they will commit, including a historic
        // correction. Copy in bounded groups and keep the existing publication
        // boundary; a worker commit itself is never a UI publication.
        let dates = Array(Set(prepared.changedDates)).sorted()
        if let retained = stock.retainedPresentation {
            for offset in stride(from: 0, to: dates.count, by: 48) {
                let chunk = Array(dates[offset..<min(dates.count, offset + 48)])
                let rows = try Trade.fetch(in: context, for: stock, start: chunk.first!, end: chunk.last!)
                let targets = Set(chunk)
                for row in rows where targets.contains(row.dateTime) { retained.retain(row) }
                if dates.count > 48 { await Task.yield() }
                if Task.isCancelled { await worker.discard(); try Task.checkCancellation() }
            }
        }
        let afterPrepare = ProcessInfo.processInfo.systemUptime
        // Navigation is allowed while the worker runs, but write operations
        // stay locked. Journal/key verification also rejects superseded inputs.
        readSession.refreshChanges()
        guard !Task.isCancelled, !context.hasChanges, PriceUpdateLease.isBusy(context),
              ledger.isReliable, stock.modelContext === context, latest.persistentModelID == quoteID,
              ledger.p10Key(for: stock, quote: latest) == key else {
            await worker.discard()
            try Task.checkCancellation()
            throw CocoaError(.userCancelled)
        }
#if DEBUG
        print("WORKER_VALIDATE_MAIN \(stock.sId) ms=\((ProcessInfo.processInfo.systemUptime-afterPrepare)*1000)")
#endif
        try await worker.commit()
        let afterCommit = ProcessInfo.processInfo.systemUptime
        // Fetch changed models on the main context: model(for:) alone can
        // still return a registered object with its earlier values.
        _ = try context.fetch(FetchDescriptor<Stock>(predicate: #Predicate { $0.persistentModelID == stockID }))
        // Coalesce nearby changed dates, but do not re-fetch all intervening
        // years when an older manual-intent row and the live row both changed.
        var changedRanges: [ClosedRange<Date>] = []
        for date in Set(prepared.changedDates).sorted() {
            if let last = changedRanges.last, date.timeIntervalSince(last.upperBound) <= 7 * 24 * 3600 {
                changedRanges[changedRanges.count - 1] = last.lowerBound...date
            } else {
                changedRanges.append(date...date)
            }
        }
        if ordinaryOnly {
            for range in changedRanges {
                _ = try Trade.fetch(in: context, for: stock, start: range.lowerBound, end: range.upperBound)
            }
        } else {
            for offset in stride(from: 0, to: dates.count, by: 48) {
                let chunk = dates[offset..<min(dates.count, offset + 48)]
                _ = try Trade.fetch(in: context, for: stock, start: chunk.first!, end: chunk.last!)
                if dates.count > 48 { await Task.yield() }
            }
        }
        let refreshedQuote = try Trade.last(in: context, for: stock)
        readSession.refreshChanges()
        try ledger.confirmListingEvidenceAfterJournalRefresh(for: stock)
        if ordinaryOnly && refreshSourceProof {
            ledger.rememberVerifiedSource(stock, latest: prepared.latestOfficial, window: prepared.window, through: sourceCutoff)
        }
        if prepared.completedWork { ledger.rememberCompletedWork(stock) }
        lastRecalculationTrace = prepared.trace
        if ordinaryOnly { backgroundIntradayReplayCount += 1 }
        else { backgroundForegroundRecoveryCount += 1 }
        if prepared.scenarioExecuted { p10ExecutionCount += 1 }
        if prepared.scenarioCertified, let refreshedQuote { ledger.rememberP10(stock, quote: refreshedQuote) }
#if DEBUG
        print("WORKER_MERGE_MAIN \(stock.sId) ms=\((ProcessInfo.processInfo.systemUptime-afterCommit)*1000) changedRows=\(prepared.changedDates.count)")
        if ForegroundPriceResponseFixtureData.isEnabled() {
            NSLog("UI_PRICE_WORKER id=%@ ordinary=%d changed=%d uptime=%.6f",
                stock.sId, ordinaryOnly ? 1 : 0, prepared.changedDates.count, ProcessInfo.processInfo.systemUptime)
        }
#endif
        return prepared.scenarioEvaluated
    }

    var yahooBatchSchedule = YahooBatchSchedule()
    private var yahooBatchScheduleFile: URL?
    @MainActor func saveYahooBatchSchedule() {
        guard let file = yahooBatchScheduleFile else { return }
        do { try JSONEncoder().encode(yahooBatchSchedule).write(to: file, options: .atomic) }
        catch { simLog.addLog("Yahoo 同批計時保存失敗：\(error.localizedDescription)") }
    }
    var yahooSchedulingIsForeground = true
    private var timer:Timer?
    var automaticYahooUpdateRequest: (([Stock]) -> Void)?
    var requiredDataRuleMigrationRequest: (([Stock]) -> Void)?
    private var isOffDay:Bool = false
    private var timeTradesUpdated:Date = .distantPast
    private(set) var timeLastTrade:Date = Date.distantPast
    private let requestInterval:TimeInterval = 120
    private var nextInterval:TimeInterval? = nil
    private let tradingCalendar: TWSETradingCalendar
    private let priceSession: URLSession
    private(set) var officialPriceRevision = 0
    private var marketSaveSubscription: AnyCancellable?
    private var calendarRequestPending = false


    private var marketTimeInterval:TimeInterval {
        let now = twDateTime.now()
        let intervalTill0900 = twDateTime.time0900(now).timeIntervalSince(now)
        if intervalTill0900 > requestInterval {
            return intervalTill0900
        }
        return requestInterval
    }

    private var isMarketingTime:Bool {
        let now = twDateTime.now()
        return (twDateTime.inMarketingTime(timeLastTrade, forToday: true, asOf: now)
            || (twDateTime.inMarketingTime(timeTradesUpdated, forToday: true, asOf: now)
                && twDateTime.inMarketingTime(now, delay: 2, forToday: true, asOf: now))) && !isOffDay
    }

    private var realtime:Bool {
        let now = twDateTime.now()
        return isMarketingTime || (timeTradesUpdated > twDateTime.time1330(twDateTime.yesterday(now), delayMinutes: 3)
            && timeTradesUpdated < twDateTime.time1330(now, delayMinutes: 2) && !isOffDay)
    }

    enum simAction: Equatable {
        case realtime       //下載了盤中價
        case newTrades      //下載了最近的歷史價
        case allTrades      //下載從頭開始的歷史價，根據cnyes的下載範圍切換到此，也包含simResetAll的工作
        case tUpdateAll     //重算技術數值，也包含simResetAll的工作
        // RETIRED: Legacy live-store test action. Internal Backtest now creates
        // explicit RecalculationPlan values for isolated database copies.
        // case simTesting
        case simUpdateAll   //更新模擬，不清除反轉和加碼
        case simUpdateFrom(Date) //從最早受影響日重播並重新驗證人工操作
        case simResetAll    //相容舊入口；現改為保留並重新驗證人工操作
        case TWSE
    }


    @MainActor init(
        modelContext: ModelContext,
        marketPricePathLookup: MarketPricePathLookup? = nil,
        tradingCalendar: TWSETradingCalendar = .shared,
        priceSession: URLSession = .shared
    ) {
        self.timeTradesUpdated = defaults.timeTradesUpdated
        self.tradingCalendar = tradingCalendar
        self.priceSession = priceSession
        self.core = StockCalculationCore(mainContext: modelContext, marketLookup: marketPricePathLookup)
        self.yahooBatchScheduleFile = modelContext.container.configurations.first.flatMap {
            $0.isStoredInMemoryOnly ? nil : $0.url.appendingPathExtension("yahoo-batch-v1.json")
        }
        if let file = yahooBatchScheduleFile, let data = try? Data(contentsOf: file),
           let saved = try? JSONDecoder().decode(YahooBatchSchedule.self, from: data) {
            self.yahooBatchSchedule = saved
        }
        // Raw import/cleanup can save MarketDay without using this Technical
        // instance. Observe only market writes in the same container: ordinary
        // stock replay saves must not repeatedly reload the shared market.
        let observedContainer = modelContext.container
        self.marketSaveSubscription = NotificationCenter.default
            .publisher(for: ModelContext.willSave)
            .sink { [weak self] notification in
                guard let changed = notification.object as? ModelContext,
                      changed.container === observedContainer,
                      StockCalculationCore.hasPendingMarketChanges(in: changed) else { return }
                if Thread.isMainThread {
                    MainActor.assumeIsolated { self?.marketLookupNeedsReload = true }
                } else {
                    Task { @MainActor [weak self] in self?.marketLookupNeedsReload = true }
                }
            }
//        timeTradesUpdated = defaults.timeTradesUpdated
    }

    @discardableResult
    @MainActor func refreshTradingCalendar(for date: Date = twDateTime.now()) async -> TWSEMarketDayDecision {
        let decision = await tradingCalendar.decision(for: date)
        let yahooPaused = await tradingCalendar.isYahooPaused(asOf: date)
        isOffDay = decision.status == .closed || yahooPaused
        if decision.refreshed {
            simLog.addLog("TWSE 休市日曆已更新並保存。")
        } else if let error = decision.refreshError {
            simLog.addLog("TWSE 休市日曆更新失敗，交易日仍待確認：\(error)")
        }
        if decision.status == .unknown {
            simLog.addLog("TWSE 休市日曆已過期或年度不足；正式資料日期仍待確認，保留補查與重算閘門。")
        }
        return decision
    }

    @MainActor func needsTradingCalendarRefreshWait(for date: Date) async -> Bool {
        await tradingCalendar.needsRefreshWait(for: date)
    }

    @MainActor func provisionalTradingCalendar(for date: Date) async -> TWSETradingCalendarSnapshot? {
        await tradingCalendar.provisionalSnapshot(for: date)
    }

    @MainActor func latestCompletedTWSETradingDay(asOf date: Date = twDateTime.now()) async -> Date? {
        await tradingCalendar.latestCompletedTradingDay(asOf: date)
    }

    @MainActor func isYahooPaused(asOf now: Date) async -> Bool {
        await tradingCalendar.isYahooPaused(asOf: now)
    }

    @MainActor
    func recheckYahooTradingDay() async {
        do { try await tradingCalendar.clearYahooPause() }
        catch { simLog.addLog("Yahoo 休市備援清除失敗：\(error.localizedDescription)") }
    }

    @MainActor
    func finishYahooTradingDayCheck(_ summary: inout YahooUpdateSummary,
                                   expectedStocks: Int, asOf now: Date) async {
        let previous = await latestCompletedTWSETradingDay(asOf: twDateTime.startOfDay(now))
        guard let pause = YahooTradingDayFallback.evaluate(asOf: now,
            expectedStockCount: expectedStocks, stockQuoteDates: summary.quoteDates,
            marketQuoteDate: summary.previousMarketQuoteDate,
            previousTradingDay: previous, interrupted: Task.isCancelled) else { return }
        do {
            try await tradingCalendar.setYahooPause(pause)
            summary.pausedForDay = true
            isOffDay = true
            invalidateTimer()
            simLog.addLog("Yahoo 休市備援：整輪個股及大盤仍為前日行情，今日暫停自動查價；手動更新可重新確認。")
        } catch {
            simLog.addLog("Yahoo 休市備援保存失敗，未停用後續查價：\(error.localizedDescription)")
        }
    }

    @MainActor
    func updateYahooPrices(
        stocks: [Stock],
        updateMarket: Bool = true,
        asOf now: Date = twDateTime.now(),
        rawPricesOnly: Bool = false,
        foregroundCheckpoint: Bool = false,
        calculateMarketTechnical: Bool = true,
        checksMarketHolidayFallback: Bool = true,
        permitsNextRequest: () -> Bool = { true },
        onProgress: ((String) -> Void)? = nil,
        onStockQuoteSaved: ((Stock) async -> Void)? = nil
    ) async -> YahooUpdateSummary {
        // Raw source stages share the daily pipeline's scheduling lifecycle.
        if !rawPricesOnly { invalidateTimer() }
        var summary = YahooUpdateSummary()
        if !rawPricesOnly {
            let grouped = (try? Stock.fetchGrouped(in: context)) ?? stocks
            let pending = grouped.filter { hasPendingDataRecalculation(in: [$0]) }
            guard pending.isEmpty else {
                requiredDataRuleMigrationRequest?(pending)
                return summary
            }
        }
        if checksMarketHolidayFallback, await isYahooPaused(asOf: now) {
            summary.pausedForDay = true
            return summary
        }
        let originalLiveContext = liveMarketContext
        if !rawPricesOnly, liveMarketContext == nil,
           let previous = await latestCompletedTWSETradingDay(asOf: twDateTime.startOfDay(now)) {
            liveMarketContext = .init(asOf: now, previousTradingDay: previous)
        }
        defer { liveMarketContext = originalLiveContext }
        let progress = OperationProgress(subjects: stocks.map { .stock($0.sId) } + (updateMarket ? [.market] : []))
        var quoteDatesByIndex: [Int: Date] = [:]
        let session = priceSession
        await withTaskGroup(of: YahooStockHTTPResult.self) { group in
            var nextIndex = 0
            // Admission and all persistence stay on MainActor. A completed request
            // frees a slot immediately; a slow earlier stock cannot hold the queue.
            @MainActor func enqueueNext() -> Bool {
                guard nextIndex < stocks.count, !Task.isCancelled, permitsNextRequest() else { return false }
                let index = nextIndex
                let stockID = stocks[index].sId
                nextIndex += 1
                summary.requestedStocks += 1
                onProgress?(progress.message(for: .stock(stockID), "\(stockID) \(stocks[index].sName) 查詢 Yahoo"))
                group.addTask {
                    await Self.requestYahooPrice(stockID: stockID, index: index, session: session)
                }
                return true
            }
            for _ in 0..<3 { if !enqueueNext() { break } }
            while let response = await group.next() {
                guard !Task.isCancelled else {
                    group.cancelAll()
                    break
                }
                let stock = stocks[response.index]
                let result = applyYahooPrice(response, to: stock, asOf: now,
                    allowsOrdinaryCheckpoint: rawPricesOnly && (foregroundCheckpoint
                        || (onStockQuoteSaved != nil && twDateTime.isInSession(now))))
                if let quoteDate = result.quoteDate { quoteDatesByIndex[response.index] = quoteDate }
                if result.succeeded { summary.successfulStockIDs.insert(stock.sId) }
                if result.updated { summary.updatedStocks += 1 }
                _ = enqueueNext()
                // Refill the HTTP slot before processing the saved stock. Network
                // requests remain parallel; all persistence/replay stays serial on MainActor.
                if let onStockQuoteSaved, !Task.isCancelled { await onStockQuoteSaved(stock) }
            }
        }
        // Keep the observable summary in input order, independently of HTTP completion order.
        summary.quoteDates = quoteDatesByIndex.keys.sorted().compactMap { quoteDatesByIndex[$0] }
        if updateMarket && !Task.isCancelled && permitsNextRequest() {
            onProgress?(progress.message(for: .market, "大盤 查詢 Yahoo 當日指數"))
            do {
                summary.marketUpdated = try await MarketDataStore(modelContext: context, session: priceSession)
                    .updateYahooQuote(asOf: now, calculateTechnical: calculateMarketTechnical)
                summary.marketCalculationDeferred = !calculateMarketTechnical
                if summary.marketUpdated { invalidateMarketPricePathLookup() }
            } catch MarketDataStore.DataError.noCurrentQuote(let date) {
                summary.previousMarketQuoteDate = date
                simLog.addLog("Yahoo 大盤尚無當日交易行情，保留原資料。")
            } catch {
                summary.marketFailed = true
                simLog.addLog("Yahoo 大盤更新失敗：\(error.localizedDescription)")
            }
        }
        if !rawPricesOnly {
            // Legacy callers may refresh only already-valid same-day states.
            for stock in stocks { refreshSameDayMarketSimulation(for: stock, asOf: now) }
        }
        if updateMarket && checksMarketHolidayFallback {
            await finishYahooTradingDayCheck(&summary, expectedStocks: stocks.count, asOf: now)
        }
        if !rawPricesOnly, !stocks.isEmpty, !summary.pausedForDay { scheduleIntradayYahooUpdates(stocks, asOf: now) }
        return summary
    }

    private nonisolated static func requestYahooPrice(
        stockID: String, index: Int, session: URLSession
    ) async -> YahooStockHTTPResult {
        do {
            try Task.checkCancellation()
            guard let url = URL(string: "https://tw.stock.yahoo.com/quote/" + stockID) else {
                throw URLError(.badURL)
            }
            let (data, response) = try await session.data(for: URLRequest(url: url, timeoutInterval: 30))
            try Task.checkCancellation()
            return .init(index: index, data: data, statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0,
                         failure: nil)
        } catch {
            return .init(index: index, data: Data(), statusCode: 0, failure: error.localizedDescription)
        }
    }

    /// Single-stock callers share the same transport and serial persistence path.
    @MainActor
    func fetchYahooPrice(_ stock: Stock, asOf now: Date, foregroundCheckpoint: Bool = false) async -> YahooQuoteResult {
        let response = await Self.requestYahooPrice(stockID: stock.sId, index: 0, session: priceSession)
        return applyYahooPrice(response, to: stock, asOf: now, allowsOrdinaryCheckpoint: foregroundCheckpoint)
    }

    /// No suspension between validation and save: replies cannot interleave SwiftData writes.
    @MainActor
    private func applyYahooPrice(_ response: YahooStockHTTPResult, to stock: Stock,
                                 asOf now: Date, allowsOrdinaryCheckpoint: Bool = false) -> YahooQuoteResult {
        guard !Task.isCancelled, stock.modelContext === context,
              !context.deletedModelsArray.contains(where: { ($0 as? Stock) === stock }) else {
            return YahooQuoteResult(succeeded: false, updated: false)
        }
        do {
            if let failure = response.failure {
                throw MarketDataStore.DataError.invalidResponse(failure)
            }
            guard (200..<300).contains(response.statusCode),
                  let html = String(data: response.data, encoding: .utf8),
                  let regex = try? NSRegularExpression(pattern: #"<time\s+(?:datatime|datetime)="([^"]+)""#),
                  let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
                  let range = Range(match.range(at: 1), in: html),
                  let dt = twDateTime.strictDateFromString(String(html[range]), format: "yyyy/MM/dd HH:mm")
                    ?? twDateTime.dateFromInternetTimestamp(String(html[range])),
                  dt <= now.addingTimeInterval(twDateTime.quoteFutureTolerance),
                  let open = YahooValueParser.labeledValue("開盤", inHTML: html).flatMap({ YahooValueParser.price($0) }),
                  let high = YahooValueParser.labeledValue("最高", inHTML: html).flatMap({ YahooValueParser.price($0) }),
                  let low = YahooValueParser.labeledValue("最低", inHTML: html).flatMap({ YahooValueParser.price($0) }),
                  let close = YahooValueParser.labeledValue("成交", inHTML: html).flatMap({ YahooValueParser.price($0) }),
                  let volume = YahooValueParser.labeledValue("總量", inHTML: html).flatMap({ YahooValueParser.volume($0) }),
                  high >= max(open, close), low <= min(open, close) else {
                throw MarketDataStore.DataError.invalidResponse("Yahoo 個股當日時間或行情無效")
            }
            if twDateTime.startOfDay(dt) < twDateTime.startOfDay(now) {
                simLog.addLog("\(stock.sId) Yahoo 尚無當日交易行情，保留原資料。")
                return YahooQuoteResult(succeeded: false, updated: false, quoteDate: dt)
            }
            guard twDateTime.startOfDay(dt) == twDateTime.startOfDay(now) else {
                throw MarketDataStore.DataError.invalidResponse("Yahoo 個股行情日期無效")
            }
            let trade = try Trade.ensureTrade(in: context, for: stock, on: dt)
            if trade.dataSource == "yahoo", trade.dateTime > dt {
                return YahooQuoteResult(succeeded: false, updated: false)
            }
            let authoritative = trade.dataSource == "TWSE" && trade.priceClose.isFinite && trade.priceClose > 0
            let changed = !authoritative && (trade.dataSource != "yahoo"
                || trade.dateTime != dt || trade.priceClose != close || trade.priceOpen != open
                || trade.priceHigh != high || trade.priceLow != low || trade.volumeClose != volume)
            if changed {
                trade.dateTime = dt; trade.priceOpen = open; trade.priceHigh = high
                trade.priceLow = low; trade.priceClose = close; trade.volumeClose = volume
                trade.dataSource = "yahoo"
                let day = twDateTime.startOfDay(dt)
                if allowsOrdinaryCheckpoint, recalculationSave == nil,
                   try core.persistOrdinaryQuoteCheckpoint(stock: stock, quote: trade, day: day) {
                    ordinaryQuoteCheckpointCount += 1
                } else {
                    try persistDirtyState(for: stock, plan: RecalculationPlan(
                        technical: .from(day), simulation: .none))
                }
                timeLastTrade = max(timeLastTrade, dt)
            }
            stock.yahooCheckedAt = now
            try context.save()
            // A pre-close quote received after close is still a pre-close quote.
            if dt >= twDateTime.time1330(dt) {
                defaults.recordYahooCloseRefresh(stockIDs: [stock.sId], at: dt)
            }
            simLog.markYahooRecovered(stockID: stock.sId)
            return YahooQuoteResult(succeeded: true, updated: changed, quoteDate: dt)
        } catch {
            simLog.addLog("\(stock.sId) Yahoo 更新失敗：\(error.localizedDescription)")
            return YahooQuoteResult(succeeded: false, updated: false)
        }
    }

    @MainActor func refreshLivePriceScenarios(_ stocks: [Stock], asOf: Date? = nil,
                                   readSession: OfficialPriceReadSession? = nil) {
        runP10(stocks, asOf: asOf ?? liveMarketContext?.asOf ?? twDateTime.now(),
               readSession: readSession)
    }

    /// Called only at the original non-progressive P10 phase, after all
    /// stocks' T/S settlement. Match runP10's whole-set gate and saved-key
    /// reuse, but do expensive trial math on the existing worker executor.
    func refreshForegroundPriceScenarios(_ stocks: [Stock], readSession: OfficialPriceReadSession) async {
        let asOf = liveMarketContext?.asOf ?? twDateTime.now()
        let eligible = stocks.filter { stock in
            guard ((try? Trade.last(in: context, for: stock)).map {
                IntradayScenarioPolicy.permits($0, asOf: asOf)
            } == true) else {
                if stock.p10Date != nil || stock.p10Action != nil { stock.p10Reset() }
                return false
            }
            return true
        }
        if eligible.isEmpty { try? context.save(); return }
        let pending = eligible.filter { hasPendingDataRecalculation(in: [$0]) }
        guard pending.isEmpty else {
            simLog.addLog("P10 暫停：\(pending.count) 檔尚未完成正式資料重算。")
            requiredDataRuleMigrationRequest?(pending)
            return
        }
        for stock in eligible {
            if Task.isCancelled { break }
            if let quote = try? Trade.last(in: context, for: stock) {
                readSession.refreshChanges()
                if readSession.ledger.hasP10(stock, quote: quote) { continue }
            }
            do {
                if try await settleOrdinaryIntradayInBackground(stock, asOf: asOf, readSession: readSession,
                    canUseLiveInputs: liveMarketContext != nil, sourceCutoff: nil,
                    refreshSourceProof: false) == true { continue }
            } catch {
                if Task.isCancelled { break }
                simLog.addLog("P10 背景保存失敗，保留重試：\(error)")
            }
            if Task.isCancelled { break }
            runP10([stock], asOf: asOf, readSession: readSession)
            await Task.yield()
        }
    }

    /// A market tick changes today's votes even if this stock's quote did not move.
    @MainActor
    func refreshSameDayMarketSimulation(for stock: Stock, asOf date: Date) {
        lastRecalculationTrace = RecalculationTrace()
        guard !hasPendingDataRuleMigration(in: [stock]), !stock.requiresHistoryRebuild,
              let latest = try? Trade.last(in: context, for: stock),
              twDateTime.startOfDay(latest.dateTime) == twDateTime.startOfDay(date),
              stock.technicalDirtyFrom != nil || stock.simulationDirtyFrom != nil else { return }
        do {
            _ = try recalculate(stock: stock, plan: RecalculationPlan(
                technical: stock.technicalDirtyFrom.map { .from($0) } ?? .none,
                simulation: stock.simulationDirtyFrom.map { .from($0) } ?? .none,
                resumePendingTechnicalWork: true))
        } catch {
            simLog.addLog("\(stock.sId) 當日重算未完成，保留待辦：\(error)")
        }
    }

    @MainActor
    func scheduleIntradayYahooUpdates(_ stocks: [Stock], asOf now: Date = twDateTime.now()) {
        invalidateTimer()
        guard !stocks.isEmpty, !isOffDay, yahooSchedulingIsForeground,
              let next = yahooBatchSchedule.nextDate(asOf: now) else { return }
        let stockIDs = stocks.map(\.sId)

        timer = Timer.scheduledTimer(withTimeInterval: max(0.01, next.timeIntervalSince(now)), repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard !self.isOffDay, self.yahooSchedulingIsForeground,
                      twDateTime.now() < YahooBatchSchedule.automaticEnd(twDateTime.now()) else {
                    self.invalidateTimer()
                    return
                }
                let currentStocks = (try? Stock.fetch(in: self.context, sId: stockIDs)) ?? []
                if let automaticYahooUpdateRequest = self.automaticYahooUpdateRequest {
                    automaticYahooUpdateRequest(currentStocks)
                } else {
                    _ = await self.updateYahooPrices(stocks: currentStocks)
                }
            }
        }

        if let timer, timer.isValid {
            simLog.addLog("Yahoo 盤中更新排程：" + String(format: "%.1fs", timer.fireDate.timeIntervalSince(twDateTime.now())))
        }
    }

    @MainActor func downloadStocks(doItNow:Bool = false) { //每10天下載股票代號簡稱清單
        if doItNow {
            twseDailyMI()
        } else if let timeStocksDownloaded = defaults.timeStocksDownloaded {
            let days = twDateTime.now().timeIntervalSince(timeStocksDownloaded) / 86400
            if days < 0 || days > 10 {    //10天更新一次
                twseDailyMI()
            } else {
                simLog.addLog("stocks list 上次：\(twDateTime.stringFromDate(timeStocksDownloaded,format: "yyyy/MM/dd HH:mm:ss")), next in \(String(format:"%.1f",10 - days))d")
            }
        } else {
            twseDailyMI()
        }
    }

    @MainActor func downloadTrades(
        _ stocks: [Stock],
        requestAction: simAction? = nil,
        allStocks: [Stock]? = nil,
        completion: (() -> Void)? = nil
    ) {
        if let action = requestAction {
            self.runRequest(
                stocks,
                action: action,
                allStocks: allStocks,
                completion: completion
            )
        } else {
            let now = twDateTime.now()
            let last1332 = twDateTime.time1330(twDateTime.yesterday(now), delayMinutes: 2)
            let time1332 = twDateTime.time1330(now, delayMinutes: 2)
            let time0858 = twDateTime.time0900(now, delayMinutes: -2)
            if timeTradesUpdated > time1332 {
                simLog.addLog("上次更新是今天收盤之後。")
                self.progressNotify(-9)
            } else if (isOffDay && twDateTime.isDateInToday(timeTradesUpdated, asOf: now)) {
                simLog.addLog("休市日且今天已更新。")
                self.progressNotify(-9)
            } else if timeTradesUpdated > last1332 && now < time0858 {
                simLog.addLog("今天還沒開盤且上次更新是昨收盤後。")
                self.progressNotify(-9)
                self.setupTimer(allStocks ?? stocks)
            } else {
                self.runRequest(allStocks ?? stocks, action: (realtime ? .realtime : .newTrades))
            }
        }
    }

    private let allGroup:DispatchGroup = DispatchGroup()
    //這是stocks共用的group，等候全部的背景作業完成時通知主畫面
    private let twseGroup:DispatchGroup = DispatchGroup() //這是控制twse依序下載以避免同時多條連線被拒
    private var stockAction:String = ""
    private(set) var isRequestActive = false
    @MainActor private func progressNotify(_ increase:Int = 0) {
        DispatchQueue.main.async {
            if increase >= 0 {
                self.stockProgress += (self.stockProgress < self.stockCount ? increase : 0)
                let message = OperationProgress.message(position: self.stockProgress,
                    total: self.stockCount, self.stockAction)
                NotificationCenter.default.post(name: Notification.Name("requestRunning"), object: nil, userInfo: ["msg":message])  //通知股群清單計算的進度
            } else if increase < -1 {   //不用更新股價，pass!
                NotificationCenter.default.post(name: Notification.Name("requestRunning"), object: nil, userInfo: ["msg":"pass!"])
            } else {    //股價更新完畢，解除UI「背景作業中」的提示
                NotificationCenter.default.post(name: Notification.Name("requestRunning"), object: nil, userInfo: ["msg":""])
            }
        }
    }

    @MainActor private func runRequest(
        _ stocks: [Stock],
        action: simAction = .realtime,
        allStocks: [Stock]? = nil,
        completion: (() -> Void)? = nil
    ) {
        if hasPendingDataRecalculation(in: stocks) {
            simLog.addLog(
                "\(action) 暫停：尚未完成正式資料重算。"
            )
            requiredDataRuleMigrationRequest?(stocks)
            completion?()
            return
        }
        guard !isRequestActive else {
            simLog.addLog("已有股價下載或重算作業，略過重複要求。")
            completion?()
            return
        }
        guard !calendarRequestPending else {
            simLog.addLog("TWSE 休市日曆查詢中，略過重複更新。")
            nextInterval = 30
            completion?()
            return
        }
        isRequestActive = true
        calendarRequestPending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            await refreshTradingCalendar()
            calendarRequestPending = false
            performRunRequest(
                stocks,
                action: action,
                allStocks: allStocks,
                completion: completion
            )
        }
    }

    @MainActor private func performRunRequest(
        _ stocks: [Stock],
        action: simAction = .realtime,
        allStocks: [Stock]? = nil,
        completion: (() -> Void)? = nil
    ) {
        self.stockCount = stocks.count
        simLog.addLog("\(action)(\(stocks.count)) " + twDateTime.stringFromDate(timeTradesUpdated, format: "上次：yyyy/MM/dd HH:mm:ss") + (isOffDay ? " 今天休市" : " \(self.isMarketingTime ? "盤中待續" : "已收盤")"))
        if self.stockProgress > 0 {
            simLog.addLog("\t前查價未完？？？(\(self.stockProgress)/\(self.stockCount))")
            self.nextInterval = 30
            self.isRequestActive = false
            self.progressNotify(-9)
            completion?()
            return
        }
        if netConnect.isNotOK() {
            simLog.addLog("暫停查價：網路未連線。")
            self.isRequestActive = false
            self.progressNotify(-9)
            completion?()
            return
        }
//        self.twseCount = 0
        self.stockProgress = (action == .realtime && self.realtime) ? 0 : 1
        if action == .realtime && self.realtime {
            for stock in stocks {
                allGroup.enter()
                self.stockAction = (isOffDay ? "休市日" : "查詢盤中價")
                let op = BlockOperation { [weak self] in
                    guard let self else { return }
                    // Capture a stable identifier to avoid non-Sendable capture warnings
                    let sId = stock.sId
                    Task { @MainActor in
                        // Use the original stock reference only on the main actor where it's safe
                        // Verify id to ensure we're still operating on the intended stock if needed
                        if stock.sId == sId {
                            self.yahooQuote(stock)
                        } else {
                            // Fallback: if identity changed, try to fetch by id and proceed if found
                            if let fetched = try? Stock.fetch(in: self.context, sId: [sId]).first {
                                self.yahooQuote(fetched)
                            }
                        }
                    }
                }
                operation.serialQueue.addOperation(op)

//                operation.serialQueue.addOperation { [weak self] in
//                    guard let strongSelf = self else { return }
//                    let capturedStock = stock
//                    Task { @MainActor in
//                        strongSelf.yahooQuote(capturedStock)
//                    }
//                }
            }
        } else {
            // Publish the current subject before work. One task owns the entire
            // sequence so yielding for UI rendering cannot advance another stock.
            allGroup.enter()
            Task { @MainActor in
                await self.recalculateExistingStocks(stocks, action: action)
                self.allGroup.leave()
            }
        }
        allGroup.notify(queue: .main) {
            self.stockProgress = 0
            self.stockAction = ""
            self.isRequestActive = false
            if  action != .realtime || twDateTime.inMarketingTime() || !self.isMarketingTime {
                self.timeTradesUpdated = twDateTime.now() //收盤後仍有可能是剛睡醒的收盤前價格？那就維持前timeTradesUpdated不能動
            }
            defaults.setTimeTradesUpdated(self.timeTradesUpdated,)
            simLog.addLog("\(self.isOffDay ? "休市日" : "完成") \(action)\(self.isOffDay ? "" : "(\(stocks.count))") \(twDateTime.stringFromDate(self.timeTradesUpdated, format: "HH:mm:ss")) \(self.isMarketingTime ? "盤中待續" : "已收盤")")
            self.progressNotify(-1) //解除UI「背景作業中」的提示
            completion?()
//            DispatchQueue.main.async {
//                NotificationCenter.default.post(name: Notification.Name("requestRunning"), object: nil, userInfo: ["msg":""])  //解除UI「背景作業中」的提示
//            }
            if self.realtime{
                self.setupTimer(allStocks ?? stocks, timeInterval: self.nextInterval)
            }
        }
    }

    /// Manual intent is already saved with its S boundary. This local lane must
    /// never enter the price/calendar dispatcher, reset its timer, or recover
    /// another stock. The UI owns any independently queued price request.
    private(set) var manualRecalculationTask: Task<Void, Never>?
    private var manualRecalculationID: UUID?

    @MainActor func recalculateManualInput(_ stock: Stock, completion: @escaping (String?) -> Void = { message in
        if let message { simLog.addLog(message) }
    }) {
        let previous = manualRecalculationTask
        let id = UUID()
        manualRecalculationID = id
        manualRecalculationTask = Task { @MainActor in
            defer {
                if self.manualRecalculationID == id {
                    self.manualRecalculationTask = nil
                    self.manualRecalculationID = nil
                }
            }
            await previous?.value
            // Legacy callers may arrive during an independent price request.
            // Keep the saved intent queued without changing that request's scope.
            while self.isRequestActive && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard !Task.isCancelled else {
                completion("操作已保存，重算已中斷；本股仍待重算")
                return
            }
            self.isRequestActive = true
            let originalLiveContext = self.liveMarketContext
            var message: String?
            do {
                await Task.yield()
                if Task.isCancelled {
                    message = "操作已保存，重算已中斷；本股仍待重算"
                } else if self.hasPendingDataRuleMigration(in: [stock]) {
                    message = "操作已保存，本股尚待資料規則更新"
                } else {
                    let now = twDateTime.now()
                    if self.liveMarketContext == nil,
                       let latest = try Trade.last(in: self.context, for: stock),
                       latest.simMarketIsProvisional,
                       twDateTime.isSameDay(latest.dateTime, now),
                       let previous = await self.latestCompletedTWSETradingDay(asOf: twDateTime.startOfDay(now)) {
                        // This lookup only reads the existing calendar snapshot.
                        self.liveMarketContext = .init(asOf: now, previousTradingDay: previous)
                    }
                    _ = try await self.recoverOrMigrateRecalculationState(for: stock)
                    if self.hasPendingDataRecalculation(in: [stock]) || Task.isCancelled {
                        message = self.lastRecalculationTrace.simulationDependencyIssue?.statusText
                            ?? "操作已保存，本股仍有資料待補齊或重算"
                    } else {
                        // A pending dependency must never enter P10's recovery
                        // callback. Valid scenarios use existing prices only.
                        self.runP10([stock])
                    }
                }
            } catch {
                message = "操作已保存，重算失敗，保留待辦：\(error.localizedDescription)"
            }
            self.liveMarketContext = originalLiveContext
            self.isRequestActive = false
            completion(message)
        }
    }

    @MainActor func recalculateExistingStocks(_ stocks: [Stock], action: simAction) async {
        let originalLiveContext = liveMarketContext
        let now = twDateTime.now()
        if liveMarketContext == nil, stocks.contains(where: { stock in
            guard let latest = try? Trade.last(in: context, for: stock) else { return false }
            return latest.simMarketIsProvisional && twDateTime.startOfDay(latest.dateTime) == twDateTime.startOfDay(now)
        }), let previous = await latestCompletedTWSETradingDay(asOf: twDateTime.startOfDay(now)) {
            liveMarketContext = .init(asOf: now, previousTradingDay: previous)
        }
        defer { liveMarketContext = originalLiveContext }
        stockCount = stocks.count
        let stage: String
        switch action {
        case .newTrades, .allTrades, .tUpdateAll: stage = "正在重算技術值與模擬"
        default: stage = "正在重算模擬"
        }
        for (index, stock) in stocks.enumerated() {
            stockProgress = index + 1
            let message = OperationProgress.message(position: index + 1, total: stocks.count,
                "\(stock.sId) \(stock.sName) \(stage)")
            NotificationCenter.default.post(name: Notification.Name("requestRunning"),
                object: nil, userInfo: ["msg": message])
            await Task.yield()
            technicalUpdate(stock: stock, action: action)
            runP10([stock])
        }
    }

    @MainActor func setupTimer(_ stocks:[Stock], timeInterval:TimeInterval?=nil, asOf now: Date = twDateTime.now()) {
        // Local recalculation still reaches this legacy completion hook. In
        // the App, every subsequent price tick belongs to the daily pipeline.
        if automaticYahooUpdateRequest != nil {
            scheduleIntradayYahooUpdates(stocks, asOf: now)
            return
        }
        self.invalidateTimer()
        self.timer = Timer.scheduledTimer(withTimeInterval: (timeInterval ?? self.marketTimeInterval), repeats: false) {_ in
            self.runRequest(stocks, action: .realtime)
        }
        if let t = self.timer, t.isValid {
            simLog.addLog("timer scheduled in " + String(format:"%.1fs",t.fireDate.timeIntervalSince(twDateTime.now())))
        }
    }

    @MainActor func invalidateTimer() {
        self.nextInterval = nil
        if let t = self.timer, t.isValid {
            t.invalidate()
            self.timer = nil
            simLog.addLog("timer invalidated.")
        }
    }

    var hasScheduledPriceUpdate: Bool {
        timer?.isValid == true
    }



    @MainActor func stocksRequiringRecalculation(in stocks: [Stock],
                                      readSession: OfficialPriceReadSession? = nil) -> [Stock] {
        stocks.filter { stock in
            if readSession?.ledger.hasCompletedWork(stock) == true { return false }
            guard let trades = try? (readSession?.stockTrades(stock)
                ?? Trade.fetchCalculationWindow(in: context, for: stock)) else {
                // Let recovery report the fetch failure and keep realtime blocked.
                return true
            }
            let visible = trades.filter {
                $0.dateTime >= twDateTime.startOfDay(stock.dateRequestStart)
                    && $0.priceClose.isFinite && $0.priceClose > 0
            }
            stock.installCalculationWindow(from: visible)
            return RecalculationRequirements(stock: stock, trades: visible).isPending
        }
    }

    @discardableResult
    @MainActor func recoverOrMigrateRecalculationState(
        for stock: Stock,
        readSession: OfficialPriceReadSession? = nil,
        foregroundAsOf: Date? = nil,
        onProgress: ((String) -> Void)? = nil
    ) async throws -> UserActionRecalculationSummary {
        if readSession?.ledger.hasCompletedWork(stock) == true { return UserActionRecalculationSummary() }
        let trades = try readSession?.stockTrades(stock).filter { $0.priceClose.isFinite && $0.priceClose > 0 }
            ?? Trade.fetchCalculationWindow(in: context, for: stock)
        guard !trades.isEmpty else { return UserActionRecalculationSummary() }

        let needs = RecalculationRequirements(stock: stock, trades: trades)
        let previousTechnicalVersion = stock.technicalStateVersion
        let previousSimulationVersion = stock.simulationStateVersion
        if needs.isPending {
            if needs.technicalMigration || needs.technicalVersionMigration
                || needs.volumeStatisticsMigration {
                onProgress?(
                    "正在更新新版技術與模擬資料"
                    + "（T\(previousTechnicalVersion)/S\(previousSimulationVersion)"
                    + " → \(Self.dataRuleVersion)）"
                )
            } else if needs.simulationMigration {
                onProgress?(
                    "正在套用新版模擬規則"
                    + "（S\(previousSimulationVersion) → S\(Self.currentSimulationStateVersion)）"
                )
            } else if needs.completedHistoryReplay {
                onProgress?("歷史已確認，正在完整滾動重算技術值與模擬")
            } else if needs.historyRebuild {
                onProgress?(needs.technicalHistoryRebuild
                    ? "正在完整重算技術值與模擬"
                    : "正在完整重算模擬")
            } else {
                onProgress?("正在恢復未完成的資料重算")
            }
            // The migration runs synchronously on the model context's actor.
            // Yield once after publishing progress so SwiftUI can render the
            // recalculation status before the main actor begins the full pass.
            await Task.yield()
            // Re-enter through the read session after yielding: a saved source
            // change can have invalidated the earlier window while UI rendered.
            let pendingRows = context.insertedModelsArray + context.changedModelsArray + context.deletedModelsArray
            let mayHaveUnsavedTrades = pendingRows.contains { ($0 as? Trade)?.stock === stock }
            let current: [Trade]
            if let readSession, !mayHaveUnsavedTrades {
                let lower = twDateTime.startOfDay(stock.dateRequestStart)
                current = try readSession.stockTrades(stock).filter {
                    !$0.isDeleted && $0.dateTime >= lower && $0.priceClose.isFinite && $0.priceClose > 0
                }
            } else {
                current = try Trade.fetchCalculationWindow(in: context, for: stock)
            }
            stock.installCalculationWindow(from: current)
            let needs = RecalculationRequirements(stock: stock, trades: current)
            guard needs.isPending else { return UserActionRecalculationSummary() }
            let previousTechnicalVersion = stock.technicalStateVersion
            let previousSimulationVersion = stock.simulationStateVersion
            let plan = needs.plan(for: stock)
            // Each actual T/S writer initializes only the range it can finish.
            // Pre-clearing the whole window would erase a missing-dependency
            // S tail, or persist cleared results after cancellation at the yield.
            let trace: RecalculationTrace
            do {
                if let foregroundAsOf, let readSession,
                   try await settleOrdinaryIntradayInBackground(stock, asOf: foregroundAsOf,
                       readSession: readSession, canUseLiveInputs: liveMarketContext != nil,
                       sourceCutoff: nil, ordinaryOnly: false) != nil {
                    trace = lastRecalculationTrace
                } else {
                    trace = try recalculate(stock: stock, plan: plan, verifiedWindow: current)
                }
            } catch {
                if needs.historyRebuild {
                    // A failed save must not expose partially rebuilt results
                    // or lose the durable retry boundary in this process.
                    StockHistory.invalidate(stock, technical: needs.technicalHistoryRebuild)
                    stock.technicalStateVersion = previousTechnicalVersion
                    stock.simulationStateVersion = previousSimulationVersion
                }
                throw error
            }
            let resultText: String
            if let issue = trace.simulationDependencyIssue {
                let day = trace.blockedSimulationDate.map { twDateTime.stringFromDate($0) + "起" } ?? ""
                resultText = "已計算可用資料；\(day)\(issue.statusText)"
            } else if !stock.calculationWindow.hasSimulationDates {
                resultText = "技術數值已計算；尚未滿一年，沒有可模擬日期"
            } else {
                resultText = "可用範圍重算完成"
            }
            onProgress?(resultText)
            simLog.addLog("\(stock.sId)\(stock.sName) \(resultText)："
                + "T\(previousTechnicalVersion)/S\(previousSimulationVersion)"
                + " → T\(stock.technicalStateVersion)/S\(stock.simulationStateVersion)")
            return trace.userActions
        }
        return UserActionRecalculationSummary()
    }

    @MainActor func pendingMigrationUserActions(in stocks: [Stock]) -> (stocks: Int, actions: Int) {
        var stockCount = 0
        var actionCount = 0
        for stock in stocks where stock.technicalStateVersion < Self.currentTechnicalStateVersion
            || stock.simulationStateVersion < Self.currentSimulationStateVersion {
            let actions = (try? Trade.fetchUserActions(for: stock, in: context)) ?? []
            let count = actions.reduce(into: 0) { total, trade in
                total += trade.simReversed == "" ? 0 : 1
                total += trade.simInvestByUser == 0 ? 0 : 1
            }
            guard count > 0 else { continue }
            stockCount += 1
            actionCount += count
        }
        return (stockCount, actionCount)
    }

    @MainActor func hasPendingDataRuleMigration(in stocks: [Stock]) -> Bool {
        stocks.contains {
            $0.technicalStateVersion < Self.currentTechnicalStateVersion
                || $0.simulationStateVersion < Self.currentSimulationStateVersion
        }
    }

    @MainActor func hasPendingDataRecalculation(in stocks: [Stock]) -> Bool {
        stocks.contains {
            $0.technicalStateVersion < Self.currentTechnicalStateVersion
                || $0.simulationStateVersion < Self.currentSimulationStateVersion
                || $0.technicalDirtyFrom != nil
                || $0.simulationDirtyFrom != nil
        }
    }

    @MainActor func technicalUpdate (stock:Stock, action:simAction) {
        if action == .realtime {
            do {
                guard let last = try Trade.last(in: context, for: stock) else { return }
                _ = try recalculate(stock: stock, plan: RecalculationPlan(
                    technical: .from(last.dateTime), simulation: .none))
            } catch {
                simLog.addLog("\(stock.sId) 盤中重算保存失敗，保留待辦：\(error)")
            }
            return
        }

        let plan: RecalculationPlan
        switch action {
        case .newTrades:
            // Legacy callers do not provide a change set, so retain the safe full pass.
            plan = RecalculationPlan(technical: .all, simulation: .all, resetDerivedSimulationState: true)
        case .allTrades:
            plan = RecalculationPlan(technical: .all, simulation: .all, resetDerivedSimulationState: true)
        case .tUpdateAll:
            plan = RecalculationPlan(
                technical: .all,
                simulation: .all,
                resetDerivedSimulationState: true
            )
        /*
        // RETIRED: The old simTesting action limited each live-stock run to
        // three years without saving. InternalBacktestReport now supplies the
        // period and isolated store directly.
        case .simTesting:
            plan = RecalculationPlan(
                technical: .none,
                simulation: .all,
                resetPolicy: .clearUserActions,
                resetDerivedSimulationState: true,
                saveResults: false,
                simulationEnd: twDateTime.calendar.date(
                    byAdding: .year,
                    value: 3,
                    to: stock.dateStart
                )
            )
        */
        case .simUpdateAll:
            plan = RecalculationPlan(
                technical: .none,
                simulation: .all,
                resetDerivedSimulationState: true
            )
        case .simUpdateFrom(let date):
            plan = RecalculationPlan(
                technical: .none,
                simulation: .from(date)
            )
        case .simResetAll:
            plan = RecalculationPlan(
                technical: .none,
                simulation: .all,
                resetDerivedSimulationState: true
            )
        case .TWSE, .realtime:
            plan = .none
        }

        do {
            let trace = try recalculate(stock: stock, plan: plan)
            let tradesCount = (try? Trade.fetch(in: context, for: stock).count) ?? 0
            let progress = self.progressTWSE ?? self.stockProgress
            let count = self.countTWSE ?? self.stockCount
            simLog.addLog("(\(progress)/\(count))\(stock.sId)\(stock.sName) 歷史價\(tradesCount)筆" + (trace.technicalDates.isEmpty ? "" : "/技術\(trace.technicalDates.count)筆") + (trace.simulationDates.isEmpty ? "" : "/模擬\(trace.simulationDates.count)筆") + " \(action)")
        } catch {
            simLog.addLog("\(stock.sId)\(stock.sName) 重算失敗：\(error)")
        }
    }


















    @MainActor
    private(set) var p10ExecutionCount = 0
    @MainActor private func runP10(_ stocks: [Stock], asOf: Date = twDateTime.now(),
                        testingScenarioMath: Bool = false, readSession: OfficialPriceReadSession? = nil) {
        let ledger = UpdateWorkLedger.shared(in: context)
        ledger.refresh()
        let eligibleStocks = stocks.filter { stock in
            guard testingScenarioMath || ((try? Trade.last(in: context, for: stock)).map {
                IntradayScenarioPolicy.permits($0, asOf: asOf)
            } == true) else {
                if stock.p10Date != nil || stock.p10Action != nil { stock.p10Reset() }
                return false
            }
            return true
        }
        if eligibleStocks.isEmpty { try? context.save(); return }
        let pendingDataStocks = eligibleStocks.filter { hasPendingDataRecalculation(in: [$0]) }
        guard pendingDataStocks.isEmpty else {
            simLog.addLog(
                "P10 暫停：\(pendingDataStocks.count) 檔尚未完成正式資料重算。"
            )
            requiredDataRuleMigrationRequest?(pendingDataStocks)
            return
        }
        for stock in eligibleStocks {
            guard let quote = try? Trade.last(in: context, for: stock) else { continue }
            if !testingScenarioMath && ledger.hasP10(stock, quote: quote) { continue }
            let rows = (try? ledger.scenarioRows(for: stock, quote: quote, asOf: asOf,
                loadedWindow: { readSession?.cachedScenarioWindow(for: stock) })) ?? []
            let p10 = calculatePriceScenarios(stock, trades: rows) { p10ExecutionCount += 1 }
            if let action = p10.action {
                stock.p10Action = p10.action
                stock.p10Date = p10.date
                stock.p10L = p10.L.joined(separator: "|")
                stock.p10H = p10.H.joined(separator: "|")
                stock.p10Rule = p10.rule
                try? self.context.save()
                simLog.addLog("P10:\(stock.sId)\(stock.sName):\(action)(L\(p10.L.count),H\(p10.H.count))")
            } else if stock.p10Action != nil {
                stock.p10Reset()
                try? self.context.save()
            }
            // This includes the valid result "no nearby action". A failed save
            // cannot certify or reuse the restored formal state.
            do {
                try context.save()
                ledger.refresh()
                if p10.date != nil { ledger.rememberP10(stock, quote: quote) }
            } catch { simLog.addLog("P10 保存失敗，未建立重用紀錄：\(error)") }
        }

    }

#if DEBUG
    @MainActor
    func runP10ForTesting(_ stocks: [Stock]) {
        // Historical fixtures exercise the mathematics/restoration separately
        // from production eligibility, which has its own clocked tests.
        runP10(stocks, testingScenarioMath: true)
    }
#endif


    @MainActor private func twseDailyMI() {
        if netConnect.isNotOK() {
            simLog.addLog("放棄代號更新：網路未連線。")
            return
        }
        //        let y = calendar.component(.Year, fromDate: qDate) - 1911
        //        let m = calendar.component(.Month, fromDate: qDate)
        //        let d = calendar.component(.Day, fromDate: qDate)
        //        let YYYMMDD = String(format: "%3d/%02d/%02d", y,m,d)
        //================================================================================
        //從當日收盤行情取股票代號名稱
        //2017-05-24因應TWSE網站改版變更查詢方式為URLRequest
        //https://www.twse.com.tw/exchangeReport/MI_INDEX?response=csv&date=20170523&type=ALLBUT0999

        let url = URL(string: "https://www.twse.com.tw/exchangeReport/MI_INDEX?response=csv&type=ALLBUT0999")
        let urlRequest = URLRequest(url: url!,timeoutInterval: 30)

        let task = URLSession.shared.dataTask(with: urlRequest, completionHandler: {(data, response, error) in
            if error == nil {
                let big5 = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosChineseTrad.rawValue))
                if let downloadedData = String(data:data!, encoding:String.Encoding(rawValue: big5)) {

                    /* csv檔案的內容是混合格式：
                     2016年07月19日大盤統計資訊
                     "指數","收盤指數","漲跌(+/-)","漲跌點數","漲跌百分比(%)"
                     寶島股價指數,10452.88,+,26.8,0.26
                     發行量加權股價指數,9034.87,+,26.66,0.3
                     "成交統計","成交金額(元)","成交股數(股)","成交筆數"
                     "1.一般股票","86290700501","2396982245","807880"
                     "2.台灣存託憑證","25070276","4935658","1405"
                     "證券代號","證券名稱","成交股數","成交筆數","成交金額","開盤價","最高價","最低價","收盤價","漲跌(+/-)","漲跌價差","最後揭示買價","最後揭示買量","最後揭示賣價","最後揭示賣量","本益比"
                     ="0050  ","元大台灣50      ","17045587","2165","1179010803","69.2","69.3","68.8","69.25","+","0.1","69.25","615","69.3","40","0.00"
                     "1101  ","台泥            ","10196350","5055","362488555","35.55","35.75","35.4","35.6","+","0.1","35.55","122","35.6","152","25.25"
                     "1102  ","亞泥            ","5021942","3083","144691768","28.7","29","28.55","28.9","+","0.2","28.85","106","28.9","147","27.01"

                     "說明："
                     */

                    //去掉千分位逗號和雙引號
                    var textString:String = ""
                    var quoteCount:Int=0
                    for e in downloadedData {
                        if e == "\r\n" {
                            quoteCount = 0
                        } else if e == "\"" {
                            quoteCount = quoteCount + 1
                        }
                        if e != "," || quoteCount % 2 == 0 {
                            textString.append(e)
                        }
                    }
                    textString = textString.replacingOccurrences(of: " ", with: "")   //去空白
                    textString = textString.replacingOccurrences(of: "\"", with: "")  //去雙引號
                    textString = textString.replacingOccurrences(of: "\r\n", with: "\n")  //去換行

                    let lines:[String] = textString.components(separatedBy: CharacterSet.newlines) as [String]
                    var stockListBegins:Bool = false
                    var allStockCount:Int = 0
                    for (index, lineText) in lines.enumerated() {
                        var line:String = lineText
                        if lineText.first == "=" {
                            stockListBegins = true
                        }
                        if lineText != "" && lineText.contains(",") && lineText.contains(".") && index > 2 && stockListBegins {
                            if lineText.first == "=" {
                                line = lineText.replacingOccurrences(of: "=", with: "")   //去首列等號
                            }

                            let sId = line.components(separatedBy: ",")[0]
                            let sName = line.components(separatedBy: ",")[1]
                            let existing = (try? Stock.fetch(in: self.context, sId: [sId])) ?? []
                            if existing.first == nil {
                                let s = Stock(sId: sId, sName: sName, group: "", dateFirst: Date.distantFuture, dateStart: Date.distantFuture, simInvestAuto: 0, simInvestExceed: 0, simInvestUser: 0, simMoneyBase: 0, simMoneyLacked: false, simReversed: false)
                                self.context.insert(s)
                            }
                            allStockCount += 1
                        }   //if line != ""
                    } //for
                    try? self.context.save()
                    defaults.setTimeStocksDownloaded()
                    simLog.addLog("twseDailyMI(ALLBUT0999): \(allStockCount)筆")
                }   //if let downloadedData
            } else {  //if error == nil
                defaults.remove("timeStocksDownloaded")
                simLog.addLog("twseDailyMI(ALLBUT0999) error:\(String(describing: error))")
            }
        })
        task.resume()
    }

    @MainActor private func yahooHistory( _ stock:Stock, dateStart:Date, dateEnd:Date, group:DispatchGroup) {
        group.enter()
        let p1 = Int(dateStart.timeIntervalSince1970)
        let p2 = Int(dateEnd.timeIntervalSince1970)
        let url = URL(string: "https://query1.finance.yahoo.com/v7/finance/download/\(stock.sId).TW?period1=\(p1)&period2=\(p2)&interval=1d&events=history&includeAdjustedClose=true" )
        let urlRequest = URLRequest(url: url!,timeoutInterval: 30)
        let task = URLSession.shared.dataTask(with: urlRequest, completionHandler: {(data, response, error) in
            if error == nil {
                if let downloadedData = String(data:data!, encoding:.utf8) {

                    /* csv檔案的內容：
                     Date,Open,High,Low,Close,Adj Close,Volume
                     2019-02-11,36.700001,36.950001,35.950001,36.450001,26.204914,12349555
                     2019-02-12,36.450001,37.349998,36.250000,37.299999,26.816002,9301127
                     */

                    let lines:[String] = downloadedData.components(separatedBy: CharacterSet.newlines) as [String]

                    if lines.count > 2 {
                        var count:Int = 0
                        for (index, line) in lines.enumerated() {
                            if index < 2 {
                                continue
                            }

                            let column = line.components(separatedBy: ",")
                            guard column.count >= 7 else {
                                simLog.addLog("\(stock.sId)\(stock.sName) yahoo 歷史價欄位不足：\(line)")
                                continue
                            }
                            if let dt = twDateTime.dateFromString(column[0],format: "yyyy-MM-dd") {
                                if let close = YahooValueParser.price(column[4]),
                                   let open = YahooValueParser.price(column[1]),
                                   let high = YahooValueParser.price(column[2]),
                                   let low = YahooValueParser.price(column[3]),
                                   let volume = YahooValueParser.volume(column[6]) {
                                    let trade = try? Trade.ensureTrade(in: self.context, for: stock, on: dt)
                                    if let trade {
                                        trade.dateTime = twDateTime.time1330(dt)
                                        trade.priceClose = close

                                        trade.priceOpen = open
                                        trade.priceHigh = high
                                        trade.priceLow  = low
                                        // Yahoo historical CSV reports shares;
                                        // Trade.volumeClose is stored in lots.
                                        trade.volumeClose = volume / 1000
                                        trade.dataSource   = "yahoo"
                                        count += 1

                                        if stock.dateFirst > dt {
                                            stock.dateFirst = dt
                                        }
                                    }
                                } else {
                                    simLog.addLog("\(stock.sId)\(stock.sName) yahoo 歷史價含無效數值：\(line)")
                                }   //if let close
                            }   //if let dt

                        }   //for
                        try? self.context.save()
                        simLog.addLog("\(stock.sId)\(stock.sName) yahoo \(twDateTime.stringFromDate(dateStart)) \(count)筆")
                    } else {  //if lines.count > 2
                        simLog.addLog("\(stock.sId)\(stock.sName) yahoo \(twDateTime.stringFromDate(dateStart)) no data")
                    } // if lines.count
                }
            }
            group.leave()
        })
        task.resume()
    }

    @MainActor private func cnyesLegacy(_ stock:Stock, ymdStart:String, ymdEnd:String, cnyesGroup:DispatchGroup, action: simAction) {
        cnyesGroup.enter()
        let url = URL(string: "https://www.cnyes.com/twstock/ps_historyPrice.aspx?code=\(stock.sId)&ctl00$ContentPlaceHolder1$startText=\(ymdStart)&ctl00$ContentPlaceHolder1$endText=\(ymdEnd)")
        let urlRequest = URLRequest(url: url!,timeoutInterval: 30)
        let task = URLSession.shared.dataTask(with: urlRequest, completionHandler: {(data, response, error) in
            if error == nil {
                if let downloadedData = String(data:data!, encoding:.utf8) {

                    let leading     = "<tr class=\'thbtm2\'>\r\n    <th>日期</th>\r\n    <th>開盤</th>\r\n    <th>最高</th>\r\n    <th>最低</th>\r\n    <th>收盤</th>\r\n    <th>漲跌</th>\r\n    <th>漲%</th>\r\n    <th>成交量</th>\r\n    <th>成交金額</th>\r\n    <th>本益比</th>\r\n    </tr>\r\n    "
                    let trailing    = "\r\n</table>\r\n</div>\r\n  <!-- tab:end -->\r\n</div>\r\n<!-- bd3:end -->"
                    if let findRange = downloadedData.range(of: leading+"(.+)"+trailing, options: .regularExpression) {
                        let startIndex = downloadedData.index(findRange.lowerBound, offsetBy: leading.count)
                        let endIndex = downloadedData.index(findRange.upperBound, offsetBy: 0-trailing.count)
                        let textString = downloadedData[startIndex..<endIndex].replacingOccurrences(of: "</td></tr>", with: "\n").replacingOccurrences(of: "<tr><td class=\'cr\'>", with: "").replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "</td><td class=\'rt\'>", with: ",").replacingOccurrences(of: "</td><td class=\'rt r\'>", with: ",").replacingOccurrences(of: "</td><td class=\'rt g\'>", with: ",")
                        //日期,開盤,最高,最低,收盤,漲跌,漲%,成交量,交金額,本益比
                        //2017/06/22,217.00,218.00,216.50,218.00,2.50,1.16%,24228,5268473,15.83
                        //2017/06/21,216.00,217.00,214.50,215.50,-1.00,-0.46%,44826,9673307,15.65
                        //2017/06/20,215.00,218.00,214.50,216.50,3.50,1.64%,28684,6208332,15.72
                        var lines:[String] = textString.components(separatedBy: CharacterSet.newlines) as [String]
                        if lines.last == "" {
                            lines.removeLast()
                        }
                        var tradesCount:Int = 0
                        var firstDate:Date = Date.distantFuture
                        for line in lines.reversed() {
                            if let dt0 = twDateTime.dateFromString(line.components(separatedBy: ",")[0]) {
                                let dateTime = twDateTime.time1330(dt0)
                                if let close = Double(line.components(separatedBy: ",")[4]) {
                                    if close > 0 {
                                        if dt0 < firstDate {
                                            firstDate = dt0
                                        }
                                        if let trade = try? Trade.ensureTrade(in: self.context, for: stock, on: dt0) {
                                            if trade.dataSource != "TWSE" {
                                                trade.dateTime = dateTime
                                                trade.priceClose = close
                                                if let open = Double(line.components(separatedBy: ",")[1]) {
                                                    trade.priceOpen = open
                                                }
                                                if let high = Double(line.components(separatedBy: ",")[2]) {
                                                    trade.priceHigh = high
                                                }
                                                if let low  = Double(line.components(separatedBy: ",")[3]) {
                                                    trade.priceLow = low
                                                }
                                                if let volume  = Double(line.components(separatedBy: ",")[7]) {
                                                    trade.volumeClose = volume
                                                }
                                                trade.dataSource = "cnyes"
                                                tradesCount += 1
                                            }
                                        }
                                    }
                                }   //if let close
                            }   //if let dt0
                        }   //for
                        if tradesCount > 0 {
                            simLog.addLog("(\(self.stockProgress)/\(self.stockCount))\(stock.sId)\(stock.sName) cnyes \(ymdStart)~\(ymdEnd) 有效\(tradesCount)筆/全部\(lines.count)筆")
                            try? self.context.save()
                            if twDateTime.stringFromDate(stock.dateFirst) == ymdStart && firstDate > stock.dateFirst {
                                DispatchQueue.main.async {
                                    stock.dateFirst = firstDate
//                                    stock.save()
                                }
                            }
                        } else {
                            simLog.addLog("(\(self.stockProgress)/\(self.stockCount))\(stock.sId)\(stock.sName) cnyes \(ymdStart)~\(ymdEnd) 全部\(lines.count)筆，但無有效交易？")
                        }
                    } else {  //if let findRange 有資料無交易故touch
                        simLog.addLog("(\(self.stockProgress)/\(self.stockCount))\(stock.sId)\(stock.sName) cnyes \(ymdStart)~\(ymdEnd) 解析無交易資料。")
                    }
                } else {  //if let downloadedData 下無資料故touch
                    simLog.addLog("(\(self.stockProgress)/\(self.stockCount))cnyes\(stock.sId)\(stock.sName) \(ymdStart)~\(ymdEnd) 下載無資料。")
                }
            } else {  //if error == nil 下載有失誤也要touch
                simLog.addLog("(\(self.stockProgress)/\(self.stockCount))cnyes\(stock.sId)\(stock.sName) \(ymdStart)~\(ymdEnd) 下載有誤 \(String(describing: error))")
            }
            cnyesGroup.leave()
        })
        task.resume()
     }

    @MainActor private func cnyesRequest(_ stock:Stock, ymdStart:String, ymdEnd:String, cnyesGroup:DispatchGroup, action:simAction) {
//        if let dtStart = twDateTime.dateFromString(ymdStart) {
//            if let dtEnd = twDateTime.dateFromString(ymdEnd) {
//                self.yahooHistory(stock, dateStart: dtStart, dateEnd: dtEnd, group: cnyesGroup)
//            }
//        }
        self.cnyesLegacy(stock, ymdStart: ymdStart, ymdEnd: ymdEnd, cnyesGroup: cnyesGroup, action: action)
        return
    }

    @MainActor private func cnyesPrice(stock:Stock, cnyesGroup:DispatchGroup, action:simAction) -> Bool {
        var allTrades:Bool = false      //應重頭更新全部的技術值
        if stock.trades.count == 0 {    //資料庫是空的
            let ymdS = twDateTime.stringFromDate(stock.dateFirst)
            let ymdE = twDateTime.stringFromDate()  //今天
            cnyesRequest(stock, ymdStart: ymdS, ymdEnd: ymdE, cnyesGroup: cnyesGroup, action:action)
            allTrades = true
        } else {
            if let firstTrade = try? stock.firstTrade(in: context) {
                if firstTrade.stock.dateFirst < firstTrade.date  {    //起日在首日之前
                    let ymdS = twDateTime.stringFromDate(stock.dateFirst)
                    let ymdE = twDateTime.stringFromDate(firstTrade.dateTime)
                    cnyesRequest(stock, ymdStart: ymdS, ymdEnd: ymdE, cnyesGroup: cnyesGroup, action:action)
                    allTrades = true
                }
            }
            if let lastTrade = try? stock.lastTrade(in: context) {
                if lastTrade.dateTime < twDateTime.startOfDay()  {    //末日在今天之前
                    let ymdS = twDateTime.stringFromDate(lastTrade.dateTime)
                    let ymdE = twDateTime.stringFromDate(twDateTime.startOfDay())
                    cnyesRequest(stock, ymdStart: ymdS, ymdEnd: ymdE, cnyesGroup: cnyesGroup, action:action)
                }
            }
        }
        return allTrades
    }
















    @MainActor private func yahooRequest(_ stock:Stock) { //, allGroup:DispatchGroup, twseGroup:DispatchGroup) {
        if self.isOffDay {
            self.runP10([stock])
            allGroup.leave()
            return
        }
        let url = URL(string: "https://tw.stock.yahoo.com/q/q?s=" + stock.sId)
        var urlRequest = URLRequest(url: url!,timeoutInterval: 30)
        let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_12_6) AppleWebKit/605.1.12 (KHTML, like Gecko) Version/11.1 Safari/605.1.12"
        urlRequest.addValue(userAgent, forHTTPHeaderField: "User-Agent")
//        urlRequest.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData

        let task = URLSession.shared.dataTask(with: urlRequest, completionHandler: {(data, response, error) in
            if error == nil {
                let big5 = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosChineseTrad.rawValue))
                if let downloadedData = String(data:data!, encoding:String.Encoding(rawValue: big5)) {

                    /* sample data
                     <td width=160 align=right><font color=#3333FF class=tt>　資料日期: 106/04/25</font></td>\n\t</tr>\n    </table>\n<table border=0 cellSpacing=0 cellpadding=\"0\" width=\"750\">\n  <tr>\n    <td>\n      <table border=2 width=\"750\">\n        <tr bgcolor=#fff0c1>\n          <th align=center >股票<br>代號</th>\n          <th align=center width=\"55\">時間</th>\n          <th align=center width=\"55\">成交</th>\n\n          <th align=center width=\"55\">買進</th>\n          <th align=center width=\"55\">賣出</th>\n          <th align=center width=\"55\">漲跌</th>\n          <th align=center width=\"55\">張數</th>\n          <th align=center width=\"55\">昨收</th>\n          <th align=center width=\"55\">開盤</th>\n\n          <th align=center width=\"55\">最高</th>\n          <th align=center width=\"55\">最低</th>\n          <th align=center>個股資料</th>\n        </tr>\n        <tr>\n          <td align=center width=105><a\n\t  href=\"/q/bc?s=2330\">2330台積電</a><br><a href=\"/pf/pfsel?stocklist=2330;\"><font size=-1>加到投資組合</font><br></a></td>\n                <td align=\"center\" bgcolor=\"#FFFfff\" nowrap>13:11</td>\n                <td align=\"center\" bgcolor=\"#FFFfff\" nowrap><b>191.0</b></td>\n                <td align=\"center\" bgcolor=\"#FFFfff\" nowrap>190.5</td>\n                <td align=\"center\" bgcolor=\"#FFFfff\" nowrap>191.0</td>\n                <td align=\"center\" bgcolor=\"#FFFfff\" nowrap><font color=#ff0000>△1.0\n                <td align=\"center\" bgcolor=\"#FFFfff\" nowrap>23,282</td>\n                <td align=\"center\" bgcolor=\"#FFFfff\" nowrap>190.0</td>\n                <td align=\"center\" bgcolor=\"#FFFfff\" nowrap>190.5</td>\n                <td align=\"center\" bgcolor=\"#FFFfff\" nowrap>191.0</td>\n                <td align=\"center\" bgcolor=\"#FFFfff\" nowrap>189.5</td>\n          <td align=center width=137 class=\"tt\">
                     */

                    //取日期 -> yDate
                    let leading = "<td width=160 align=right><font color=#3333FF class=tt>　資料日期: "
                    let trailing = "</font></td>\n\t</tr>\n    </table>\n<table border=0 cellSpacing=0 cellpadding=\"0\" width=\"750\">\n  <tr>\n    <td>\n      <table border=2 width=\"750\">\n        <tr bgcolor=#fff0c1>\n          <th align=center >股票<br>代號</th>"
                    if let yDateRange = downloadedData.range(of: leading+"(.+)"+trailing, options: .regularExpression) {
                        let startIndex = downloadedData.index(yDateRange.lowerBound, offsetBy: leading.count)
                        let endIndex = downloadedData.index(yDateRange.upperBound, offsetBy: 0-trailing.count)
                        let yDate = downloadedData[startIndex..<endIndex]

                        let leading = "<td align=\"center\" bgcolor=\"#FFFfff\" nowrap>"
                        let trailing = "</td>"
                        let yColumn:[String] = self.matches(for: leading, with: trailing, in: downloadedData)
                        if yColumn.count >= 9 {
                            let yTime = yColumn[0]
                            if let day = twDateTime.dateFromROCString(String(yDate)) {
                                if let dt1 = twDateTime.strictDateFromString(twDateTime.stringFromDate(day) + " " + yTime, format: "yyyy/MM/dd HH:mm") {
                                    if !twDateTime.isDateInToday(dt1) {
                                        simLog.addLog("(\(self.stockProgress)/\(self.stockCount))\(stock.sId)\(stock.sName) yahoo 非今日資料，略過")
                                    } else {
                                        if let close = YahooValueParser.price(yColumn[1], strippingHTML: true),
                                           let open = YahooValueParser.price(yColumn[6], strippingHTML: true),
                                           let high = YahooValueParser.price(yColumn[7], strippingHTML: true),
                                           let low = YahooValueParser.price(yColumn[8], strippingHTML: true),
                                           let volume = YahooValueParser.volume(yColumn[4], strippingHTML: true) {
                                            if let trade = try? Trade.ensureTrade(in: self.context, for: stock, on: dt1) {
                                                let hasAuthoritativeTWSEPrice = trade.dataSource == "TWSE"
                                                    && trade.priceClose.isFinite
                                                    && trade.priceClose > 0
                                                if (dt1 > trade.dateTime || trade.priceClose != close)
                                                    && !hasAuthoritativeTWSEPrice {
                                                    self.timeLastTrade = dt1
                                                    trade.dateTime = dt1
                                                    trade.priceClose = close
                                                    trade.priceOpen = open
                                                    trade.priceHigh = high
                                                    trade.priceLow  = low
                                                    trade.volumeClose = volume
                                                    trade.dataSource   = "yahoo"
                                                    try? self.context.save() //由simTechnical執行trade.objectWillChange.send()
                                                    let sName:String? = stock.sName
                                                    simLog.addLog("(\(self.stockProgress)/\(self.stockCount))\(stock.sId)\(sName ?? "????") yahoo 成交價 \(String(format:"%.2f ",close))" + twDateTime.stringFromDate(dt1, format: "HH:mm:ss"))
                                                    self.technicalUpdate(stock: stock, action: .realtime)
                                                } else {
                                                    simLog.addLog("(\(self.stockProgress)/\(self.stockCount))\(stock.sId)\(stock.sName) yahoo 未更新 \(String(format:"%.2f",close))")
                                                }
                                            }
                                        } else {
                                            simLog.addLog("(\(self.stockProgress)/\(self.stockCount))\(stock.sId)\(stock.sName) yahoo 行情含無效數值：\(yColumn.prefix(9))")
                                        }
                                    }
                                }   //if let dt0
                            }   //if let dt
                        }   //if yColumn.count >= 9
                    } else {  //取quoteTime: if let yDateRange
                        simLog.addLog("(\(self.stockProgress)/\(self.stockCount))\(stock.sId)\(stock.sName) yahoo：解析無交易資料。")
                    }
                }  else { //if let downloadedData =
                    simLog.addLog("(\(self.stockProgress)/\(self.stockCount))\(stock.sId)\(stock.sName) yahoo：下載無資料。")
                }   //if let downloadedData
            } else {
                simLog.addLog("(\(self.stockProgress)/\(self.stockCount))\(stock.sId)\(stock.sName) yahoo：下載有誤 \(String(describing: error))")
            }   //if error == nil
            self.runP10([stock])
            self.progressNotify(self.stockAction == "查詢盤中價" ? 1 : 0)
            self.allGroup.leave()
        })  //let task =
        task.resume()
    }

    @MainActor private func matches(for leading: String, with trailing: String, in text: String) -> [String] {
        do {    //依頭尾正規式切割欄位
            let regex = try NSRegularExpression(pattern: leading+"([0-9|,.%]+?)"+trailing)
            let nsString = text as NSString
            let results = regex.matches(in: text, range: NSRange(location: 0, length: nsString.length))
            return results.map {nsString.substring(with: $0.range).replacingOccurrences(of: leading, with: "").replacingOccurrences(of: trailing, with: "")}
        } catch let error {
            simLog.addLog("(\(self.stockProgress)/\(self.stockCount))yahoo matches：正規式切割欄位失敗 \( error.localizedDescription)\n\(leading)\n\(trailing)\n\(text)")
            return []
        }
    }

    @MainActor private func yahooQuote(
        _ stock: Stock,
        participatesInLegacyGroup: Bool = true,
        forceSimulationRefresh: Bool = false,
        completion: ((YahooQuoteResult) -> Void)? = nil
    ) { //, allGroup:DispatchGroup, twseGroup:DispatchGroup) {
        var didSucceed = false
        var didUpdate = false
        let url = URL(string: "https://tw.stock.yahoo.com/quote/" + stock.sId)
        let urlRequest = URLRequest(url: url!,timeoutInterval: 30)
        let task = URLSession.shared.dataTask(with: urlRequest, completionHandler: {(data, response, error) in
            Task { @MainActor in
            if error == nil {
                if let downloadedData = String(data:data!, encoding:.utf8) {

                    /* sample data
                     <li class=\"price-detail-item H(32px) Mx(10px) D(f) Jc(sb) Ai(c) Bxz(bb) Px(0px) Py(4px) Bdbs(s) Bdbc($bd-primary-divider) Bdbw(1px)\"><span class=\"C(#232a31) Fz(16px)--mobile Fz(14px)\">開盤</span><span class=\"Fw(600) Fz(16px)--mobile Fz(14px) D(f) Ai(c) C($c-trend-up)\">295.0</span></li>
                     <li class=\"price-detail-item H(32px) Mx(10px) D(f) Jc(sb) Ai(c) Bxz(bb) Px(0px) Py(4px) Bdbs(s) Bdbc($bd-primary-divider) Bdbw(1px)\"><span class=\"C(#232a31) Fz(16px)--mobile Fz(14px)\">最高</span><span class=\"Fw(600) Fz(16px)--mobile Fz(14px) D(f) Ai(c) C($c-trend-up)\">296.5</span></li>
                     <li class=\"price-detail-item H(32px) Mx(10px) D(f) Jc(sb) Ai(c) Bxz(bb) Px(0px) Py(4px) Bdbs(s) Bdbc($bd-primary-divider) Bdbw(1px)\"><span class=\"C(#232a31) Fz(16px)--mobile Fz(14px)\">最低</span><span class=\"Fw(600) Fz(16px)--mobile Fz(14px) D(f) Ai(c) C($c-trend-down)\">289.0</span></li>
                     <li class=\"price-detail-item H(32px) Mx(10px) D(f) Jc(sb) Ai(c) Bxz(bb) Px(0px) Py(4px) Bdbs(s) Bdbc($bd-primary-divider) Bdbw(1px)\"><span class=\"C(#232a31) Fz(16px)--mobile Fz(14px)\">均價</span><span class=\"Fw(600) Fz(16px)--mobile Fz(14px) D(f) Ai(c) C($c-trend-up)\">292.9</span></li>
                     <li class=\"price-detail-item H(32px) Mx(10px) D(f) Jc(sb) Ai(c) Bxz(bb) Px(0px) Py(4px) Bdbs(s) Bdbc($bd-primary-divider) Bdbw(1px)\"><span class=\"C(#232a31) Fz(16px)--mobile Fz(14px)\">成交</span><span class=\"Fw(600) Fz(16px)--mobile Fz(14px)\">1.02</span></li>
                     <li class=\"price-detail-item H(32px) Mx(10px) D(f) Jc(sb) Ai(c) Bxz(bb) Px(0px) Py(4px) Bdbs(s) Bdbc($bd-primary-divider) Bdbw(1px)\"><span class=\"C(#232a31) Fz(16px)--mobile Fz(14px)\">昨收</span><span class=\"Fw(600) Fz(16px)--mobile Fz(14px) D(f) Ai(c)\">290.5</span></li>
                     <li class=\"price-detail-item H(32px) Mx(10px) D(f) Jc(sb) Ai(c) Bxz(bb) Px(0px) Py(4px) Bdbs(s) Bdbc($bd-primary-divider) Bdbw(1px)\"><span class=\"C(#232a31) Fz(16px)--mobile Fz(14px)\">漲跌</span><span class=\"Fw(600) Fz(16px)--mobile Fz(14px) D(f) Ai(c) C($c-trend-down)\"><span class=\"Mend(4px) Bds(s)\" style=\"border-color:#00ab5e transparent transparent transparent;border-width:7px 5px 0 5px\"></span>0.34%</span></li>
                     <li class=\"price-detail-item H(32px) Mx(10px) D(f) Jc(sb) Ai(c) Bxz(bb) Px(0px) Py(4px) Bdbs(s) Bdbc($bd-primary-divider) Bdbw(1px)\"><span class=\"C(#232a31) Fz(16px)--mobile Fz(14px)\">漲跌</span><span class=\"Fw(600) Fz(16px)--mobile Fz(14px) D(f) Ai(c) C($c-trend-down)\"><span class=\"Mend(4px) Bds(s)\" style=\"border-color:#00ab5e transparent transparent transparent;border-width:7px 5px 0 5px\"></span>1.0</span></li>
                     <li class=\"price-detail-item H(32px) Mx(10px) D(f) Jc(sb) Ai(c) Bxz(bb) Px(0px) Py(4px) Bdbs(s) Bdbc($bd-primary-divider) Bdbw(1px)\"><span class=\"C(#232a31) Fz(16px)--mobile Fz(14px)\">總量</span><span class=\"Fw(600) Fz(16px)--mobile Fz(14px)\">348</span></li>
                     <li class=\"price-detail-item H(32px) Mx(10px) D(f) Jc(sb) Ai(c) Bxz(bb) Px(0px) Py(4px) Bdbs(s) Bdbc($bd-primary-divider) Bdbw(1px)\"><span class=\"C(#232a31) Fz(16px)--mobile Fz(14px)\">昨量</span><span class=\"Fw(600) Fz(16px)--mobile Fz(14px)\">1,340</span></li>
                     */

                    //取日期 -> yDate
                    let leading = "<time datatime=\""
                    let trailing = "\">"
                    if let yDateRange = downloadedData.range(of: leading+"(.+?)"+trailing, options: .regularExpression) {
                        let startIndex = downloadedData.index(yDateRange.lowerBound, offsetBy: leading.count)
                        let endIndex = downloadedData.index(yDateRange.upperBound, offsetBy: 0-trailing.count)
                        let yDate = String(downloadedData[startIndex..<endIndex])

                        if let dt = twDateTime.strictDateFromString(yDate, format: "yyyy/MM/dd HH:mm")
                            ?? twDateTime.dateFromInternetTimestamp(yDate) {
                            if dt > twDateTime.now().addingTimeInterval(twDateTime.quoteFutureTolerance) {
                                simLog.addLog("(\(self.stockProgress)/\(self.stockCount))\(stock.sId)\(stock.sName) yahoo 日期在未來，略過")
                            } else {
                                let rawValues = [
                                    "成交": YahooValueParser.labeledValue("成交", inHTML: downloadedData),
                                    "開盤": YahooValueParser.labeledValue("開盤", inHTML: downloadedData),
                                    "最高": YahooValueParser.labeledValue("最高", inHTML: downloadedData),
                                    "最低": YahooValueParser.labeledValue("最低", inHTML: downloadedData),
                                    "總量": YahooValueParser.labeledValue("總量", inHTML: downloadedData)
                                ]
                                if let closeRaw = rawValues["成交"] ?? nil,
                                   let openRaw = rawValues["開盤"] ?? nil,
                                   let highRaw = rawValues["最高"] ?? nil,
                                   let lowRaw = rawValues["最低"] ?? nil,
                                   let volumeRaw = rawValues["總量"] ?? nil,
                                   let close = YahooValueParser.price(closeRaw),
                                   let open = YahooValueParser.price(openRaw),
                                   let high = YahooValueParser.price(highRaw),
                                   let low = YahooValueParser.price(lowRaw),
                                   let volume = YahooValueParser.volume(volumeRaw) {
                                            if let trade = try? Trade.ensureTrade(in: self.context, for: stock, on: dt) {
                                                let hasAuthoritativeTWSEPrice = trade.dataSource == "TWSE"
                                                    && trade.priceClose.isFinite
                                                    && trade.priceClose > 0
                                                if (dt > trade.dateTime || trade.priceClose != close)
                                                    && !hasAuthoritativeTWSEPrice {
                                                    self.timeLastTrade = dt
                                                    trade.dateTime = dt
                                                    trade.priceClose = close
                                                    trade.priceOpen = open
                                                    trade.priceHigh = high
                                                    trade.priceLow  = low
                                                    trade.volumeClose = volume
                                                    trade.dataSource   = "yahoo"
                                                    do {
                                                        // Raw input and downstream responsibility are one save,
                                                        // including this legacy realtime entry point.
                                                        try self.persistDirtyState(for: stock, plan: RecalculationPlan(
                                                            technical: .from(twDateTime.startOfDay(dt)), simulation: .none))
                                                        didUpdate = true
                                                        didSucceed = true
                                                        simLog.addLog("\(stock.sId)\(stock.sName) yahoo 成交價 \(close)")
                                                        self.technicalUpdate(stock: stock, action: .realtime)
                                                    } catch {
                                                        simLog.addLog("\(stock.sId) Yahoo 保存失敗，保留重算責任：\(error)")
                                                    }
                                                } else {
                                                    didSucceed = true
                                                    simLog.addLog("(\(self.stockProgress)/\(self.stockCount))\(stock.sId)\(stock.sName) yahoo 未更新 \(String(format:"%.2f",close))")
                                                }
                                            }
                                } else {
                                    simLog.addLog("(\(self.stockProgress)/\(self.stockCount))\(stock.sId)\(stock.sName) yahoo 行情含無效數值：\(rawValues)")
                                }
                            }
                        }   //if let dt
                    } else {  //取quoteTime: if let yDateRange
                        simLog.addLog("(\(self.stockProgress)/\(self.stockCount))\(stock.sId)\(stock.sName) yahoo：解析無交易資料。")
                    }
                }  else {//if let downloadedData
                    simLog.addLog("(\(self.stockProgress)/\(self.stockCount))\(stock.sId)\(stock.sName) yahoo：下載無資料。")
                }
            } else {
                simLog.addLog("(\(self.stockProgress)/\(self.stockCount))\(stock.sId)\(stock.sName) yahoo：下載有誤 \(String(describing: error))")
            }   //if error == nil
            if didSucceed {
                simLog.markYahooRecovered(stockID: stock.sId)
            }
            if forceSimulationRefresh && !didUpdate {
                self.refreshSameDayMarketSimulation(for: stock, asOf: twDateTime.now())
            }
            self.runP10([stock])
            if participatesInLegacyGroup {
                self.progressNotify(self.stockAction == "查詢盤中價" ? 1 : 0)
                self.allGroup.leave()
            }
            completion?(YahooQuoteResult(succeeded: didSucceed, updated: didUpdate))
            }
        })  //let task =
        task.resume()
    }












    @MainActor
    func twseRequestAsync(
        stock: Stock,
        dateStart: Date,
        recalculate: Bool = true,
        clock: @escaping () -> Date = twDateTime.now
    ) async -> Bool {
        guard !Task.isCancelled else { return false }
        let cancellation = PriceRequestCancellation()
        let errorCountBeforeRequest = errorTWSE
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let group = DispatchGroup()
                group.enter()

                self.twseRequest(
                    stock: stock,
                    dateStart: dateStart,
                    stockGroup: group,
                    recalculate: recalculate,
                    clock: clock,
                    permitsSave: { !cancellation.isCancelled },
                    startRequest: { cancellation.start($0) }
                )

                group.notify(queue: .main) {
                    continuation.resume()
                }
            }
        } onCancel: { cancellation.cancel() }
        return !Task.isCancelled && errorTWSE == errorCountBeforeRequest
    }

    @MainActor func twseRequest(
        stock: Stock,
        dateStart: Date,
        stockGroup: DispatchGroup,
        recalculate: Bool = true,
        clock: @escaping () -> Date = twDateTime.now,
        permitsSave: @escaping @Sendable () -> Bool = { true },
        startRequest: (URLSessionDataTask) -> Void = { $0.resume() }
    ) {
        // A response cannot certify days which were still in the future when
        // requested, even if the callback is applied after midnight/month-end.
        let requestedAt = clock()
        let sId = stock.sId
        let sName = stock.sName
        let dateStartText = twDateTime.stringFromDate(dateStart)
        let ymdStart = twDateTime.stringFromDate(dateStart, format: "yyyyMMdd")

        guard let url = URL(string: "https://www.twse.com.tw/exchangeReport/STOCK_DAY?&date=\(ymdStart)&stockNo=\(sId)") else {
            simLog.addLog("\(sId)\(sName) TWSE \(dateStartText) invalid url")
            errorTWSE += 1
            stockGroup.leave()
            return
        }

        let request = URLRequest(url: url, timeoutInterval: 30)

        let task = priceSession.dataTask(with: request) { [weak self] data, response, error in
            guard let self else {
                Task { @MainActor in stockGroup.leave() }
                return
            }

            do {
                if let error {
                    throw Technical.requestError.error(msg: "\(error)")
                }

                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    throw Technical.requestError.error(msg: "invalid HTTP response")
                }
                guard let jsonData = data else {
                    throw Technical.requestError.error(msg: "no data")
                }

                if recalculate, let jsonString = String(data: jsonData, encoding: .utf8) {
                    simLog.addLog("TWSE RAW \(sId): \(jsonString.prefix(200))")
                }

                guard let jroot = try JSONSerialization.jsonObject(
                    with: jsonData,
                    options: .allowFragments
                ) as? [String: Any] else {
                    throw Technical.requestError.error(msg: "invalid jroot")
                }

                guard let stat = jroot["stat"] as? String else {
                    throw Technical.requestError.error(msg: "no stat")
                }

                guard stat == "OK" else {
                    throw Technical.requestError.error(msg: "stat is not OK: \(stat)")
                }

                guard let jdata = jroot["data"] as? [[String]] else {
                    throw Technical.requestError.error(msg: "缺少月行情資料，保留未確認狀態")
                }

                let parsed = try TWSEMonthlyResponse(rows: jdata, month: dateStart)
                let records = parsed.prices

                if recalculate {
                    for r in records.prefix(3) {
                        simLog.addLog("PARSE \(sId): close=\(r.close) open=\(r.open)")
                    }
                }

                // ✅ 關鍵：回 MainActor 寫 SwiftData
                Task { @MainActor in
                    guard permitsSave() else { stockGroup.leave(); return }
                    // Use request time, not callback time, for full-month
                    // evidence. A new-month request can certify the prior month.
                    let month = twDateTime.monthRange(containing: dateStart)
                    let confirmedThrough = month.upperBound <= requestedAt
                        ? twDateTime.endOfDay(twDateTime.addDays(-1, to: month.upperBound))
                        : twDateTime.endOfDay(parsed.lastDate)
                    var count = 0
                    var rowFailed = false
                    let previousCoverage = stock.twseHistoryCoverage
                    let previousFirstDate = try? Trade.first(in: self.context, for: stock)?.dateTime
                    let previousLastDate = try? Trade.last(in: self.context, for: stock)?.dateTime
                    var changes = TradeChangeSet(
                        previousFirstDate: previousFirstDate ?? nil,
                        previousLastDate: previousLastDate ?? nil
                    )

                    for record in records {
                        do {
                            let existing = try Trade.fetch(in: self.context, for: stock, on: record.date)
                            let trade = existing ?? Trade(
                                stock: stock,
                                dateTime: twDateTime.time1330(record.date)
                            )
                            if existing == nil {
                                self.context.insert(trade)
                            }
                            if recalculate {
                                simLog.addLog("BEFORE \(sId): old=\(trade.priceClose) new=\(record.close)")
                            }

                            let epsilon = 0.0001

                            if trade.dataSource == "TWSE",
                               abs(trade.priceClose - record.close) < epsilon,
                               abs(trade.priceOpen - record.open) < epsilon,
                               abs(trade.priceHigh - record.high) < epsilon,
                               abs(trade.priceLow - record.low) < epsilon,
                               abs(trade.volumeClose - record.volume) < epsilon {
                                continue
                            }

                            if existing == nil {
                                changes.insertedDates.insert(record.date)
                            } else {
                                changes.modifiedDates.insert(record.date)
                            }

                            trade.dateTime = twDateTime.time1330(record.date)
                            trade.priceOpen = record.open
                            trade.priceHigh = record.high
                            trade.priceLow = record.low
                            trade.priceClose = record.close
                            trade.volumeClose = record.volume
                            trade.dataSource = "TWSE"

                            if recalculate {
                                simLog.addLog("AFTER \(sId): now=\(trade.priceClose)")
                            }

                            if stock.dateFirst > record.date {
                                stock.dateFirst = record.date
                            }

                            count += 1
                        } catch {
                            rowFailed = true
                            simLog.addLog("\(sId)\(sName) TWSE trade save error: \(error)")
                        }
                    }

                    simLog.addLog("COUNT \(sId): \(count)")
                    if rowFailed { self.errorTWSE += 1 }
                    if count > 0 || !rowFailed {
                        if count > 0 { self.officialPriceRevision += 1 }
                        do {
                            if !rowFailed { try stock.confirmHistoryMonth(dateStart, through: confirmedThrough, noPriceDays: parsed.noPriceDays) }
                        } catch { self.errorTWSE += 1 }
                        if recalculate {
                            var sourceSaved = false
                            do {
                                let plan = try self.recalculationPlan(stock: stock, changes: changes)
                                // Save raw prices together with recovery markers first. If the
                                // app exits during recalculation, the next run resumes safely.
                                try self.persistDirtyState(for: stock, plan: plan)
                                sourceSaved = true
                                simLog.addLog("RAW SAVE OK \(sId)")
                                let trace = try self.recalculate(stock: stock, plan: plan)
                                simLog.addLog("RECALC OK \(sId): 技術\(trace.technicalDates.count)筆/模擬\(trace.simulationDates.count)筆")
                            } catch {
                                if !sourceSaved { stock.twseHistoryCoverage = previousCoverage }
                                simLog.addLog("SAVE/RECALC ERROR \(sId): \(error)")
                                self.errorTWSE += 1
                            }
                        } else {
                            do {
                                let plan = try self.recalculationPlan(stock: stock, changes: changes)
                                try self.persistDirtyState(for: stock, plan: plan)
                                simLog.addLog("RAW SAVE OK \(sId): 已標記延後統一重算")
                            } catch {
                                stock.twseHistoryCoverage = previousCoverage
                                simLog.addLog("RAW SAVE ERROR \(sId): \(error)")
                                self.errorTWSE += 1
                            }
                        }
                        if let lastRecord = records.last,
                           let readback = try? Trade.fetch(in: self.context, for: stock, on: lastRecord.date) {
                            simLog.addLog("READBACK UPDATED \(sId): date=\(twDateTime.stringFromDate(readback.dateTime)) close=\(readback.priceClose)")
                        }
                    }

                    simLog.addLog("\(sId)\(sName) TWSE \(dateStartText) \(count)筆")
                    stockGroup.leave()
                }

            } catch Technical.requestError.warning(let msg) {
                Task { @MainActor in
                    simLog.addLog("\(sId)\(sName) TWSE \(dateStartText) \(msg)")
                    stockGroup.leave()
                }

            } catch Technical.requestError.error(let msg) {
                Task { @MainActor in
                    simLog.addLog("\(sId)\(sName) TWSE \(dateStartText) 下載或解析失敗：\(msg)")
                    self.errorTWSE += 1
                    stockGroup.leave()
                }

            } catch {
                Task { @MainActor in
                    simLog.addLog("\(sId)\(sName) TWSE \(dateStartText) \(error)")
                    self.errorTWSE += 1
                    stockGroup.leave()
                }
            }
        }

        startRequest(task)
    }

    enum requestError: Error {
        case error(msg:String)
        case warning(msg:String)
    }

    /*
    @MainActor func twseRequest(stock:Stock, dateStart:Date, stockGroup:DispatchGroup) {
        let ymdStart = twDateTime.stringFromDate(dateStart, format: "yyyyMMdd")
        guard let url = URL(string: "https://www.twse.com.tw/exchangeReport/STOCK_DAY?&date=\(ymdStart)&stockNo=\(stock.sId)") else {return}
        let request = URLRequest(url: url,timeoutInterval: 30)
        let task = URLSession.shared.dataTask(with: request, completionHandler: {(data, response, error) in
            do {
                guard let jsonData = data else { throw technical.requestError.error(msg:"no data") }
                guard let jroot = try JSONSerialization.jsonObject(with: jsonData, options: .allowFragments) as? [String:Any] else {throw technical.requestError.error(msg: "invalid jroot") }
                guard let stat = jroot["stat"] as? String else {throw technical.requestError.error(msg:"no rtmessage") }
                if stat != "OK" {
                    throw technical.requestError.error(msg:"stat is not OK")
                }
                guard let jdata = jroot["data"] as? [[String]] else {throw technical.requestError.warning(msg:"沒有交易資料？")}

                /*
                 "date": "20201210"
                 "title": "109年12月 2330 台積電           各日成交資訊"
                 "data": [[109/12/01, 38,341,265, 18,719,729,411, 489.50, 490.00, 483.50, 490.00, +9.50, 24,827], [109/12/02, 60,208,035, 29,970,556,095, 499.50, 500.00, 493.50, 499.00, +9.00, 35,624],
                 ..... [109/12/10, 43,991,133, 22,516,917,355, 511.00, 515.00, 510.00, 512.00, -8.00, 49,079]]
                 "stat": "OK"
                 "notes": ["符號說明:+/-/X表示漲/跌/不比價", "當日統計資訊含一般、零股、盤後定價、鉅額交易，不含拍賣、標購。", "ETF證券代號第六碼為K、M、S、C者，表示該ETF以外幣交易。"]
                 "fields": [日期,成交股數,成交金額,開盤價,最高價,最低價,收盤價,漲跌價差,成交筆數]
                 */

                var count:Int = 0
                for element in jdata {
                    let dt0 = element[0]
                    let ymd0 = dt0.components(separatedBy: "/")
                    if let y0 =  Int(ymd0[0]) {
                        let sy0 = String(y0 + 1911)
                        let sdate0 = String(sy0) + "/" + ymd0 [1] + "/" + ymd0[2]
                        if let dt = twDateTime.dateFromString(sdate0) {
                            if let close = Double(element[6].replacingOccurrences(of: ",", with: "")), close > 0 {
                                if let trade = try? Trade.ensureTrade(in: self.context, for: stock, on: dt) {
                                    if trade.dataSource == "TWSE" {
                                        continue
                                    }
                                    trade.dateTime = twDateTime.time1330(dt)
                                    trade.priceClose = close

                                    trade.priceOpen = Double(element[3].replacingOccurrences(of: ",", with: "")) ?? 0
                                    trade.priceHigh = Double(element[4].replacingOccurrences(of: ",", with: "")) ?? 0
                                    trade.priceLow  = Double(element[5].replacingOccurrences(of: ",", with: "")) ?? 0
                                    trade.volumeClose = (Double(element[1].replacingOccurrences(of: ",", with: "")) ?? 0) / 1000
                                    trade.dataSource   = "TWSE"
                                    count += 1
                                    try? self.context.save()
                                    if stock.dateFirst > dt {
                                        DispatchQueue.main.async {
                                            stock.dateFirst = dt
//                                            stock.save()
                                        }
                                    }
                                }
                            }   //if let close
                        }   //if let dt
                    }   //if let dt0
                }   //for
                simLog.addLog("\(stock.sId)\(stock.sName) TWSE \(twDateTime.stringFromDate(dateStart)) \(count)筆")
                if count > 0 {
                    self.technicalUpdate(stock: stock, action: .newTrades)
                }
            } catch technical.requestError.warning(let msg) {
                simLog.addLog("\(stock.sId)\(stock.sName) TWSE \(twDateTime.stringFromDate(dateStart)) \(msg)")
            } catch technical.requestError.error(let msg) {
                simLog.addLog("\(stock.sId)\(stock.sName) TWSE \(twDateTime.stringFromDate(dateStart)) \(msg)")
                self.errorTWSE += 1
            } catch {
                simLog.addLog("\(stock.sId)\(stock.sName) TWSE \(twDateTime.stringFromDate(dateStart)) \(error)")
                self.errorTWSE += 1
            }
            stockGroup.leave()
        })
        task.resume()
    }
    */







































}
