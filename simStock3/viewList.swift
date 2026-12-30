//
//  simStockListView.swift
//  simStock21
//
//  Created by peiyu on 2020/6/24.
//  Copyright © 2020 peiyu. All rights reserved.
//  

/*
import SwiftUI
import SwiftData
*/

//final class LocalTechnicalService: TechnicalService {
//    var progressTWSE: Int?
//    var countTWSE: Int?
//    var errorTWSE: Int = 0
//    func twseRequest(stock: Stock, dateStart: Date, stockGroup: DispatchGroup) {
//        // TODO: Replace with real implementation. For now, simulate an async completion.
//        simLog.addLog("[LocalTechnicalService] twseRequest for \(stock.sId) from \(twDateTime.stringFromDate(dateStart, format: "yyyy/MM/dd"))")
//        stockGroup.leave()
//    }
//}


import SwiftUI
import SwiftData

private enum StockListAlertItem: Identifiable {
    case migration(SimulationMigrationAlert)
    case twseBatch(TWSEBatchProgress)
    case stockRemoval(String)

    var id: String {
        switch self {
        case .migration(let alert):
            return "migration-\(alert.id)"
        case .twseBatch(let progress):
            return "twse-batch-\(progress.id)"
        case .stockRemoval(let stockID):
            return "stock-removal-\(stockID)"
        }
    }
}

nonisolated struct PriceUpdateLifecycleGate {
    enum Action: Equatable {
        case none
        case initial
        case resume
    }

    private(set) var hasStarted = false
    private(set) var didEnterBackground = false

    mutating func markBackground() {
        didEnterBackground = true
    }

    mutating func actionWhenReady(
        isSceneActive: Bool,
        hasStocks: Bool
    ) -> Action {
        guard isSceneActive, hasStocks else { return .none }

        if !hasStarted {
            hasStarted = true
            didEnterBackground = false
            return .initial
        }
        if didEnterBackground {
            didEnterBackground = false
            return .resume
        }
        return .none
    }
}

@MainActor @Observable final class StockListNavigation {
    var selectedStockID: String?
    var singleColumnPath: [String] = []
    var pageShowsTechnical = false
    var pageTechnicalDate: Date?
    var splitColumnVisibility: NavigationSplitViewVisibility = .all

    func selectStock(_ stockID: String) {
        selectedStockID = stockID
        if singleColumnPath != [stockID] { singleColumnPath = [stockID] }
    }
}

struct viewList: View {
    @Bindable var navigation: StockListNavigation = StockListNavigation()
    @ScaledMetric(relativeTo: .callout) private var compactSidebarPriceWidth: CGFloat = 84
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @EnvironmentObject private var ui: uiObject

    @Query(
        sort: [
            SortDescriptor(\Stock.group, order: .forward),
            SortDescriptor(\Stock.sName, order: .forward)
        ]
    )
    private var stocks: [Stock]

    @State private var priceUpdateLifecycle = PriceUpdateLifecycleGate()
    @State private var isSelecting = false
    @State private var selectedStocks: [Stock] = []
    @State private var stockPendingRemoval: Stock?
    @State private var isShowingGroupEditor = false
    @State private var isShowingSimulationSettings = false
    @State private var isShowingHistoryCleanup: Bool = {
#if DEBUG
        // Open the real sheet in the isolated UI fixture without depending
        // on Simulator's incomplete toolbar accessibility tree.
        ProcessInfo.processInfo.arguments.contains("--preview-history-cleanup-flow")
#else
        false
#endif
    }()
    @State private var priceUpdateIsRunning = false
    @State private var priceUpdateStatusMessage = ""
    @State private var catalogSearchText = ""
    @State private var isCatalogSearchPresented = false
    @State private var isCatalogSearchDismissalRequested = false
    @State private var didInitializeCatalogSearch = false
    @State private var shouldResumeCatalogSearchAfterGroupEditor = false
    @State private var shouldRestoreCatalogSearchAfterClear = false
    @State private var pendingCatalogDownloadStockIDs: Set<String> = []
    @State private var pendingCatalogDownloadTask: Task<Void, Never>?
    @State private var catalogSearchRefocusTask: Task<Void, Never>?
    @FocusState private var isCatalogSearchFocused: Bool

    var body: some View {
        GeometryReader { geometry in
            Group {
                if usesSplitLayout(in: geometry.size) {
                    splitLayout(compactLandscape: geometry.size.width < 1_200)
                } else {
                    singleColumnLayout
                }
            }
        }
        .task {
            guard !ui.isReadOnlySnapshot else { return }
            ui.updateStockCatalogIfNeeded()
            startPriceUpdateWhenReady()
        }
        .onChange(of: selectableStocks.map(\.sId), initial: true) { _, _ in
            startPriceUpdateWhenReady()
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            handleScenePhase(phase)
        }
        .onReceive(ui.$isUpdatingPrices) { isUpdating in
            priceUpdateIsRunning = isUpdating
        }
        .onReceive(ui.$priceUpdateMessage) { message in
            priceUpdateStatusMessage = message
        }
        .onChange(of: ui.isTradeOperationLocked) { _, isLocked in
            if isLocked {
                stopCatalogSearchForTradeOperation()
            }
        }
        .sheet(
            isPresented: $isShowingGroupEditor,
            onDismiss: resumeCatalogSearchAfterGroupEditorIfNeeded
        ) {
            GroupCompositionSheet(
                stocks: selectedStocks,
                groups: groupedStocks.map(\.group),
                suggestedGroupName: ui.newGroupName,
                onMove: moveSelectedStocks,
                onRemove: removeSelectedStocks
            )
        }
        .sheet(isPresented: $isShowingSimulationSettings, onDismiss: ui.simulationSettingsDidDismiss) {
            sheetListSetting(
                showSetting: $isShowingSimulationSettings,
                dateStart: defaults.start,
                moneyBase: defaults.money,
                autoInvest: defaults.invest,
                groups: groupedStocks.map(\.group)
            )
            .environmentObject(ui)
            .onAppear { ui.simulationSettingsWillPresent() }
        }
        .sheet(isPresented: $isShowingHistoryCleanup, onDismiss: ui.historyCleanupDidDismiss) {
            HistoryCleanupSheet().environmentObject(ui)
                .onAppear { ui.historyCleanupWillPresent() }
        }
        .alert(item: activeAlert) { alert in
            switch alert {
            case .migration(let migration):
                switch migration.kind {
                case .warning:
                    return Alert(
                        title: Text(migration.title ?? "新版規則需要重算"),
                        message: Text(migration.message),
                        dismissButton: .default(Text("開始重算")) {
                            ui.confirmRequiredSimulationMigration()
                        }
                    )
                case .result:
                    return Alert(
                        title: Text(migration.title ?? "資料規則更新結果"),
                        message: Text(migration.message),
                        dismissButton: .default(Text("知道了"))
                    )
                }
            case .twseBatch(let progress):
                return Alert(
                    title: Text("本批下載完成，繼續下載？"),
                    message: Text(progress.message),
                    primaryButton: .default(Text("繼續下載 \(progress.nextBatchMonths) 個月")) {
                        ui.resolveTWSEBatchContinuation(months: progress.nextBatchMonths)
                    },
                    secondaryButton: .cancel(Text("取消")) {
                        ui.resolveTWSEBatchContinuation(months: nil)
                    }
                )
            case .stockRemoval(let stockID):
                return Alert(
                    title: Text(stockRemovalConfirmationTitle(stockID: stockID)),
                    message: Text("移出後停止更新與模擬，清除舊人工操作；歷史價格保留。重新加入時會依目前預設完整重算。"),
                    primaryButton: .destructive(Text("移出股群")) {
                        removeStockFromGroup(stockID: stockID)
                    },
                    secondaryButton: .cancel(Text("取消")) {
                        stockPendingRemoval = nil
                    }
                )
            }
        }
    }

    private var activeAlert: Binding<StockListAlertItem?> {
        Binding(
            get: {
                if let migration = ui.simulationMigrationAlert {
                    return .migration(migration)
                }
                if let progress = ui.twseBatchPrompt {
                    return .twseBatch(progress)
                }
                if let stock = stockPendingRemoval {
                    return .stockRemoval(stock.sId)
                }
                return nil
            },
            set: { newValue in
                guard newValue == nil else { return }
                if ui.simulationMigrationAlert != nil {
                    ui.simulationMigrationAlert = nil
                } else if ui.twseBatchPrompt != nil {
                    // SwiftUI can clear presentation before invoking the
                    // selected button. Only that button resolves the waiter.
                    ui.twseBatchPrompt = nil
                } else {
                    stockPendingRemoval = nil
                }
            }
        )
    }

    private func usesSplitLayout(in size: CGSize) -> Bool {
        horizontalSizeClass == .regular
            // The software keyboard reduces the available height. Requiring a
            // clearly landscape-shaped window prevents a portrait iPad from
            // switching to two columns merely because search gained focus.
            && size.width >= size.height * 1.2
            && size.width >= 800
    }

    private var selectedStock: Stock? {
        guard let selectedStockID = navigation.selectedStockID else { return nil }
        return selectableStocks.first { $0.sId == selectedStockID }
    }

    private func stockRemovalConfirmationTitle(stockID: String) -> String {
        guard let stock = stocks.first(where: { $0.sId == stockID }) else {
            return "移出股群？"
        }
        return "將\(stock.sName)移出「\(stock.group)」？"
    }

    private var singleColumnLayout: some View {
        NavigationStack(path: $navigation.singleColumnPath) {
            List {
                if !isCatalogSearchPresented {
                    ForEach(groupedStocks, id: \.group) { section in
                        Section(section.group) {
                            ForEach(section.stocks) { stock in
                                if isSelecting {
                                    SelectableStockRow(
                                        stock: stock,
                                        isSelected: isSelected(stock),
                                        onSelect: { toggleSelection(of: stock) }
                                    )
                                } else {
                                    HStack(spacing: 8) {
                                        StockRow(stock: stock)
                                        Spacer(minLength: 0)
                                        Image(systemName: "chevron.right")
                                            .font(.footnote.weight(.semibold))
                                            .foregroundStyle(.tertiary)
                                            .accessibilityHidden(true)
                                    }
                                    .contentShape(Rectangle())
                                    .onTapGesture { selectStockForPage(stock.sId) }
                                    .accessibilityElement(children: .contain)
                                    .accessibilityAction(named: "開啟個股") {
                                        selectStockForPage(stock.sId)
                                    }
                                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                        stockRemovalSwipeAction(for: stock)
                                    }
                                }
                            }
                        }
                    }
                } else {
                    Section("尚未加入股群的上市股票") {
                        if catalogSearchKeywords.isEmpty {
                            ContentUnavailableView(
                                "搜尋上市股票",
                                systemImage: "magnifyingglass",
                                description: Text("輸入股票代號或簡稱；空格與逗號可分隔多個條件。")
                            )
                        } else if catalogSearchResults.isEmpty {
                            if let stock = exactGroupedStockMatch {
                                ContentUnavailableView(
                                    "\(stock.sId) \(stock.sName)已在股群中",
                                    systemImage: "checkmark.circle",
                                    description: Text("目前位於「\(stock.group)」，不需重複加入。")
                                )
                            } else {
                                ContentUnavailableView(
                                    "查無符合的上市股票",
                                    systemImage: "magnifyingglass",
                                    description: Text("請嘗試輸入部分代號或簡稱。")
                                )
                            }
                        } else {
                            ForEach(catalogSearchResults) { stock in
                                Button {
                                    toggleSelection(of: stock)
                                } label: {
                                    CatalogSearchStockRow(
                                        stock: stock,
                                        isSelected: isSelected(stock)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(ExplainedOperationStyle(explanation: .selection))
                            }
                        }
                    }
                }
            }
            .modifier(
                StockCatalogSearchModifier(
                    text: catalogSearchTextBinding,
                    isPresented: $isCatalogSearchPresented,
                    isFocused: $isCatalogSearchFocused,
                    isEnabled: !ui.isTradeOperationLocked
                )
            )
            .safeAreaInset(edge: .top, spacing: 0) {
                if isCatalogSearchPresented {
                    HStack {
                        Button("取消") {
                            dismissCatalogSearch()
                        }

                        Spacer()

                        if hasValidCatalogSelection {
                            Button("加入股群") {
                                isShowingGroupEditor = true
                            }
                            .fontWeight(.semibold)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(.bar)
                    .overlay(alignment: .bottom) {
                        Divider()
                    }
                }
            }
            .onAppear {
                guard !didInitializeCatalogSearch else { return }
                didInitializeCatalogSearch = true
                isCatalogSearchFocused = false
                isCatalogSearchPresented = false
            }
            .onChange(of: isCatalogSearchPresented) { wasPresented, isPresented in
                if isPresented {
                    if !wasPresented {
                        ui.catalogSearchDidBegin()
                        selectedStocks.removeAll()
                        isSelecting = false
                    }
                    pendingCatalogDownloadTask?.cancel()
                    pendingCatalogDownloadTask = nil
                } else if wasPresented {
                    if isCatalogSearchDismissalRequested {
                        completeCatalogSearchDismissal()
                    } else if isShowingGroupEditor
                                || shouldResumeCatalogSearchAfterGroupEditor {
                        // SwiftUI may set `isPresented` to false when the
                        // group editor is being presented. Keep that workflow
                        // active until the sheet has finished dismissing.
                        isCatalogSearchPresented = true
                        requestCatalogSearchFocus()
                    } else if shouldRestoreCatalogSearchAfterClear {
                        // SwiftUI also hides `searchable` when its clear button
                        // is tapped. The search-text binding records that user
                        // intent so it cannot be confused with Cancel.
                        shouldRestoreCatalogSearchAfterClear = false
                        isCatalogSearchPresented = true
                        requestCatalogSearchFocus()
                    } else {
                        shouldResumeCatalogSearchAfterGroupEditor = false
                        completeCatalogSearchDismissal()
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if ui.isChangingSimulation || !ui.simulationStatusMessage.isEmpty {
                    SimulationStatusBar(
                        isRecalculating: ui.isChangingSimulation
                            || ui.isMigratingSimulationData,
                        message: ui.simulationStatusMessage
                    )
                } else if priceUpdateIsRunning || !priceUpdateStatusMessage.isEmpty {
                    PriceUpdateStatusBar(
                        isUpdating: priceUpdateIsRunning,
                        message: priceUpdateStatusMessage,
                        calendarConfirmation: ui.calendarConfirmation,
                        hasIncompleteWork: ui.priceUpdateHasIncompleteWork
                    )
                }
            }
            .navigationTitle(
                isSelecting || (isCatalogSearchPresented && hasValidCatalogSelection)
                    ? "已選 \(selectedStocks.count) 檔"
                    : ""
            )
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: String.self) { stockID in
                if let stock = selectableStocks.first(where: { $0.sId == stockID }) {
                    viewPage(
                        stock: stock,
                        prefix: stock.prefix,
                        sharedTechnicalVisibility: $navigation.pageShowsTechnical,
                        sharedTechnicalDate: $navigation.pageTechnicalDate
                    )
                } else {
                    ContentUnavailableView(
                        "找不到股票",
                        systemImage: "exclamationmark.triangle"
                    )
                }
            }
            .toolbar {
                stockListToolbar(showsSimulationSettings: true)
            }
        }
        .onChange(of: navigation.singleColumnPath) { _, path in
            if let stockID = path.last {
                navigation.selectedStockID = stockID
            }
        }
    }

    private func splitLayout(compactLandscape: Bool) -> some View {
        VStack(spacing: 0) {
            NavigationSplitView(columnVisibility: $navigation.splitColumnVisibility) {
                List {
                    ForEach(groupedStocks, id: \.group) { section in
                        Section(section.group) {
                            ForEach(section.stocks) { stock in
                                if isSelecting {
                                    SidebarSelectableStockRow(
                                        stock: stock,
                                        isSelected: isSelected(stock),
                                        usesCompactLayout: compactLandscape,
                                        onSelect: { toggleSelection(of: stock) }
                                    )
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                } else {
                                    SidebarStockRow(
                                        stock: stock,
                                        usesCompactLayout: compactLandscape
                                    )
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                    .onTapGesture { selectStockForPage(stock.sId) }
                                    .accessibilityAction(named: "開啟個股") {
                                        selectStockForPage(stock.sId)
                                    }
                                    .listRowBackground(
                                        navigation.selectedStockID == stock.sId
                                            ? Color.accentColor.opacity(0.14)
                                            : Color.clear
                                    )
                                    .accessibilityValue(
                                        navigation.selectedStockID == stock.sId ? "已選取" : ""
                                    )
                                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                        stockRemovalSwipeAction(for: stock)
                                    }
                                }
                            }
                        }
                    }
                }
                .navigationBarTitleDisplayMode(.inline)
                .navigationSplitViewColumnWidth(
                    min: compactLandscape ? 240 + compactSidebarPriceWidth - 68 : 300,
                    ideal: compactLandscape ? 260 + compactSidebarPriceWidth - 68 : 340,
                    max: compactLandscape ? 285 + compactSidebarPriceWidth - 68 : 390
                )
                .toolbar {
                    stockListToolbar(showsSimulationSettings: false, showsHistoryCleanup: !compactLandscape)
                }
            } detail: {
                if let selectedStock {
                    viewPage(
                        stock: selectedStock,
                        prefix: selectedStock.prefix,
                        isSplitDetail: true,
                        showsPriceUpdateStatus: false,
                        sharedTechnicalVisibility: $navigation.pageShowsTechnical,
                        sharedTechnicalDate: $navigation.pageTechnicalDate
                    )
                    .id(selectedStock.sId)

                } else {
                    ContentUnavailableView(
                        "選擇股票",
                        systemImage: "chart.line.uptrend.xyaxis",
                        description: Text("從左側股票清單選擇要查看的個股。")
                    )
                }
            }
            .navigationSplitViewStyle(.balanced)
            .onAppear {
                navigation.splitColumnVisibility = .all
                ensureSplitSelection()
            }
            .onChange(of: selectableStocks.map(\.sId)) { _, _ in
                ensureSplitSelection()
            }

            if ui.isChangingSimulation || !ui.simulationStatusMessage.isEmpty {
                SimulationStatusBar(
                    isRecalculating: ui.isChangingSimulation
                        || ui.isMigratingSimulationData,
                    message: ui.simulationStatusMessage
                )
            } else if priceUpdateIsRunning || !priceUpdateStatusMessage.isEmpty {
                PriceUpdateStatusBar(
                    isUpdating: priceUpdateIsRunning,
                    message: priceUpdateStatusMessage,
                        calendarConfirmation: ui.calendarConfirmation,
                        hasIncompleteWork: ui.priceUpdateHasIncompleteWork
                )
            }
        }
    }

    @ToolbarContentBuilder
    private func stockListToolbar(showsSimulationSettings: Bool, showsHistoryCleanup: Bool = true) -> some ToolbarContent {
        if isSelecting {
            ToolbarItem(placement: .topBarLeading) {
                Button("取消") {
                    finishSelecting()
                }
            }

            ToolbarItemGroup(placement: .topBarTrailing) {
                Button(selectedStocks.count == selectableStocks.count ? "全不選" : "全選") {
                    if selectedStocks.count == selectableStocks.count {
                        selectedStocks.removeAll()
                    } else {
                        selectedStocks = selectableStocks
                    }
                }

                Button("修改股群") {
                    isShowingGroupEditor = true
                }
                .disabled(selectedStocks.isEmpty)
            }
        } else {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if ui.isReadOnlySnapshot {
                    Label("回測快照", systemImage: "lock")
                        .foregroundStyle(.secondary)

                } else {
                    StockListToolbarActions(
                        ui: ui,
                        stocksEmpty: selectableStocks.isEmpty,
                        onSelect: { isSelecting = true },
                        onUpdate: { ui.startManualPriceUpdate(stocks: selectableStocks) }
                    )

                    if showsHistoryCleanup {
                        Button {
                            isShowingHistoryCleanup = true
                        } label: {
                            Label("清理歷史資料", systemImage: "externaldrive.badge.minus")
                        }
                        .buttonStyle(ExplainedOperationStyle(explanation: .cleanup))
                        .disabled(ui.isTradeOperationLocked)
                    }

                    if showsSimulationSettings {
                        Button {
                            isShowingSimulationSettings = true
                        } label: {
                            Label("模擬設定", systemImage: "wrench")
                        }
                        .buttonStyle(ExplainedOperationStyle(explanation: .groupSettings))
                        .disabled(ui.isTradeOperationLocked)
                    }
                }
            }
        }
    }

    private func ensureSplitSelection() {
        if let selectedStockID = navigation.selectedStockID,
           selectableStocks.contains(where: { $0.sId == selectedStockID }) {
            synchronizeSingleColumnPath(with: selectedStockID)
            return
        }
        if let stockID = ui.pageStock.flatMap({ pageStock in
            selectableStocks.first(where: { $0.sId == pageStock.sId })?.sId
        }) ?? selectableStocks.first?.sId {
            selectStockForPage(stockID)
        }
    }

    private func selectStockForPage(_ stockID: String) {
#if DEBUG
        if ForegroundPriceResponseFixtureData.isEnabled() {
            NSLog("UI_PRICE_TAP id=%@ uptime=%.6f", stockID, ProcessInfo.processInfo.systemUptime)
        }
#endif
        navigation.selectStock(stockID)
    }

    private func synchronizeSingleColumnPath(with stockID: String) {
        guard navigation.singleColumnPath != [stockID] else { return }
        navigation.singleColumnPath = [stockID]
    }
    private var selectableStocks: [Stock] {
        groupedStocks.flatMap(\.stocks)
    }

    private var groupedStocks: [(group: String, stocks: [Stock])] {
        Dictionary(grouping: stocks.filter { !$0.group.isEmpty }) { stock in
            stock.group
        }
        .map { key, value in
            (
                group: key,
                stocks: value.sorted {
                    if $0.sName == $1.sName {
                        return $0.sId < $1.sId
                    }
                    return $0.sName < $1.sName
                }
            )
        }
        .sorted { $0.group < $1.group }
    }

    private var catalogSearchResults: [Stock] {
        guard !catalogSearchKeywords.isEmpty else { return [] }
        return Array(
            stocks.lazy
                .filter {
                    $0.group.isEmpty
                        && $0.isListed
                        && StockCatalogSearch.matches(
                            code: $0.sId,
                            name: $0.sName,
                            keywords: catalogSearchKeywords
                        )
                }
                .sorted {
                    if $0.sId == $1.sId {
                        return $0.sName < $1.sName
                    }
                    return $0.sId < $1.sId
                }
                .prefix(50)
        )
    }

    private var catalogSearchKeywords: [String] {
        StockCatalogSearch.keywords(from: catalogSearchText)
    }

    private var catalogSearchTextBinding: Binding<String> {
        Binding(
            get: { catalogSearchText },
            set: { newValue in
                if !catalogSearchText.isEmpty,
                   newValue.isEmpty,
                   isCatalogSearchPresented,
                   !isCatalogSearchDismissalRequested {
                    shouldRestoreCatalogSearchAfterClear = true
                }
                catalogSearchText = newValue
            }
        )
    }

    private var hasValidCatalogSelection: Bool {
        isCatalogSearchPresented
            && !selectedStocks.isEmpty
            && selectedStocks.allSatisfy { $0.group.isEmpty && $0.isListed }
    }

    /// The legacy search only showed the "already in a group" hint when one
    /// search token exactly matched a grouped stock's full code or full name.
    /// Partial and multi-token searches remain ordinary no-result searches.
    private var exactGroupedStockMatch: Stock? {
        guard catalogSearchKeywords.count == 1,
              let keyword = catalogSearchKeywords.first else {
            return nil
        }
        return stocks.first {
            !$0.group.isEmpty
                && ($0.sId == keyword || $0.sName == keyword)
        }
    }

    private func isSelected(_ stock: Stock) -> Bool {
        selectedStocks.contains(stock)
    }

    @ViewBuilder
    private func stockRemovalSwipeAction(for stock: Stock) -> some View {
        if !ui.isReadOnlySnapshot
            && !ui.isTradeOperationLocked
            && !isSelecting
            && !isCatalogSearchPresented {
            Button {
                stockPendingRemoval = stock
            } label: {
                Label("移出", systemImage: "folder.badge.minus")
            }
            .tint(.orange)
            .accessibilityLabel("將\(stock.sName)移出股群")
        }
    }

    private func removeStockFromGroup(stockID: String) {
        guard let stock = stocks.first(where: { $0.sId == stockID }) else { return }
        stockPendingRemoval = nil
        guard !ui.isReadOnlySnapshot,
              !ui.isTradeOperationLocked,
              !stock.group.isEmpty else {
            return
        }
        _ = ui.moveStocksToGroup([stock], group: "")
    }

    private func toggleSelection(of stock: Stock) {
        if isSelected(stock) {
            selectedStocks.removeAll { $0 == stock }
        } else {
            selectedStocks.append(stock)
        }
    }

    private func finishSelecting() {
        isShowingGroupEditor = false
        selectedStocks.removeAll()
        isSelecting = false
    }

    private func moveSelectedStocks(to group: String) {
        guard !ui.isReadOnlySnapshot else { return }
        guard !selectedStocks.isEmpty, !group.isEmpty else { return }
        let isAddingCatalogStocks = hasValidCatalogSelection
        let newlyAddedIDs = Set(
            selectedStocks.lazy
                .filter(\.group.isEmpty)
                .map(\.sId)
        )

        guard ui.moveStocksToGroup(
            selectedStocks,
            group: group,
            downloadNewStocks: !isAddingCatalogStocks
        ) else { return }
        isShowingGroupEditor = false

        if isAddingCatalogStocks {
            pendingCatalogDownloadStockIDs.formUnion(newlyAddedIDs)
            catalogSearchText = ""
            selectedStocks.removeAll()
            isSelecting = false
            shouldResumeCatalogSearchAfterGroupEditor = true
        } else {
            finishSelecting()
        }
    }

    private func resumeCatalogSearchAfterGroupEditorIfNeeded() {
        guard shouldResumeCatalogSearchAfterGroupEditor,
              !isCatalogSearchDismissalRequested else {
            shouldResumeCatalogSearchAfterGroupEditor = false
            return
        }
        shouldResumeCatalogSearchAfterGroupEditor = false
        shouldRestoreCatalogSearchAfterClear = false
        isCatalogSearchPresented = true
        requestCatalogSearchFocus()
    }

    private func removeSelectedStocks() {
        guard !ui.isReadOnlySnapshot else { return }
        guard !selectedStocks.isEmpty else { return }
        guard ui.moveStocksToGroup(selectedStocks, group: "") else { return }
        finishSelecting()
    }

    private func finishCatalogSearch() {
        catalogSearchText = ""
        selectedStocks.removeAll()
        isSelecting = false
        schedulePendingCatalogDownloads()
    }

    private func dismissCatalogSearch() {
        isCatalogSearchDismissalRequested = true
        shouldRestoreCatalogSearchAfterClear = false
        catalogSearchRefocusTask?.cancel()
        catalogSearchRefocusTask = nil
        isCatalogSearchFocused = false
        if isCatalogSearchPresented {
            isCatalogSearchPresented = false
        } else {
            // Repeated sheet presentation can leave the searchable UI focused
            // while its isPresented binding is already false. In that state
            // another false assignment produces no onChange callback.
            completeCatalogSearchDismissal()
        }
    }

    private func stopCatalogSearchForTradeOperation() {
        guard isCatalogSearchPresented
                || isCatalogSearchFocused
                || isShowingGroupEditor
                || shouldResumeCatalogSearchAfterGroupEditor else {
            return
        }
        isShowingGroupEditor = false
        isCatalogSearchDismissalRequested = true
        shouldRestoreCatalogSearchAfterClear = false
        catalogSearchRefocusTask?.cancel()
        catalogSearchRefocusTask = nil
        isCatalogSearchFocused = false
        if isCatalogSearchPresented {
            isCatalogSearchPresented = false
        } else {
            completeCatalogSearchDismissal()
        }
    }

    private func requestCatalogSearchFocus() {
        catalogSearchRefocusTask?.cancel()
        catalogSearchRefocusTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled,
                  !isCatalogSearchDismissalRequested,
                  isCatalogSearchPresented else {
                return
            }
            isCatalogSearchFocused = true
            catalogSearchRefocusTask = nil
        }
    }

    private func completeCatalogSearchDismissal() {
        catalogSearchRefocusTask?.cancel()
        catalogSearchRefocusTask = nil
        shouldResumeCatalogSearchAfterGroupEditor = false
        shouldRestoreCatalogSearchAfterClear = false
        isCatalogSearchDismissalRequested = false
        isCatalogSearchFocused = false
        finishCatalogSearch()
        ui.catalogSearchDidEnd()
    }

    private func schedulePendingCatalogDownloads() {
        pendingCatalogDownloadTask?.cancel()
        guard !pendingCatalogDownloadStockIDs.isEmpty else { return }

        pendingCatalogDownloadTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(5))
            } catch {
                return
            }
            guard !isCatalogSearchPresented else { return }

            let stockIDs = pendingCatalogDownloadStockIDs
            pendingCatalogDownloadStockIDs.removeAll()
            pendingCatalogDownloadTask = nil
            let newStocks = selectableStocks.filter { stockIDs.contains($0.sId) }
            guard !newStocks.isEmpty else { return }
            if ui.isTradeOperationLocked {
                pendingCatalogDownloadStockIDs.formUnion(stockIDs)
                schedulePendingCatalogDownloads()
            } else {
                ui.startDailyPriceUpdate(stocks: newStocks)
            }
        }
    }

    @MainActor
    private func startTWSEUpdate(
        ensureFollowUpIfBusy: Bool = false,
        deferWhileSearching: Bool = false
    ) {
        guard !ui.isReadOnlySnapshot else { return }
        ui.startDailyPriceUpdate(
            stocks: selectableStocks,
            ensureFollowUpIfBusy: ensureFollowUpIfBusy,
            deferWhileSearching: deferWhileSearching,
            allowProvisionalCalendar: deferWhileSearching
        )
    }

    @MainActor
    private func handleScenePhase(_ phase: ScenePhase) {
        guard !ui.isReadOnlySnapshot else { return }
        if phase == .background {
            priceUpdateLifecycle.markBackground()
            ui.cancelScheduledOfficialCloseUpdate()
        } else if phase == .active {
            ui.updateStockCatalogIfNeeded()
            startPriceUpdateWhenReady()
        }
    }

    @MainActor
    private func startPriceUpdateWhenReady() {
        let action = priceUpdateLifecycle.actionWhenReady(
            isSceneActive: scenePhase == .active,
            hasStocks: !selectableStocks.isEmpty
        )
        switch action {
        case .none:
            return
        case .initial:
            startTWSEUpdate(deferWhileSearching: true)
        case .resume:
            startTWSEUpdate(
                ensureFollowUpIfBusy: true,
                deferWhileSearching: true
            )
        }
    }
}

private struct StockCatalogSearchModifier: ViewModifier {
    @Binding var text: String
    @Binding var isPresented: Bool
    let isFocused: FocusState<Bool>.Binding
    let isEnabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content
                .searchable(
                    text: $text,
                    isPresented: $isPresented,
                    placement: .navigationBarDrawer(displayMode: .always),
                    prompt: "以代號或簡稱搜尋上市股票"
                )
                .searchFocused(isFocused)
        } else {
            content
        }
    }
}

private struct StockListToolbarActions: View {
    @ObservedObject var ui: uiObject
    let stocksEmpty: Bool
    let onSelect: () -> Void
    let onUpdate: () -> Void

    var body: some View {
        Group {
            Button("選取", action: onSelect)
                .buttonStyle(ExplainedOperationStyle(explanation: .selection))
                .fixedSize(horizontal: true, vertical: false)
                .disabled(ui.isTradeOperationLocked || stocksEmpty)

            Button("更新股價", action: onUpdate)
                .buttonStyle(ExplainedOperationStyle(explanation: .updateGroup))
                .fixedSize(horizontal: true, vertical: false)
                .disabled(ui.isTradeOperationLocked || stocksEmpty)
        }
    }
}

struct PriceUpdateStatusBar: View {
    let isUpdating: Bool
    let message: String
    var calendarConfirmation: uiObject.CalendarConfirmation = .none
    var hasIncompleteWork: Bool? = nil

    static func indicatesIncompleteResult(_ message: String) -> Bool {
        ["部分", "失敗", "略過", "待重算", "待補", "待計算", "缺席"]
            .contains { message.contains($0) }
    }

    private var showsWarning: Bool {
        calendarConfirmation == .failed || (hasIncompleteWork ?? Self.indicatesIncompleteResult(message))
    }

    var statusSymbol: String {
        calendarConfirmation == .pending ? "clock"
            : (showsWarning ? "exclamationmark.triangle" : "checkmark.circle")
    }

    var body: some View {
        if isUpdating || !message.isEmpty {
            HStack(spacing: 12) {
                if isUpdating {
                    ProgressView()
                        .controlSize(.regular)
                } else {
                    Image(systemName: statusSymbol)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(calendarConfirmation == .pending ? .secondary
                                         : (showsWarning ? Color.orange : Color.green))
                }

                Text(message)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(.regularMaterial)
            .overlay(alignment: .top) {
                Divider()
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(message)
        }
    }
}

struct SimulationStatusBar: View {
    let isRecalculating: Bool
    let message: String

    private var showsFailure: Bool {
        message.contains("失敗")
    }

    var body: some View {
        if isRecalculating || !message.isEmpty {
            HStack(spacing: 12) {
                if isRecalculating {
                    ProgressView()
                        .controlSize(.regular)
                        .tint(.blue)
                } else {
                    Image(systemName: showsFailure ? "exclamationmark.triangle" : "checkmark.circle")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(showsFailure ? .orange : .blue)
                }

                Text(message)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(.regularMaterial)
            .overlay(alignment: .top) {
                Divider()
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(message)
        }
    }
}

private enum SingleColumnStockWidth {
    static let id: CGFloat = 64
    static let name: CGFloat = 100
    static let price: CGFloat = 126
    static let years: CGFloat = 82
    static let days: CGFloat = 82
    static let roi: CGFloat = 92
    static let baseRoi: CGFloat = 92
    static let grade: CGFloat = 42
    static let historyStatus: CGFloat = 32
}

private struct SingleColumnStockMetrics {
    let trendIconSize: CGFloat
    let spacing: CGFloat
    let id: CGFloat
    let name: CGFloat
    let price: CGFloat
    let years: CGFloat
    let days: CGFloat
    let roi: CGFloat
    let baseRoi: CGFloat
    let grade: CGFloat
    let historyStatus: CGFloat

    static let regular = SingleColumnStockMetrics(
        trendIconSize: 12,
        spacing: 12,
        id: SingleColumnStockWidth.id,
        name: SingleColumnStockWidth.name,
        price: SingleColumnStockWidth.price,
        years: SingleColumnStockWidth.years,
        days: SingleColumnStockWidth.days,
        roi: SingleColumnStockWidth.roi,
        baseRoi: SingleColumnStockWidth.baseRoi,
        grade: SingleColumnStockWidth.grade,
        historyStatus: SingleColumnStockWidth.historyStatus
    )

    static let compact = SingleColumnStockMetrics(
        trendIconSize: 11,
        spacing: 8,
        id: 44,
        name: 72,
        price: 106,
        years: 46,
        days: 46,
        roi: 56,
        baseRoi: 56,
        grade: 36,
        historyStatus: 20
    )

    // Single-column measurements only; sidebar and Trade own their geometry.
    // ViewThatFits measures frames, so fixed widths must grow with Dynamic Type
    // before choosing the compact or stacked arrangement.
    func scaled(by scale: CGFloat) -> Self {
        Self(trendIconSize: trendIconSize,
             spacing: scale > 1.05 ? 4 : spacing,
             id: id * scale, name: name * scale, price: price * scale,
             years: years * scale, days: days * scale, roi: roi * scale,
             baseRoi: baseRoi * scale, grade: grade * scale,
             historyStatus: historyStatus * scale)
    }

}

private struct StockRow: View {
    @EnvironmentObject private var ui: uiObject
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.modelContext) private var modelContext
    let stock: Stock

    // Layout metrics follow the actual body-font ratio. Scaling a one-point
    // spacing metric uses a different curve and can force premature wrapping.
    private var textScale: CGFloat {
        let category: UIContentSizeCategory
        switch dynamicTypeSize {
        case .xSmall: category = .extraSmall
        case .small: category = .small
        case .medium: category = .medium
        case .large: category = .large
        case .xLarge: category = .extraLarge
        case .xxLarge: category = .extraExtraLarge
        case .xxxLarge: category = .extraExtraExtraLarge
        case .accessibility1: category = .accessibilityMedium
        case .accessibility2: category = .accessibilityLarge
        case .accessibility3: category = .accessibilityExtraLarge
        case .accessibility4: category = .accessibilityExtraExtraLarge
        case .accessibility5: category = .accessibilityExtraExtraExtraLarge
        @unknown default: category = .large
        }
        let preferred = UIFont.preferredFont(forTextStyle: .body,
            compatibleWith: UITraitCollection(preferredContentSizeCategory: category))
        let standard = UIFont.preferredFont(forTextStyle: .body,
            compatibleWith: UITraitCollection(preferredContentSizeCategory: .large))
        return preferred.pointSize / standard.pointSize
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(metrics: SingleColumnStockMetrics.regular.scaled(by: textScale))
            row(metrics: SingleColumnStockMetrics.compact.scaled(by: textScale))
            stackedRow(metrics: SingleColumnStockMetrics.compact.scaled(by: textScale))
        }
        .font(.body)
        .lineLimit(1)
        .minimumScaleFactor(0.75)
    }

    private func row(metrics: SingleColumnStockMetrics) -> some View {
        HStack(spacing: metrics.spacing) {
            identity(metrics: metrics)
            prices(metrics: metrics)
            performance(metrics: metrics)
        }
    }

    private func stackedRow(metrics: SingleColumnStockMetrics) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: metrics.spacing) {
                identity(metrics: metrics)
                prices(metrics: metrics)
            }
            HStack(spacing: metrics.spacing) {
                performance(metrics: metrics)
            }
        }
    }

    @ViewBuilder
    private func identity(metrics: SingleColumnStockMetrics) -> some View {
        Text(stock.sId)
            .monospacedDigit()
            .frame(width: metrics.id, alignment: .leading)
        Text(stock.sName)
            .frame(width: metrics.name, alignment: .leading)
    }

    @ViewBuilder
    private func prices(metrics: SingleColumnStockMetrics) -> some View {
        if let trade = ui.latestVisibleTrade(for: stock) {
            let marketDay = ui.presentationMarketDay(for: trade)
            PriceBadge(
                trade: trade,
                marketDay: marketDay,
                width: metrics.price,
                trendIconSize: metrics.trendIconSize
            )

            HistoryBackfillStatusSlot(
                isPending: stock.needsTWSEHistoryBackfill(in: modelContext),
                width: metrics.historyStatus
            )

        } else {
            Text("無資料")
                .foregroundStyle(.secondary)
                .frame(width: metrics.price, alignment: .leading)

            HistoryBackfillStatusSlot(
                isPending: stock.needsTWSEHistoryBackfill(in: modelContext),
                width: metrics.historyStatus
            )

        }
    }

    @ViewBuilder
    private func performance(metrics: SingleColumnStockMetrics) -> some View {
        if ui.hasPendingDisplayedResults(for: stock) {
            Text("模擬待算").foregroundStyle(.secondary)
                .accessibilityIdentifier("stock-results-pending")
        } else {
            if let trade = ui.latestVisibleTrade(for: stock) {
                metric(String(format: "%.1f年", ui.presentationStock(stock).years), width: metrics.years)
                metric(
                    trade.days > 0 ? String(format: "%.0f天", trade.days) : "—",
                    width: metrics.days,
                    emphasized: ui.presentationStock(stock).hasReversedTrade,
                    accessibilityHint: ui.presentationStock(stock).hasReversedTrade ? "包含反轉買賣" : nil
                )
                metric(
                    trade.days > 0 ? String(format: "%.1f%%", trade.roi) : "—",
                    width: metrics.roi,
                    emphasized: ui.presentationStock(stock).hasManualInvestAdjustment,
                    accessibilityHint: ui.presentationStock(stock).hasManualInvestAdjustment ? "包含手動加碼" : nil
                )
                metric(trade.days > 0 ? String(format: "%.1f%%", trade.baseRoi) : "—", width: metrics.baseRoi, secondary: true)

                GradeTrendIcons(trade: trade)
                    .frame(width: metrics.grade, alignment: .center)
            } else {
                Color.clear.frame(width: metrics.years + metrics.days + metrics.roi
                    + metrics.baseRoi + metrics.grade + metrics.spacing * 4)
            }
        }
    }

    private func metric(
        _ text: String,
        width: CGFloat,
        secondary: Bool = false,
        emphasized: Bool = false,
        accessibilityHint: String? = nil
    ) -> some View {
        Text(text)
            .monospacedDigit()
            .foregroundStyle(
                emphasized
                    ? AnyShapeStyle(.orange)
                    : secondary ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary)
            )
            .frame(width: width, alignment: .trailing)
            .accessibilityHint(accessibilityHint ?? "")
    }
}

private struct SelectableStockRow: View {
    let stock: Stock
    let isSelected: Bool

    let onSelect: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .explainedAction(.selection, action: onSelect)
                .accessibilityLabel(isSelected ? "取消選取股票" : "選取股票")

            StockRow(stock: stock)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .accessibilityElement(children: .contain)
    }
}

private struct CatalogSearchStockRow: View {
    let stock: Stock
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))

            Text(stock.sId)
                .monospacedDigit()
                .foregroundStyle(.secondary)

            Text(stock.sName)
                .foregroundStyle(.primary)

            Spacer()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(stock.sId) \(stock.sName)")
        .accessibilityValue(isSelected ? "已選取" : "未選取")
    }
}

private struct SidebarStockRow: View {
    @EnvironmentObject private var ui: uiObject
    @ScaledMetric(relativeTo: .callout) private var compactPriceWidth: CGFloat = 84
    @Environment(\.modelContext) private var modelContext
    let stock: Stock
    let usesCompactLayout: Bool

    var body: some View {
        let hidesTrendIcons = SummaryIconLayoutPolicy.hidesSidebarTrendIcons(
            usesCompactLandscape: usesCompactLayout
        )
        HStack(spacing: usesCompactLayout ? 5 : 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(stock.sName)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .allowsTightening(true)
                Text(stock.sId)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .frame(width: usesCompactLayout ? 70 : nil, alignment: .leading)
            .layoutPriority(2)

            if !usesCompactLayout {
                Spacer(minLength: 8)
            }

            if let trade = ui.latestVisibleTrade(for: stock) {
                let marketDay = ui.presentationMarketDay(for: trade)
                PriceBadge(
                    trade: trade,
                    marketDay: marketDay,
                    width: hidesTrendIcons ? compactPriceWidth : 110,
                    height: usesCompactLayout ? 28 : 30,
                    cornerRadius: 15,
                    symbolWidth: usesCompactLayout ? 7 : 10,
                    limitSymbolPointSize: usesCompactLayout ? 7 : nil,
                    trendIconSize: usesCompactLayout ? 9 : 11,
                    showsPricePath: !hidesTrendIcons
                )
                    .font(.callout.weight(.medium))

                if usesCompactLayout {
                    HStack(spacing: 2) {
                        HistoryBackfillStatusSlot(
                            isPending: stock.needsTWSEHistoryBackfill(in: modelContext),
                            width: 12,
                            font: .caption
                        )

                        if ui.hasPendingDisplayedResults(for: stock) {
                            Text("待算").font(.caption2).foregroundStyle(.secondary)
                                .accessibilityLabel("模擬待算")
                        } else {
                            trade.gradeIcon().frame(width: 15)
                        }
                    }
                    .frame(width: 29, alignment: .trailing)
                } else {
                    HistoryBackfillStatusSlot(
                        isPending: stock.needsTWSEHistoryBackfill(in: modelContext),
                        width: 24,
                        font: .body
                    )

                    if ui.hasPendingDisplayedResults(for: stock) {
                        Text("待算").font(.caption).foregroundStyle(.secondary)
                            .frame(width: 42).accessibilityLabel("模擬待算")
                    } else {
                        GradeTrendIcons(trade: trade).frame(width: 42)
                    }
                }
            } else {
                Text("無資料")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if usesCompactLayout {
                    HStack(spacing: 2) {
                        HistoryBackfillStatusSlot(
                            isPending: stock.needsTWSEHistoryBackfill(in: modelContext),
                            width: 12,
                            font: .caption
                        )

                        Color.clear
                            .frame(width: 15)
                    }
                    .frame(width: 29, alignment: .trailing)
                } else {
                    HistoryBackfillStatusSlot(
                        isPending: stock.needsTWSEHistoryBackfill(in: modelContext),
                        width: 24,
                        font: .body
                    )

                    Color.clear
                        .frame(width: 42)
                }
            }
        }
        .lineLimit(1)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(stock.sId) \(stock.sName)")
    }
}

private struct SidebarSelectableStockRow: View {
    let stock: Stock
    let isSelected: Bool
    let usesCompactLayout: Bool

    let onSelect: () -> Void

    var body: some View {
        HStack(spacing: usesCompactLayout ? 6 : 10) {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .explainedAction(.selection, action: onSelect)
                .accessibilityLabel(isSelected ? "取消選取股票" : "選取股票")

            SidebarStockRow(
                stock: stock,
                usesCompactLayout: usesCompactLayout
            )
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .accessibilityElement(children: .contain)
    }
}

private enum PriceValueTrailingAlignment: AlignmentID {
    static func defaultValue(in context: ViewDimensions) -> CGFloat { context[.trailing] }
}

extension HorizontalAlignment {
    static let priceValueTrailing = HorizontalAlignment(PriceValueTrailingAlignment.self)
}

struct PriceBadge: View {
    @EnvironmentObject private var ui: uiObject
    let trade: Trade
    let marketDay: MarketDay?
    let width: CGFloat
    let height: CGFloat?
    let cornerRadius: CGFloat
    let symbolWidth: CGFloat
    let limitSymbolPointSize: CGFloat?
    let trendIconSize: CGFloat
    let showsPricePath: Bool
    let showsExplanation: Bool

    init(
        trade: Trade,
        marketDay: MarketDay?,
        width: CGFloat,
        height: CGFloat? = 30,
        cornerRadius: CGFloat = 15,
        symbolWidth: CGFloat = 12,
        limitSymbolPointSize: CGFloat? = nil,
        trendIconSize: CGFloat = 12,
        showsPricePath: Bool = true,
        showsExplanation: Bool = false
    ) {
        self.trade = trade
        self.marketDay = marketDay
        self.width = width
        self.height = height
        self.cornerRadius = cornerRadius
        self.symbolWidth = symbolWidth
        self.limitSymbolPointSize = limitSymbolPointSize
        self.trendIconSize = trendIconSize
        self.showsPricePath = showsPricePath
        self.showsExplanation = showsExplanation
    }

    private var technicalValuesAreCurrent: Bool { !ui.isTradeTechnicalResultPending(trade) }
    private var simulationValuesAreCurrent: Bool { !ui.isTradeResultPending(trade) }
    private var currentMarketDay: MarketDay? { marketDay.flatMap { $0.hasCurrentTechnicalValues ? $0 : nil } }

    private var limitSymbol: (name: String, label: String)? {
        guard technicalValuesAreCurrent else { return nil }
        if trade.tLowDiff == 10 && trade.priceClose == trade.priceLow {
            return ("arrow.down.to.line", "跌停")
        }
        if trade.tHighDiff == 10 && trade.priceClose == trade.priceHigh {
            return ("arrow.up.to.line", "漲停")
        }
        return nil
    }

    private func hasFilledBackground(asOf now: Date) -> Bool {
        guard simulationValuesAreCurrent, IntradayScenarioPolicy.permits(trade, asOf: now), let action = trade.stock.p10Action,
              !action.isEmpty,
              let actionDate = trade.stock.p10Date else {
            return false
        }
        return actionDate == trade.date
    }

    private var usesCompactSymbols: Bool {
        limitSymbolPointSize != nil
    }

    private var marketIconSpacing: CGFloat {
        showsPricePath ? 2 : 0
    }

    private var badgeWidth: CGFloat {
        max(width - (showsPricePath ? trendIconSize + marketIconSpacing : 0), 0)
    }

    @ViewBuilder
    private func limitImage(systemName: String, label: String) -> some View {
        if let limitSymbolPointSize {
            Image(systemName: systemName)
                .font(.system(size: limitSymbolPointSize, weight: .semibold))
                .accessibilityLabel(label)

        } else {
            Image(systemName: systemName)
                .accessibilityLabel(label)

        }
    }

    @ViewBuilder
    var body: some View {
        // Only the current scenario row needs a clock; historical rows do not.
        if trade.stock.p10Date == trade.date && twDateTime.isDateInToday(trade.dateTime) {
            TimelineView(.periodic(from: twDateTime.startOfDay(twDateTime.now()), by: 60)) { clock in
                badge(asOf: clock.date)
            }
        } else {
            badge(asOf: twDateTime.now())
        }
    }

    private func badge(asOf now: Date) -> some View {
        HStack(spacing: marketIconSpacing) {
            HStack(spacing: usesCompactSymbols ? 1 : 2) {
                Text(String(format: "%.2f", trade.priceClose))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
                    .layoutPriority(1)
                    .alignmentGuide(.priceValueTrailing) { $0[.trailing] }

                Group {
                    if let limitSymbol {
                        limitImage(systemName: limitSymbol.name, label: limitSymbol.label)
                    } else {
                        Color.clear
                            .accessibilityHidden(true)
                    }
                }
                .frame(width: symbolWidth, alignment: .trailing)

                if showsPricePath {
                    PricePathTrendIcon(
                        phase: technicalValuesAreCurrent ? trade.pricePathPhase : .unavailable,
                        gray: trade.isBeforeSimulationStart,
                        explanation: showsExplanation ? trade.pricePathExplanation : nil,
                        size: trendIconSize,
                        showsContrastBackground: hasFilledBackground(asOf: now)
                    )
                }
            }
            .padding(.horizontal, 2)
            // Anchor the fixed icon slots and the price's decimal edge together;
            // centering this group shifts both when the digit count changes.
            .frame(width: badgeWidth, height: height, alignment: .trailing)
            .foregroundStyle(simulationValuesAreCurrent ? trade.color(.price, asOf: now) : trade.color(.time))
            .background {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(simulationValuesAreCurrent ? trade.color(.ruleB, asOf: now) : .clear)
            }
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .stroke(simulationValuesAreCurrent ? trade.color(.ruleR, asOf: now) : .clear, lineWidth: 1)
            }

            if showsPricePath {
                Group {
                    if let marketDay = currentMarketDay {
                        PricePathTrendIcon(
                            phase: marketDay.pricePathPhase,
                            gray: trade.isBeforeSimulationStart,
                            explanation: showsExplanation ? .market(marketDay, relativeTo: trade.dateTime) : nil,
                            size: trendIconSize
                        )
                    } else {
                        Color.clear
                            .frame(width: trendIconSize, height: trendIconSize)
                    }
                }
            }
        }
        .frame(width: width, height: height, alignment: .center)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("成交價")
        .accessibilityValue(
            [
                String(format: "%.2f", trade.priceClose),
                limitSymbol?.label,
                showsPricePath && technicalValuesAreCurrent ? "價格趨勢\(trade.pricePathPhase.displayName)" : nil,
                showsPricePath
                    ? currentMarketDay.map {
                        "同日加權指數\(String(format: "%.2f", $0.indexClose))，"
                        + "價格趨勢\($0.pricePathPhase.displayName)"
                    }
                    : nil
            ]
                .compactMap { $0 }
                .joined(separator: "，")
        )
    }
}

struct HistoryBackfillStatusSlot: View {
    let isPending: Bool
    let width: CGFloat
    var font: Font = .body

    var body: some View {
        Group {
            if isPending {
                Image(systemName: "clock.arrow.circlepath")
                    .font(font.weight(.semibold))
                    .foregroundStyle(.orange)
                    .help("歷史價格尚未補齊")
                    .accessibilityLabel("歷史價格尚未補齊")

            } else {
                Image(systemName: "clock.arrow.circlepath")
                    .font(font.weight(.semibold))
                    .hidden()
                    .accessibilityHidden(true)
            }
        }
        .frame(width: width, alignment: .center)
    }
}

private struct GroupCompositionSheet: View {
    @Environment(\.dismiss) private var dismiss

    let stocks: [Stock]
    let groups: [String]
    let suggestedGroupName: String
    let onMove: (String) -> Void
    let onRemove: () -> Void

    @State private var newGroupName = ""
    @State private var isShowingRemoveConfirmation = false

    var body: some View {
        NavigationStack {
            Form {
                Section("已選取") {
                    Text(stockSummary)
                }

                Section("移動到既有股群") {
                    ForEach(groups, id: \.self) { group in
                        Button {
                            onMove(group)
                        } label: {
                            HStack {
                                Text(group)
                                Spacer()
                                if allStocksAreIn(group) {
                                    Text("目前所在")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                } else {
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .disabled(allStocksAreIn(group))
                    }
                }

                Section("建立新股群") {
                    TextField(suggestedGroupName, text: $newGroupName)

                    Button("建立並移入") {
                        onMove(newGroupName.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                    .disabled(newGroupName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if stocks.contains(where: { !$0.group.isEmpty }) {
                    Section {
                        Button("從股群移除", role: .destructive) {
                            isShowingRemoveConfirmation = true
                        }
                    } footer: {
                        Text("停止更新與計算、清除舊人工操作；歷史價格保留，重新加入時完整重算。")
                    }
                }
            }
            .navigationTitle(
                stocks.allSatisfy(\.group.isEmpty) ? "加入股群" : "修改股群組成"
            )
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                }
            }
            .alert("從股群移除？", isPresented: $isShowingRemoveConfirmation) {
                Button("取消", role: .cancel) {}
                Button("移除", role: .destructive) {
                    onRemove()
                }
            } message: {
                Text("將移除 \(stocks.count) 檔股票。歷史價格保留，舊人工操作清除。")
            }
            .onAppear {
                if newGroupName.isEmpty {
                    newGroupName = suggestedGroupName
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private var stockSummary: String {
        stocks.map { "\($0.sId) \($0.sName)" }.joined(separator: "、")
    }

    private func allStocksAreIn(_ group: String) -> Bool {
        !stocks.isEmpty && stocks.allSatisfy { $0.group == group }
    }
}

/*
struct viewList: View {
    @Environment(\.horizontalSizeClass) var hClass
    @Environment(\.modelContext) private var context
    @StateObject private var ui: uiObject

    @State var isChoosing = false           //進入了選取模式
    @State var isSearching:Bool = false     //進入了搜尋模式
    @State var checkedStocks: [Stock] = []  //已選取的股票們
    @State var editText:String = ""         //輸入的搜尋文字
    @State var stock0:Stock?                //預設已選取的股

    init() {
        // Always create a fallback in-memory ModelContext for initialization.
        // This avoids using Environment values in init and keeps previews/builds stable.
        let container: ModelContainer
        do {
            let schema = Schema([Stock.self, Trade.self])
            container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        } catch {
            container = try! ModelContainer(for: Schema([]), configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        }
        let ctx = ModelContext(container)
        _ui = StateObject(wrappedValue: uiObject(modelContext: ctx))
    }

    func sectionHeader(_ stocks:[Stock]) -> some View {
        HStack {
            if isChoosing {
                groupCheckbox(stocks: stocks, checkedStocks: self.$checkedStocks)
            }
            Text((stocks[0].group == "" ? "<搜尋結果>" : "[\(stocks[0].group)]"))
                .font(.headline)
        }
    }
    
    func sectionFooter(_ stocks:[Stock]) -> some View {
        Text(ui.stocksSummary(stocks))
    }

    @ViewBuilder
    private func buildRow(g: GeometryProxy, stock: Stock) -> some View {
        let rowContent = {
            stockCell(
                hClass: _hClass,
                isChoosing: self.$isChoosing,
                isSearching: self.$isSearching,
                checkedStocks: self.$checkedStocks,
                prefix: "",
                geometry: g,
                stock: stock
            )
        }

        if stock.group != "" && !isChoosing && !isSearching {
            // Use modern NavigationLink(destination:label:) to navigate on tap
            NavigationLink(destination: {
                viewPage(stock: stock, prefix: stock.prefix)
            }) {
                rowContent()
            }
        } else {
            // When choosing or searching, just show the row without navigation
            HStack {
                rowContent()
            }
        }
    }

    @ViewBuilder
    private func buildSection(g: GeometryProxy, stocks: [Stock]) -> some View {
        Section(header: sectionHeader(stocks), footer: sectionFooter(stocks)) {
            ForEach(stocks, id: \.self) { (stock: Stock) in
                buildRow(g: g, stock: stock)
            }
            .onDelete { indexSet in
                let s = indexSet.map { stocks[$0] }
                self.ui.moveStocksToGroup(s)
            }
        }
        .deleteDisabled(isSearching || isChoosing || ui.isTradeOperationLocked)
        .onAppear {
            if ui.doubleColumn {
                if let pageStock = ui.pageStock {
                    self.stock0 = pageStock
                } else if let first = ui.groupStocks.first?.first {
                    self.stock0 = first
                }
            }
        }
    }

    @ViewBuilder
    private func buildList(geometry: GeometryProxy) -> some View {
        ScrollViewReader { sv in
            GeometryReader { g in
                List {
                    ForEach(ui.groupStocks, id: \.self) { (stocks: [Stock]) in
                        buildSection(g: g, stocks: stocks)
                    }
                }
                .listStyle(GroupedListStyle())
                .onChange(of: isSearching) { _, _ in
                    if ui.groupStocks.count > 0 {
                        sv.scrollTo(ui.groupStocks[0])
                    }
                }
            }
        }
    }

    var body: some View {
        GeometryReader { geometry in
            NavigationStack {
                VStack(alignment: .leading) {
                    Spacer()
                    SearchBar(editText: self.$editText, isSearching: self.$isSearching)
                        .disabled(self.isChoosing || ui.isTradeOperationLocked)
                    Spacer()
                    buildList(geometry: geometry)
                }
                .navigationTitle("")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItemGroup(placement: .topBarLeading) {
                        HStack {
                            chooseCommand(isChoosing: self.$isChoosing, isSearching: self.$isSearching, checkedStocks: self.$checkedStocks, searchText: self.$editText, geometry: geometry)
                            listTools(isChoosing: self.$isChoosing, isSearching: self.$isSearching, checkedStocks: self.$checkedStocks, searchText: self.$editText)
                        }
                    }
                }
            }
            .environmentObject(ui)
        }
    }
}
 */

struct groupCheckbox: View {
    @State var isChecked:Bool = false
    @State var stocks : [Stock]
    @Binding var checkedStocks:[Stock]
    
    
    private func checkGroup() {
        self.isChecked = !self.isChecked
        if self.isChecked {
            self.checkedStocks += stocks
        } else {
            self.checkedStocks = self.checkedStocks.filter{!stocks.contains($0)}
        }
    }

    var body: some View {
        Group {
            Button(action: checkGroup) {
                Image(systemName: isChecked ? "checkmark.square" : "square")
            }
        }
    }
}


struct stockCell : View {
    @Environment(\.horizontalSizeClass) var hClass
    @EnvironmentObject var ui: uiObject
    @Environment(\.modelContext) private var context
    @Binding var isChoosing:Bool
    @Binding var isSearching:Bool
    @Binding var checkedStocks:[Stock]
    @State   var prefix:String = ""
    @State   var geometry:GeometryProxy
    let stock: Stock

    private func checkStock() {
        if self.checkedStocks.contains(self.stock) {
            self.checkedStocks.removeAll(where: {$0 == stock})
        } else {
            self.checkedStocks.append(stock)
        }
    }
    
    private func cgWidth(_ CG:[CGFloat]) -> CGFloat {
        let base = ui.doubleColumn ? CG[0] : ui.widthCG(hClass, CG: CG)
        let w = base * geometry.size.width / 100
        return min(w, 90)
    }

    
    var body: some View {
        let showCheckbox = isChoosing || (isSearching && stock.group == "")
        let idWidth: CGFloat = (isSearching && stock.group == "") ? 100 : cgWidth([20,10])
        let nameWidth: CGFloat = (isSearching && stock.group == "") ? 100 : cgWidth([30,12])
        let isGray = (ui.isTradeOperationLocked && !ui.hasRetainedPresentation(for: stock)) || ((isChoosing || isSearching) && !self.checkedStocks.contains(self.stock))
        let finalColor: Color = self.checkedStocks.contains(stock) ? .orange : ((isSearching && stock.group != "") ? .gray : .primary)
        let font: Font = (ui.widthClass(hClass) == .compact) ? .callout : .body

        return HStack {
            if showCheckbox {
                Button(action: checkStock) {
                    Image(systemName: self.checkedStocks.contains(self.stock) ? "checkmark.square" : "square")
                }
            }
            Group {
                Text(stock.sId)
                    .frame(width: idWidth, alignment: .leading)
                    .lineLimit(stock.sId.count > 4 ? 2 : 1)
                Text(stock.sName)
                    .frame(width: nameWidth, alignment: .leading)
                    .lineLimit(stock.sName.count > 4 ? 2 : 1)
            }
            .foregroundColor(isGray ? .gray : .primary)
            if stock.group != "", let trade = ui.latestVisibleTrade(for: stock) {
                let pending = ui.hasPendingDisplayedResults(for: stock)
                let priceColor = trade.color(pending ? .time : .price, gray: (isChoosing || isSearching))
                let ruleBColor: Color = pending ? .clear : trade.color(.ruleB, gray: (isChoosing || isSearching))
                let ruleRColor: Color = pending ? .clear : trade.color(.ruleR, gray: isSearching)
                Group {
                    HStack (spacing: 2) {
                        Text(" ")
                        Text(String(format: "%.2f", trade.priceClose))
                        if !ui.isTradeTechnicalResultPending(trade) && trade.tLowDiff == 10 && trade.priceClose == trade.priceLow {
                            Image(systemName: "arrow.down.to.line")
                        } else if !ui.isTradeTechnicalResultPending(trade) && trade.tHighDiff == 10 && trade.priceClose == trade.priceHigh {
                            Image(systemName: "arrow.up.to.line")
                        } else {
                            Text("  ")
                        }
                    }
                    .frame(width: cgWidth([30,12]), alignment: .center)
                    .foregroundColor(priceColor)
                    .background(RoundedRectangle(cornerRadius: 20).fill(ruleBColor))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20)
                            .stroke(ruleRColor, lineWidth: 1)
                    )
                    if !pending && ui.widthClass(hClass) > .compact && !ui.doubleColumn {
                        Text(trade.simQty.action)
                            .frame(width: cgWidth([6]), alignment: .trailing)
                            .foregroundColor(trade.color(.qty, gray: (isSearching)))
                        Text(trade.simQty.qty > 0 ? String(format: "%.f", trade.simQty.qty) : "")
                            .frame(width: cgWidth([6.5]), alignment: .center)
                            .foregroundColor(trade.color(.qty, gray: (isSearching)))
                        Text(String(format: "%.1f年", ui.presentationStock(stock).years))
                            .frame(width: cgWidth([7.5]), alignment: .trailing)
                        Text(trade.days > 0 ? String(format: "%.f天", trade.days) : "")
                            .foregroundColor(isSearching ? .gray : (ui.presentationStock(stock).hasReversedTrade ? .orange : .primary))
                            .frame(width: cgWidth([7.5]), alignment: .trailing)
                            .accessibilityHint(ui.presentationStock(stock).hasReversedTrade ? "包含反轉買賣" : "")
                        Text(trade.days > 0 ? (trade.rollAmtRoi/ui.presentationStock(stock).years < 10 ? " " : "") + String(format: "%.1f%%", trade.rollAmtRoi/ui.presentationStock(stock).years) : "")
                            .foregroundColor(isSearching ? .gray : (ui.presentationStock(stock).hasManualInvestAdjustment ? .orange : .primary))
                            .frame(width: cgWidth([8.5]), alignment: .trailing)
                            .accessibilityHint(ui.presentationStock(stock).hasManualInvestAdjustment ? "包含手動加碼" : "")
                        Text(trade.days > 0 ? (trade.baseRoi > 0 ? (trade.baseRoi < 10 ? " " : "") + String(format: "%.1f%%", trade.baseRoi) : "") : "")
                            .foregroundColor(.gray)
                            .frame(width: cgWidth([7]), alignment: .trailing)
                    }
                    if pending {
                        Text("模擬待算").foregroundStyle(.secondary)
                    } else {
                        GradeTrendIcons(trade: trade, gray: isSearching)
                            .frame(width: cgWidth([7,5]), alignment: .center)
                    }
                }
                .foregroundColor(isSearching ? .gray : .primary)
            } else {
                EmptyView()
            }
        }
        .font(font)
        .lineLimit(1)
        .minimumScaleFactor(0.3)
        .foregroundColor(finalColor)
    }
}









































struct listTools:View {
    @Environment(\.horizontalSizeClass) var hClass
    @EnvironmentObject var ui: uiObject
    @Binding var isChoosing:Bool            //進入了選取模式
    @Binding var isSearching:Bool           //進入了搜尋模式
    @Binding var checkedStocks: [Stock]     //已選取的股票們
    @Binding var searchText:String          //輸入的搜尋文字
    @State var showLog:Bool = false         //顯示log
    @State var showSetting:Bool = false
    @State var showInformation:Bool = false

    private func openUrl(_ url:String) {
        if let URL = URL(string: url) {
            if UIApplication.shared.canOpenURL(URL) {
                UIApplication.shared.open(URL, options:[:], completionHandler: nil)
            }
        }
    }

    var body: some View {
        HStack {
            Spacer()
            if isChoosing {
                Button("取消" + (ui.widthClass(hClass) > .compact ? "選取模式" : "")) {
                    self.isChoosing = false
                    self.checkedStocks = []
                }
            } else if self.ui.searchGotResults {
                Button("放棄" + (ui.widthClass(hClass) > .compact ? "搜尋結果" : "")) {
                    self.searchText = ""
                    self.ui.searchText = nil
                    self.isSearching = false
                    self.isChoosing = false
                    self.checkedStocks = []
                }
            } else if self.isSearching || self.ui.isTradeOperationLocked {
                EmptyView()
            } else if true { //!ui.doubleColumn {
                Group {
                    /*
                    if !ui.doubleColumn {
                        Button(action: {self.showLog = true}) {
                            Image(systemName: "doc.text")
                        }
                        .padding(.trailing, 4)
                        .sheet(isPresented: $showLog) {
                            sheetLog(showLog: self.$showLog)
                        }
                        Spacer()
                    }
                    */
                    Button(action: {self.showSetting = true}) {
                        Image(systemName: "wrench")
                    }
                    .sheet(isPresented: $showSetting, onDismiss: ui.simulationSettingsDidDismiss) {
                        sheetListSetting(
                            showSetting: self.$showSetting,
                            dateStart: defaults.start,
                            moneyBase: defaults.money,
                            autoInvest: defaults.invest,
                            groups: ui.groups
                        )
                        .onAppear { ui.simulationSettingsWillPresent() }
                    }
                    .environmentObject(ui)
                    Spacer()
                    if !ui.doubleColumn {
                        Button(action: {self.showInformation = true}) {
                            Image(systemName: "questionmark.circle")
                        }
                        .actionSheet(isPresented: $showInformation) {
                            ActionSheet(title: Text("參考訊息"), message: Text(ui.referenceVersion),
                                        buttons: [
                                            .default(Text("小確幸網站")) {
                                                self.openUrl("https://peiyu66.github.io/simStock21/")
                                            },
                                            .cancel(Text("關閉"))
                                        ])
                        }
                    }
                }
            }
        }   //HStack
        .lineLimit(1)
//        .frame(alignment: .trailing)
        .minimumScaleFactor(0.5)
        .padding(.leading,16)
        .padding(.trailing,16)
    }   //body
}

/*
// RETIRED: Toolbar command for the commented legacy viewList. The current
// viewList owns its selection and search controls directly.
struct chooseCommand:View {
    @Environment(\.horizontalSizeClass) var hClass
    @EnvironmentObject var ui: uiObject
    @Binding var isChoosing:Bool            //進入了選取模式
    @Binding var isSearching:Bool           //進入了搜尋模式
    @Binding var checkedStocks: [Stock]     //已選取的股票們
    @Binding var searchText:String          //輸入的搜尋文字
    @State var showFilter:Bool = false      //顯示pickerGroups
    @State var geometry:GeometryProxy

    var body: some View {
            HStack {
                if !ui.doubleColumn && geometry.size.width >= 375 {
                    Image(systemName: ui.classIcon[ui.widthClass(hClass).rawValue])
                        .foregroundColor(isSearching || isChoosing ? Color(.darkGray) : .gray)
                        .rotation3DEffect(.degrees(ui.rotated.d), axis: (x: ui.rotated.x, y: ui.rotated.y, z: 0))
                }
                if self.isChoosing || self.ui.searchGotResults {
                    Text(ui.widthClass(hClass) > .widePhone ? "請勾選" : "勾選")
                        .foregroundColor(Color(.darkGray))
                    Image(systemName: "chevron.right")
                        .foregroundColor(.gray)
                        .padding(0)
                    if self.checkedStocks.count > 0 {
                        stockActionMenu(isChoosing: self.$isChoosing, isSearching: self.$isSearching, checkedStocks: self.$checkedStocks, searchText: self.$searchText)
                    } else {
                        Button("全選") {
                            for stocks in self.ui.groupStocks {
                                if let s = stocks.first, (s.group == "" || !self.ui.searchGotResults) {
                                    for stock in stocks {
                                        self.checkedStocks.append(stock)
                                    }
                                }
                            }
                        }
                    }
                } else if !self.isSearching {
                    if ui.isTradeOperationLocked {
                        if !ui.doubleColumn {
                            runningMsg()
                            .frame(minWidth: 200, alignment: .leading)
                        }
                    } else {
                        Button("選取") {
                            self.isChoosing = true
                            self.searchText = ""
                            self.ui.searchText = nil
                            self.isSearching = false
                        }
                    }
                }
                Divider()
                Spacer()
//                Text("\(String(format:"[%.0f]",geometry.size.width))")
            }   //HStack
//            .frame(alignment: .leading)  //太寬會造成旋轉後位移
            .minimumScaleFactor(0.5)
            .lineLimit(1)
            .padding(.leading,16)
            .padding(.trailing,16)
    }

}
*/

/*
// RETIRED: This action menu belonged to the commented legacy viewList.
// The current list implements selection, group changes, recalculation, and
// removal directly, and intentionally does not expose the former CSV menu.
struct stockActionMenu:View {
    @Environment(\.horizontalSizeClass) var hClass
    @EnvironmentObject var ui: uiObject
    @Environment(\.modelContext) private var context
    @Binding var isChoosing:Bool            //進入了選取模式
    @Binding var isSearching:Bool           //進入了搜尋模式
    @Binding var checkedStocks: [Stock]     //已選取的股票們
    @Binding var searchText:String          //輸入的搜尋文字
    
    @State var shareText:String = ""        //要匯出的文字內容
    @State var showGroupMenu:Bool = false
    @State var showGroupFilter:Bool = false //顯示pickerGroups
    @State var showExport:Bool = false      //顯示匯出選單
    @State var showShare:Bool = false       //分享代號簡稱
    @State var deleteAll:Bool = false
    @State var showDeleteAlert:Bool = false
    @State var showMoveAlert:Bool = false
    @State var showReload:Bool = false

    private func isChoosingOff() {
        self.isSearching = false
        self.isChoosing = false
        self.checkedStocks = []
    }

    private func twseRevise() {
        let br = backgroundRequest(context: context, technical: Technical(modelContext: context))
        br.reviseWithTWSE(self.checkedStocks)
        self.isChoosingOff()
    }

    var body: some View {
        HStack {
            if self.ui.searchGotResults {
                Button("加入" + (ui.widthClass(hClass) > .compact ? "股群" : "")) {
                    self.showGroupFilter = true
                }
                .sheet(isPresented: self.$showGroupFilter) {
                    sheetGroupPicker(checkedStocks: self.$checkedStocks, isChoosing: self.$isChoosing, isSearching: self.$isSearching, isMoving: self.$isChoosing, isPresented: self.$showGroupFilter, searchText: self.$searchText, newGroup: ui.newGroupName)
                    }
                    .environmentObject(ui)
            }
            if isChoosing {
//                if !ui.doubleColumn {
                    Button("股群" + (ui.widthClass(hClass) > .widePhone ? "組成" : "")) {
                        self.showGroupMenu = true
                    }
                    .actionSheet(isPresented: self.$showGroupMenu) {
                            ActionSheet(title: Text("加入或移除股群"), message: Text("組成股群的行動？"), buttons: [
                                .default(Text("自股群移除")) {
                                    self.showMoveAlert = true
                                },
                                .default(Text("+ 遷入他群")) {
                                    self.showGroupFilter = true
                                },
                                .destructive(Text("沒事，不用了。")) {
                                    self.isChoosingOff()
                                }
                            ])
                        }
                    .alert(isPresented: self.$showMoveAlert) {
                            Alert(title: Text("自股群移除"), message: Text("移除後保留歷史價格、清除舊人工操作；重新加入時完整重算。"), primaryButton: .default(Text("移除"), action: {
                                self.ui.moveStocksToGroup(self.checkedStocks)
                                self.isChoosingOff()
                            }), secondaryButton: .default(Text("取消"), action: {self.isChoosingOff()}))
                        }
                    .sheet(isPresented: self.$showGroupFilter) {
                        sheetGroupPicker(checkedStocks: self.$checkedStocks, isChoosing: self.$isChoosing, isSearching: self.$isSearching, isMoving: self.$isChoosing, isPresented: self.$showGroupFilter, searchText: self.$searchText, newGroup: ui.newGroupName)
                        }
                        .environmentObject(ui)
                    Divider()
//                }
                Button((ui.widthClass(hClass) > .widePhone ? "刪除或" : "") + "重算") {
                    self.showReload = true
                }
                .actionSheet(isPresented: self.$showReload) {
                        ActionSheet(title: Text("刪除或重算"), message: Text("內容和範圍？"), buttons: [
                            .default(Text("重算模擬")) {
                                self.ui.reloadNow(self.checkedStocks, action: .simResetAll)
                                self.isChoosingOff()
                            },
                            .default(Text("重算技術數值")) {
                                self.ui.reloadNow(self.checkedStocks, action: .tUpdateAll)
                                self.isChoosingOff()
                            },
                            .default(Text("刪除最後1個月")) {
                                self.deleteAll = false
                                self.showDeleteAlert = true
                            },
                            .default(Text("刪除全部")) {
                                self.deleteAll  = true
                                self.showDeleteAlert = true
                            },
                            .default(Text("[TWSE復驗]")) {
                                twseRevise()
                            },
                            .destructive(Text("沒事，不用了。")) {
                                self.isChoosingOff()
                            }
                        ])
                    }
                .alert(isPresented: self.$showDeleteAlert) {
                    Alert(title: Text("刪除\(deleteAll ? "全部" : "最後1個月")歷史價"), message: Text("刪除歷史價，再重新下載、計算。"), primaryButton: .default(Text("刪除"), action: {
                            self.ui.deleteTrades(self.checkedStocks, oneMonth: !deleteAll)
                            self.isChoosingOff()
                        }), secondaryButton: .default(Text("取消"), action: {self.isChoosingOff()}))
                    }
                if !ui.doubleColumn {
                    Divider()
                    Button("匯出" + (ui.widthClass(hClass) > .widePhone ? "CSV" : "")) {
                        self.showExport = true
                    }
                    .actionSheet(isPresented: self.$showExport) {
                            ActionSheet(title: Text("匯出"), message: Text("文字內容？"), buttons: [
                                .default(Text("代號和名稱")) {
                                    self.shareText = csvData.csvStocksIdName(self.checkedStocks)
                                    self.showShare = true
                                },
                                .default(Text("逐月已實現" + (ui.widthClass(hClass) > .compact ? "損益" : ""))) {
                                    self.shareText = csvData.csvMonthlyRoi(in: context, self.checkedStocks)
                                    self.showShare = true
                                },
                                .destructive(Text("沒事，不用了。")) {
                                    self.isChoosingOff()
                                }
                            ])
                        }
                        .sheet(isPresented: self.$showShare) {   //分享窗
                            sheetShare(activityItems: [self.shareText]) { (activity, success, items, error) in
                                self.isChoosingOff()
                            }
                        }
                }
            }
        }
    }
}
*/
















struct sheetLog: View {
    @Binding var showLog: Bool
    @State private var events = simLog.diagnosticEvents()
    @State private var snapshot = simLog.latestPriceUpdate()

    var body: some View {
        NavigationStack {
            List {
                Section {
                    DiagnosticUpdateSummary(snapshot: snapshot)
                } header: {
                    Text("最近一次股價更新")
                }

                Section {
                    if events.isEmpty {
                        Label {
                            Text("最近 7 天未記錄到網路、解析或資料異常。")
                        } icon: {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                    } else {
                        ForEach(events.prefix(20)) { event in
                            DiagnosticEventRow(event: event)
                        }
                    }
                } header: {
                    Text("最近異常")
                } footer: {
                    if events.count > 20 {
                        Text("顯示最近 20 筆，共保存 \(events.count) 筆。")
                    }
                }

                Section {
                    NavigationLink {
                        AdvancedDiagnosticLog()
                    } label: {
                        Label("查看完整開發記錄", systemImage: "text.alignleft")
                    }
                } footer: {
                    Text("一般操作進度與原始解析細節收在這裡，問題回報時通常不必查看。")
                }
            }
            .navigationTitle("更新診斷")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    ShareLink(
                        item: simLog.diagnosticReportText(
                            deviceDescription: "\(UIDevice.current.model)，\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
                        )
                    ) {
                        Label("分享診斷報告", systemImage: "square.and.arrow.up")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    cancel
                }
            }
            .onAppear {
                refresh()
                simLog.markDiagnosticsViewed()
            }
            .onReceive(NotificationCenter.default.publisher(for: .diagnosticEventAdded)) { _ in
                refresh()
            }
        }
    }

    var cancel: some View {
        Button("關閉") {
            self.showLog = false
        }
    }

    private func refresh() {
        events = simLog.diagnosticEvents()
        snapshot = simLog.latestPriceUpdate()
    }
}

private struct DiagnosticUpdateSummary: View {
    let snapshot: PriceUpdateDiagnosticSnapshot?

    var body: some View {
        if let snapshot {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: snapshot.hasFailures ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(snapshot.hasFailures ? .orange : .green)
                    .padding(.top, 2)

                VStack(alignment: .leading, spacing: 8) {
                    Text(snapshot.statusText)
                        .font(.headline)

                    DiagnosticValueRow(
                        title: "完成時間",
                        value: twDateTime.stringFromDate(snapshot.completedAt, format: "yyyy/MM/dd HH:mm:ss")
                    )
                    if let expectedDate = snapshot.expectedTradingDate {
                        DiagnosticValueRow(
                            title: "TWSE 資料日",
                            value: twDateTime.stringFromDate(expectedDate)
                        )
                    }
                    DiagnosticValueRow(
                        title: "TWSE",
                        value: twseText(snapshot)
                    )
                    DiagnosticValueRow(
                        title: "Yahoo",
                        value: yahooText(snapshot)
                    )
                    DiagnosticValueRow(title: "市場狀態", value: snapshot.marketStatus)
                }
            }
        } else {
            Label {
                VStack(alignment: .leading, spacing: 4) {
                    Text("尚無更新摘要")
                        .font(.headline)
                    Text("下次完成股價更新後，這裡會顯示 TWSE 與 Yahoo 的結果。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "clock")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func twseText(_ snapshot: PriceUpdateDiagnosticSnapshot) -> String {
        let pending = snapshot.twsePendingHistoryMonths ?? 0
        guard snapshot.twseRequestedMonths > 0 else {
            return pending > 0
                ? "近期資料已完整，歷史尚待補 \(pending) 個月份"
                : "歷史資料已完整，無需查詢"
        }
        let successes = max(0, snapshot.twseRequestedMonths - snapshot.twseFailedMonths)
        let result = "\(successes)/\(snapshot.twseRequestedMonths) 個月份成功"
        return pending > 0 ? "\(result)，尚待補 \(pending) 個月份" : result
    }

    private func yahooText(_ snapshot: PriceUpdateDiagnosticSnapshot) -> String {
        guard snapshot.yahooRequestedStocks > 0 else {
            return snapshot.yahooSkippedStocks > 0
                ? "略過 \(snapshot.yahooSkippedStocks) 檔"
                : "無需查詢"
        }
        var parts = ["成功 \(snapshot.yahooSuccessfulStocks)/\(snapshot.yahooRequestedStocks) 檔"]
        if snapshot.yahooUpdatedStocks > 0 {
            parts.append("寫入 \(snapshot.yahooUpdatedStocks) 檔")
        }
        if snapshot.yahooSkippedStocks > 0 {
            parts.append("略過 \(snapshot.yahooSkippedStocks) 檔")
        }
        return parts.joined(separator: "，")
    }
}

private struct DiagnosticValueRow: View {
    let title: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .foregroundStyle(.secondary)
            Spacer(minLength: 16)
            Text(value)
                .multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
    }
}

private struct DiagnosticEventRow: View {
    let event: DiagnosticEvent

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: severityIcon)
                .foregroundStyle(severityColor)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(event.source.rawValue)
                        .font(.subheadline.weight(.semibold))
                    Text(event.category.rawValue)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if event.recoveredAt != nil {
                        Text("已恢復")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.green)
                    }
                    if let stockID = event.stockID {
                        Text(stockID)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(twDateTime.stringFromDate(event.date, format: "MM/dd HH:mm"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Text(event.message)
                    .font(.footnote)
                    .foregroundStyle(event.recoveredAt == nil ? .primary : .secondary)
                    .textSelection(.enabled)

                if let recoveredAt = event.recoveredAt {
                    Text("恢復時間 \(twDateTime.stringFromDate(recoveredAt, format: "MM/dd HH:mm:ss"))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 3)
    }

    private var severityIcon: String {
        if event.recoveredAt != nil {
            return "checkmark.circle.fill"
        }
        switch event.severity {
        case .warning: return "exclamationmark.circle.fill"
        case .error: return "exclamationmark.triangle.fill"
        case .critical: return "xmark.octagon.fill"
        }
    }

    private var severityColor: Color {
        if event.recoveredAt != nil {
            return .green
        }
        switch event.severity {
        case .warning: return .yellow
        case .error: return .orange
        case .critical: return .red
        }
    }
}

private struct AdvancedDiagnosticLog: View {
    private let lines = Array(simLog.logReportArray().prefix(200))

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding()
        }
        .navigationTitle("進階記錄")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ShareLink(item: simLog.logReportText()) {
                Label("分享完整記錄", systemImage: "square.and.arrow.up")
            }
        }
    }
}

struct sheetGroupPicker:View {
    @Environment(\.horizontalSizeClass) var hClass
    @EnvironmentObject var ui: uiObject
    @Binding var checkedStocks: [Stock]
    @Binding var isChoosing:Bool            //進入了選取模式
    @Binding var isSearching:Bool           //進入了搜尋模式
    @Binding var isMoving:Bool
    @Binding var isPresented:Bool
    @Binding var searchText:String
    @State   var newGroup:String //= "股群_"
    @State   var groupPicked:String = "新增股群"
    
    func allOneGroup(_ group:String) -> Bool {  //選取的股都來自同股群，就別讓原股群被重複選為將要加入的股群
        for stock in checkedStocks {
            if stock.group != group  {
                return false
            }
        }
        return true
    }
    
    var body: some View {
        NavigationView {
            Form {
                Section(header: Text((ui.widthClass(hClass) > .compact ? "選取的股票要" : "") + "加入「新的股群」或「既有股群」？"), footer: Text(self.groupPicked == "新增股群" ? "加入新增的[\(self.newGroup)]。" : "加入[\(self.groupPicked)]。")) {
                    Group {
                        ForEach(self.ui.groups, id: \.self) { (gName:String) in
                            HStack {
                                if self.groupPicked == gName {
                                    Image(systemName: "checkmark")
                                } else {
                                    Text("    ")
                                }
                                Text(gName)
                                    .onTapGesture {
                                        self.groupPicked = gName
                                    }
                            }
                            .foregroundColor(self.groupPicked == gName ? .red : (allOneGroup(gName) ? .gray : .primary))
                            .disabled(allOneGroup(gName))
                        }
                        HStack {
                            if self.groupPicked == "新增股群" {
                                Image(systemName: "checkmark")
                            } else {
                                Text("    ")
                            }
                            Text("新增股群")
                                .onTapGesture {
                                    self.groupPicked = "新增股群"
                                }
                            Group {
                                Spacer()
                                Text("：")
                                TextField("輸入股群名稱", text: self.$newGroup, onEditingChanged: { _ in    //began or end (bool)
                                    }, onCommit: {
                                    })
                                .frame(height: 40)
                                .padding([.leading, .trailing], 10)
                                .foregroundColor(Color(.darkGray))
                                .background(Color(.systemGray6))
                                .minimumScaleFactor(0.8)
                                .cornerRadius(8)
                                Spacer()
                            }
                            .disabled(self.groupPicked != "新增股群")
                            .foregroundColor(.primary)

                        }
                        .foregroundColor(self.groupPicked == "新增股群" ? .red : .primary)
                    }
                }
            }
            .navigationBarTitle("加入股群")
            .navigationBarItems(leading: cancel, trailing: done)

        }
            .navigationViewStyle(StackNavigationViewStyle())
    }
    
    var cancel: some View {
        Button("取消") {
            self.isPresented = false
            self.isMoving = false
            self.searchText = ""
            self.ui.searchText = nil
            self.checkedStocks = []            
            self.isChoosing = false
            self.isSearching = false
        }
    }
    var done: some View {
        Group {
            if self.groupPicked != "新增股群" || self.newGroup != "" {
                Button("確認") {
                    let toGroup:String = (self.groupPicked != "新增股群" ? self.groupPicked : self.newGroup)
                    guard self.ui.moveStocksToGroup(self.checkedStocks, group: toGroup) else {
                        return
                    }
                    self.isPresented = false
                    self.isMoving = false
                    self.searchText = ""
                    self.ui.searchText = nil
                    self.checkedStocks = []
                    self.isChoosing = false
                    self.isSearching = false
                }
            }
        }
    }


}

struct sheetShare: UIViewControllerRepresentable {
    typealias Callback = (_ activityType: UIActivity.ActivityType?, _ completed: Bool, _ returnedItems: [Any]?, _ error: Error?) -> Void

    let activityItems: [Any]
    let applicationActivities: [UIActivity]? = nil
    let excludedActivityTypes: [UIActivity.ActivityType]? = [    //標為註解以排除可用的，留下不要的
                    .addToReadingList,
                    .airDrop,
                    .assignToContact,
    //                .copyToPasteboard,
    //                .mail,
    //                .markupAsPDF,   //iOS11之後才有
    //                .message,
                    .openInIBooks,
                    .postToFacebook,
                    .postToFlickr,
                    .postToTencentWeibo,
                    .postToTwitter,
                    .postToVimeo,
                    .postToWeibo,
                    .print,
                    .saveToCameraRoll]
    let callback: Callback

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(
            activityItems: activityItems,
            applicationActivities: applicationActivities)
        controller.excludedActivityTypes = excludedActivityTypes
        controller.completionWithItemsHandler = callback
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {
        // nothing to do here
    }
    
    static func dismantleUIViewController(_ uiViewController: Self.UIViewControllerType, coordinator: Self.Coordinator) {
    }
}

private enum ListSimulationSettingScope: String, CaseIterable, Identifiable {
    case defaultsOnly
    case selectedGroups
    case allStocks

    var id: Self { self }

    var title: String {
        switch self {
        case .defaultsOnly:
            return "只儲存新股預設"
        case .selectedGroups:
            return "同時套用到指定股群"
        case .allStocks:
            return "同時套用到全部既有股票"
        }
    }
}

private struct PaddedFormPresentationSizing: PresentationSizing {
    let extraHeight: CGFloat

    func proposedSize(
        for root: PresentationSizingRoot,
        context: PresentationSizingContext
    ) -> ProposedViewSize {
        let formSizing: FormPresentationSizing = .form
        let baseSize = formSizing.proposedSize(for: root, context: context)
        return ProposedViewSize(
            width: baseSize.width,
            height: baseSize.height.map { $0 + extraHeight }
        )
    }
}

struct sheetListSetting: View {
    @EnvironmentObject var ui: uiObject
    @Binding var showSetting: Bool
    @State var dateStart:Date
    @State var moneyBase:Double
    @State var autoInvest:Double
    let groups: [String]
    @State private var scope: ListSimulationSettingScope = .defaultsOnly
    @State private var selectedGroups: Set<String> = []

    var body: some View {
        NavigationView {
            Form {
                Section {
                    TaiwanSimulationDatePicker(selection: $dateStart)
                    HStack {
                        Text(String(format:"起始本金%.f萬元",self.moneyBase))
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                            .frame(width: 180, alignment: .leading)
                        Slider(value: $moneyBase, in: 10...1000, step: 10)
                    }
                    HStack {
                        Text(self.autoInvest > 9 ? "自動無限加碼" : (self.autoInvest > 0 ? String(format:"自動%.0f次加碼", self.autoInvest) : "不自動加碼"))
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                            .frame(width: 180, alignment: .leading)
                        Slider(value: $autoInvest, in: 0...10, step: 1)
                    }
                } header: {
                    Text("新股預設").font(.title)
                } footer: {
                    Text("修改前：\(defaults.simDefault)\n起始日往前會重算技術值與模擬，往後只重算模擬。有效期間內的人工操作保留並重驗；退出期間的清除，再納入時不恢復。")
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Section {
                    Picker("套用範圍", selection: $scope) {
                        ForEach(ListSimulationSettingScope.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()

                    if scope == .selectedGroups {
                        if groups.isEmpty {
                            Text("目前沒有可套用的股群")
                                .foregroundStyle(.secondary)
                        } else {
                            NavigationLink {
                                ListSimulationGroupSelection(
                                    groups: groups,
                                    selectedGroups: $selectedGroups
                                )
                            } label: {
                                HStack {
                                    Text("選擇股群")
                                    Spacer()
                                    Text(selectedGroupSummary)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } header: {
                    Text("套用範圍").font(.title)
                }

            }
            .safeAreaPadding(.bottom, 12)
            .navigationBarTitle("模擬設定")
            .navigationBarItems(leading: cancel, trailing: done)

        }
        .navigationViewStyle(StackNavigationViewStyle())
        .presentationSizing(PaddedFormPresentationSizing(extraHeight: 48))
    }
    
    var cancel: some View {
        Button("取消") {
            self.showSetting = false
        }
    }
    var done: some View {
        Button(confirmTitle) {
            self.ui.applyDefaultSetting(
                dateStart: self.dateStart,
                moneyBase: self.moneyBase,
                autoInvest: self.autoInvest,
                groupNames: scope == .selectedGroups ? selectedGroups : [],
                applyToAll: scope == .allStocks
            )
            self.showSetting = false
        }
        .disabled(
            ui.isTradeOperationLocked
                || (scope == .selectedGroups && selectedGroups.isEmpty)
        )
    }

    private var confirmTitle: String {
        switch scope {
        case .defaultsOnly:
            return "儲存預設"
        case .selectedGroups:
            return "儲存並套用 \(selectedGroups.count) 個股群"
        case .allStocks:
            return "儲存並套用全部"
        }
    }

    private var selectedGroupSummary: String {
        selectedGroups.isEmpty ? "尚未選擇" : "已選 \(selectedGroups.count) 個"
    }
}

private struct ListSimulationGroupSelection: View {
    let groups: [String]
    @Binding var selectedGroups: Set<String>

    var body: some View {
        List {
            ForEach(groups, id: \.self) { group in
                Button {
                    toggleGroup(group)
                } label: {
                    HStack {
                        Text(group)
                            .foregroundStyle(.primary)
                        Spacer()
                        if selectedGroups.contains(group) {
                            Image(systemName: "checkmark")
                                .foregroundStyle(.tint)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .navigationTitle("選擇股群")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func toggleGroup(_ group: String) {
        if selectedGroups.contains(group) {
            selectedGroups.remove(group)
        } else {
            selectedGroups.insert(group)
        }
    }
}
























struct SearchBar: View {
    @Environment(\.horizontalSizeClass) var hClass
    @EnvironmentObject var ui: uiObject
    @Binding var editText: String
    @Binding var isSearching:Bool
    @State var isEditing:Bool = false
    
    var title:String {
        if ui.widthClass(hClass) > .compact {
            return "以代號或簡稱來搜尋尚未加入股群的上市股票"
        } else {
            return "以代號或簡稱來搜尋上市股票"
        }
    }

    //來自： https://www.appcoda.com/swiftui-search-bar/
    var body: some View {
        VStack (alignment: .leading) {
            HStack {
                TextField(title, text: $editText    /*, onEditingChanged: { editing in
                    if !editing {
                        isEditing = false
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)  // Dismiss the keyboard
                    }
                } */, onCommit: {
                    ui.searchText = editText.replacingOccurrences(of: ",", with: " ").replacingOccurrences(of: "  ", with: " ").replacingOccurrences(of: "  ", with: " ").components(separatedBy: " ")
                    isEditing = false
                    isSearching = true
                })
                    .padding(7)
                    .padding(.horizontal, 25)
                    .lineLimit(nil)
                    .minimumScaleFactor(0.8)
                    .background(Color(.systemGray6))
    //                .keyboardType(.webSearch)
                    .cornerRadius(8)
                    .onTapGesture {
                        isEditing = true
                        isSearching = true
                    }
                    .overlay(
                       HStack {
                           Image(systemName: "magnifyingglass")
                               .foregroundColor(.gray)
                               .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                               .padding(.leading, 8)
                    
                           if isEditing {
                                Button(action: {
                                    editText = ""
                                    isSearching = true
                                    ui.searchText = nil
                               })
                               {
                                    Image(systemName: "multiply.circle.fill")
                                       .foregroundColor(.gray)
                                       .padding(.trailing, 8)
                               }
                           }
                       }
                    )
                    .padding(.horizontal, 10)
                if isEditing && isSearching {
                    Button(action: {
                        editText = ""
                        isEditing = false
                        isSearching = false
                        ui.searchText = nil
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)  // Dismiss the keyboard
                    })
                    {
                        Text("取消")
                    }
                    .padding(.trailing, 10)
                    .transition(.move(edge: .trailing))
//                    .animation(.default)
                }
            }   //HStack
            HStack(alignment: .bottom){
                if isSearching && ui.searchText != nil && !ui.searchGotResults {
                    if ui.searchTextInGroup {
                        Text("\(ui.searchText?[0] ?? "搜尋的股票")已在股群中。")
                            .foregroundColor(.orange)
                    } else {
                        Text("查無符合者，試以部分的代號或簡稱來查詢？")
                            .foregroundColor(.orange)
                    }
                    Button("[知道了]") {
                        editText = ""
                        isSearching = false
                        ui.searchText = nil
                    }
                }
            }
            .font(.footnote)
            .padding(.horizontal, 20)
        }   //VStack
    }
}
