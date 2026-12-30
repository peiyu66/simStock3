#if DEBUG
import Foundation
import SwiftData
import SwiftUI
import Combine

/// DEBUG-only data/transport fixture. It mounts the real viewList and its
/// ordinary scene-activation download, never the normal user store.
@MainActor enum ForegroundPriceResponseFixtureData {
    static var directory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("IsolatedForegroundResponse", isDirectory: true)
    }
    static var seed: URL { directory.appendingPathComponent("synthetic-seed.store") }
    static var clock: Date {
        let intraday = ProcessInfo.processInfo.arguments.contains("--fixture-intraday")
        return twDateTime.dateFromString(intraday ? "2026/10/05 10:10" : "2026/10/05 15:10",
            format: "yyyy/MM/dd HH:mm")!
    }
    static let ids = ["FAST", "SAME", "TEST"]
    static func isEnabled() -> Bool {
        ProcessInfo.processInfo.arguments.contains("--preview-ui-price-response")
    }
}

/// Return only synthetic quotes; even unexpected requests never reach a server.
nonisolated final class ForegroundResponseURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var requests: [String: Int] = [:]
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url?.path ?? ""
        Self.lock.lock()
        Self.requests[path, default: 0] += 1
        let count = Self.requests[path, default: 0]
        Self.lock.unlock()
        let intraday = ProcessInfo.processInfo.arguments.contains("--fixture-intraday")
        if path == "/exchangeReport/STOCK_DAY" {
            let body = #"{"stat":"OK","data":[["115/10/02","1000000","0","100","101","99","100","0","1"]]}"#
            DispatchQueue.global().asyncAfter(deadline: .now() + 6) { [self] in
                guard let url = request.url else { return }
                client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200,
                    httpVersion: nil, headerFields:nil)!, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(body.utf8))
                client?.urlProtocolDidFinishLoading(self)
            }
            return
        }
        let close: Int
        let delay: Double
        switch path {
        case "/quote/FAST": close = 105; delay = 4
        case "/quote/SAME": close = 103; delay = 8
        case "/quote/TEST": close = 104; delay = 12
        case "/quote/^TWII": close = 102; delay = 1
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable)); return
        }
        let market = path == "/quote/^TWII"
        let timestamp = intraday ? (count == 1 ? "10:00" : "10:01") : "13:30"
        let body = (market ? "<title>加權指數(^TWII)</title>" : "<title>合成測試</title>")
            + "<time datetime=\"2026/10/05 \(timestamp)\">"
            + [("開盤",100),("最高",120),("最低",90),("成交",close + (intraday && count > 1 ? 1 : 0)),("總量",1000)]
                .map { "<span>\($0.0)</span><span>\($0.1)</span>" }.joined()
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [self] in
            guard let url = request.url else { return }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200,
                httpVersion: nil, headerFields:nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}
@MainActor final class ForegroundPriceResponseFixtureStore: ObservableObject {
    let container: ModelContainer
    let ui: uiObject
    init() {
        precondition(ForegroundPriceResponseFixtureData.isEnabled())
        let fm = FileManager.default
        let dir = ForegroundPriceResponseFixtureData.directory
        let seed = ForegroundPriceResponseFixtureData.seed
        precondition(fm.fileExists(atPath: seed.path), "Run the synthetic price response seed test first")
        let run = dir.appendingPathComponent("run-" + UUID().uuidString + ".store")
        do {
            for suffix in ["", "-wal", "-shm"] {
                let source = URL(fileURLWithPath: seed.path + suffix)
                if fm.fileExists(atPath: source.path) {
                    try fm.copyItem(at: source, to: URL(fileURLWithPath: run.path + suffix))
                }
            }
            let schema = Schema([Stock.self, Trade.self, MarketDay.self])
            let c = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: run))
            let clock = ForegroundPriceResponseFixtureData.clock
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [ForegroundResponseURLProtocol.self]
            let session = URLSession(configuration: config)
            URLProtocol.registerClass(ForegroundResponseURLProtocol.self)
            let calendarFile = dir.appendingPathComponent("calendar-" + UUID().uuidString + ".json")
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(TWSETradingCalendarSnapshot(version: 1, sourceURL: "synthetic",
                fetchedAt: clock, year: 2026, entries: [])).write(to: calendarFile)
            let calendar = TWSETradingCalendar(fileURL: calendarFile, session: session, clock: { clock })
            let simulation = simObject(modelContext: c.mainContext, tradingCalendar: calendar, marketSession: session, marketRetryDelays: [])
            if ProcessInfo.processInfo.arguments.contains("--fixture-historical") {
                let stock = try Stock.fetch(in: c.mainContext, sId: ["TEST"]).first!
                let rows = try Trade.fetchCalculationWindow(in: c.mainContext, for: stock)
                let row = rows[rows.count - 500]
                row.priceClose += 7
                row.priceHigh = max(row.priceHigh, row.priceClose)
                try simulation.tech.persistDirtyState(for: stock, plan: .init(
                    technical: .from(row.dateTime), simulation: .from(row.dateTime)))
                try c.mainContext.save()
            }
            container = c
            ui = uiObject(modelContext: c.mainContext, priceCheckSimulation: simulation, priceCheckClock: { clock })
        } catch { fatalError("Isolated price response fixture: \(error)") }
    }
}

@MainActor struct ForegroundPriceResponseFixture: View {
    @StateObject private var store = ForegroundPriceResponseFixtureStore()
    @State private var navigation = StockListNavigation()
    var body: some View {
        viewList(navigation: navigation)
            .environmentObject(store.ui)
            .modelContainer(store.container)
    }
}
#endif
