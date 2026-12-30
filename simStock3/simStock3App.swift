//
//  simStock3App.swift
//  simStock3
//
//  Created by peiyu on 2025/12/14.
//

import SwiftUI
import SwiftData

struct SimStockRootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var ui: uiObject
    @State private var navigation = StockListNavigation()
    @State private var parkedForBackgroundClose = false
    private let modelContainer: ModelContainer
    private var previewsTWSEBatch = false

    init(modelContainer: ModelContainer, isReadOnlySnapshot: Bool = false, previewsTWSEBatch: Bool = false) {
        self.modelContainer = modelContainer
        self.previewsTWSEBatch = previewsTWSEBatch
        _ui = StateObject(
            wrappedValue: uiObject(
                modelContext: modelContainer.mainContext,
                isReadOnlySnapshot: isReadOnlySnapshot
            )
        )
    }

    var body: some View {
        Group {
            if (ui.backgroundCloseActive || parkedForBackgroundClose) && scenePhase != .active {
                // The previous foreground scene might still be mounted on a
                // warm wake. Do not let store writes drive hidden @Query views.
                Color.clear
            } else {
                viewList(navigation: navigation)
                    .environmentObject(ui)
                    .modelContainer(modelContainer)
            }
        }
        .onChange(of: ui.backgroundCloseActive, initial: true) { _, isRunning in
            if isRunning && scenePhase != .active { parkedForBackgroundClose = true }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { parkedForBackgroundClose = false }
            else if ui.backgroundCloseActive { parkedForBackgroundClose = true }
        }
        .task {
                // This local version check must run even when SwiftUI reports
                // an initial inactive scene and never emits the expected
                // transition to this view.
#if DEBUG
                if previewsTWSEBatch {
                    // In-memory UI fixture: uses the same alert and continuation
                    // as real downloads, without network or normal-store writes.
                    ui.isUpdatingPrices = true
                    var remaining = 13
                    while remaining > 0 {
                        let progress = TWSEBatchProgress(stockHistoryMonths: remaining,
                                                         stockRecentMonths: 0, marketMonths: 0)
                        guard let months = await ui.requestTWSEBatchContinuation(progress, stocks: []) else {
                            ui.priceUpdateMessage = "已取消接續，已下載資料保留"
                            ui.isUpdatingPrices = false
                            return
                        }
                        remaining -= months
                        try? await Task.sleep(for: .milliseconds(400))
                    }
                    ui.priceUpdateMessage = "歷史資料已全部補齊"
                    ui.isUpdatingPrices = false
                    return
                }
#endif
                ui.startRequiredDataRuleMigrationIfNeeded()
            }
    }
}

// Ensure there is no other @main or @UIApplicationMain in the project (e.g., AppDelegate) to avoid multiple entry points.
@main
struct simStock3App: App {
    // Unit-test hosts must never launch the normal foreground update pipeline.
    // UI tests do not inject XCTestConfigurationFilePath into the application.
    private static var isUnitTestHost: Bool {
#if DEBUG
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
#else
        false
#endif
    }

    private static var isManualReplacementPreview: Bool {
#if DEBUG
        ProcessInfo.processInfo.arguments.contains("--preview-manual-replacement")
#else
        false
#endif
    }

    private static var isIconExplanationPreview: Bool {
#if DEBUG
        ProcessInfo.processInfo.arguments.contains("--preview-icon-explanations")
#else
        false
#endif
    }

    private static var isPendingHeaderPreview: Bool {
#if DEBUG
        ProcessInfo.processInfo.arguments.contains("--preview-pending-header")
#else
        false
#endif
    }

    private static var isLaunchScreenPreview: Bool {
#if DEBUG
        ProcessInfo.processInfo.arguments.contains("--preview-launch-screen")
#else
        false
#endif
    }

    private static var isForegroundResponsePreview: Bool {
#if DEBUG
        ForegroundPriceResponseFixtureData.isEnabled()
#else
        false
#endif
    }

    var sharedModelContainer: ModelContainer = {
        let schema = Schema([
            Stock.self, Trade.self, MarketDay.self
        ])
        let modelConfiguration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: Self.isManualReplacementPreview || Self.isUnitTestHost || Self.isIconExplanationPreview || Self.isPendingHeaderPreview || Self.isLaunchScreenPreview || Self.isForegroundResponsePreview)

        do {
            return try ModelContainer(for: schema, configurations: [modelConfiguration])
        } catch {
            fatalError("Could not create ModelContainer: \(error)")
        }
    }()

    init() {
        // Background registration is completed during App initialization, before launch ends.
        // Internal runners and previews must never schedule work against normal user data.
        let isolated = Self.isUnitTestHost || ProcessInfo.processInfo.arguments.dropFirst().contains { $0.hasPrefix("--") }
        if !isolated { BackgroundCloseRuntime.shared.configure(container: sharedModelContainer) }
    }

    var body: some Scene {
        WindowGroup {
#if DEBUG
            if Self.isUnitTestHost {
                Color.clear
            } else if Self.isForegroundResponsePreview {
                ForegroundPriceResponseFixture()
            } else if Self.isManualReplacementPreview {
                ManualReplacementPreview()
            } else if Self.isLaunchScreenPreview {
                StartupArtworkView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
            } else if Self.isPendingHeaderPreview {
                PendingHeaderPreview()
            } else if Self.isIconExplanationPreview {
                IconExplanationPreview()
            } else if ProcessInfo.processInfo.arguments.contains("--preview-history-cleanup-progress") {
                HistoryRebuildPreview(settings: true, cleanup: true, cleaning: true)
            } else if ProcessInfo.processInfo.arguments.contains("--preview-history-cleanup-flow") {
                HistoryRebuildPreview(settings: true, cleanup: true)
            } else if ProcessInfo.processInfo.arguments.contains("--preview-history-settings") {
                HistoryRebuildPreview(settings: true)
            } else if ProcessInfo.processInfo.arguments.contains("--preview-partial-batch") {
                HistoryRebuildPreview(partial: true, batch: true)
            } else if ProcessInfo.processInfo.arguments.contains("--preview-partial-calculation") {
                HistoryRebuildPreview(partial: true,
                    detail: ProcessInfo.processInfo.arguments.contains("--preview-trade-detail"))
            } else if ProcessInfo.processInfo.arguments.contains("--preview-history-rebuild") {
                HistoryRebuildPreview()
            } else if ProcessInfo.processInfo.arguments.contains("--preview-history-cleanup") {
                HistoryCleanupPreview()
            } else if ProcessInfo.processInfo.arguments.contains("--preview-twse-download-continuation") {
                SimStockRootView(
                    modelContainer: try! ModelContainer(for: Stock.self, Trade.self, MarketDay.self,
                        configurations: ModelConfiguration(isStoredInMemoryOnly: true)),
                    isReadOnlySnapshot: true, previewsTWSEBatch: true
                )
            } else if ProcessInfo.processInfo.arguments.contains("--prepare-documentation-screenshot-store") {
                InternalDocumentationScreenshotSeedRunnerView()
            } else if ProcessInfo.processInfo.arguments.contains("--diagnose-internal-twse-1101") {
                InternalTWSEDiagnosticRunnerView()
            } else if ProcessInfo.processInfo.arguments.contains("--backfill-internal-ab-pool") {
                InternalABPoolBackfillRunnerView()
            } else if ProcessInfo.processInfo.arguments.contains("--migrate-internal-ab-pool") {
                InternalABPoolMigrationRunnerView()
            } else if ProcessInfo.processInfo.arguments.contains("--prepare-internal-ab-nine-year-samples") {
                InternalABNineYearShardRunnerView()
            } else if ProcessInfo.processInfo.arguments.contains("--prepare-internal-sample-e-nine-year") {
                InternalSampleENineYearShardRunnerView()
            } else if ProcessInfo.processInfo.arguments.contains("--prepare-internal-40-stock-pool") {
                InternalFortyStockPoolPreparationRunnerView()
            } else if ProcessInfo.processInfo.arguments.contains("--backfill-internal-40-stock-pool") {
                InternalFortyStockPoolBackfillRunnerView()
            } else if ProcessInfo.processInfo.arguments.contains("--expand-internal-central-stock-pool") {
                InternalCentralStockPoolExpansionRunnerView()
            } else if ProcessInfo.processInfo.arguments.contains("--run-internal-40-stock-pool-t2") {
                InternalFortyStockPoolT2RunnerView()
            } else if ProcessInfo.processInfo.arguments.contains("--run-internal-40-stock-pool-s20") {
                InternalFortyStockPoolS20RunnerView()
            } else if ProcessInfo.processInfo.arguments.contains("--migrate-internal-central-pool-current") {
                InternalCurrentCentralStockPoolMigrationRunnerView()
            } else if ProcessInfo.processInfo.arguments.contains("--qualify-internal-sample-c-evaluation") {
                InternalSampleCQualificationRunnerView()
            } else if ProcessInfo.processInfo.arguments.contains("--prepare-internal-sample-c-evaluation") {
                InternalSampleCEvaluationRunnerView()
            } else if ProcessInfo.processInfo.arguments.contains("--prepare-internal-backtest") {
                InternalBacktestRunnerView()
            } else if ProcessInfo.processInfo.arguments.contains("--profile-internal-backtest-decision-base") {
                InternalBacktestDecisionBaseProfilerRunnerView()
            } else if ProcessInfo.processInfo.arguments.contains("--analyze-internal-backtest-decisions") {
                InternalBacktestDecisionAnalysisRunnerView()
            } else if ProcessInfo.processInfo.arguments.contains("--run-internal-backtest-report") {
                InternalBacktestReportRunnerView()
            } else if ProcessInfo.processInfo.arguments.contains("--browse-internal-backtest") {
                InternalBacktestBrowserView()
            } else {
                SimStockStartupView(modelContainer: sharedModelContainer)
            }
#else
            SimStockStartupView(modelContainer: sharedModelContainer)
#endif
        }
    }
}
