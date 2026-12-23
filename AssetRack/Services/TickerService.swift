import Foundation
import os
import Observation
import SwiftData

/// When Tradegate last traded. Its API has no trade timestamps, so this comes
/// from the published hours (Mon–Fri, 08:00–22:00 Berlin). Exchange holidays
/// aren't modelled and count as trading days.
enum TradegateSession {
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return calendar
    }()

    static func latestTradingMoment(asOf now: Date = Date()) -> Date {
        var day = calendar.startOfDay(for: now)
        for _ in 0..<7 {
            if !calendar.isDateInWeekend(day),
               let open = calendar.date(bySettingHour: 8, minute: 0, second: 0, of: day),
               let close = calendar.date(bySettingHour: 22, minute: 0, second: 0, of: day),
               now >= open {
                return min(now, close)
            }
            guard let previous = calendar.date(byAdding: .day, value: -1, to: day) else { break }
            day = previous
        }
        return now
    }
}

typealias YahooPrice = (price: Double, previousClose: Double, currency: String, tradedAt: Date?)

@Observable
final class TickerService {
    private(set) var isLoading = false
    private(set) var lastFetched: Date?
    private(set) var errors: [String: String] = [:]

    static let refreshIntervalKey = "ticker_refresh_interval_minutes"

    private let fetchedAtKey = "ticker_last_fetched"
    private var crumb: String?
    /// Sample prices instead of network calls; the fetch time isn't persisted either.
    private let isDemo: Bool

    init(isDemo: Bool = DemoMode.sessionActive) {
        self.isDemo = isDemo
        if !isDemo {
            lastFetched = UserDefaults.standard.object(forKey: fetchedAtKey) as? Date
        }
    }

    @MainActor
    func fetchIfNeeded(context: ModelContext, currency: CurrencyService) async {
        guard shouldFetch else {
            Log.ticker.debug("Skipping fetch — last fetched \(self.lastFetched?.formatted() ?? "never"), threshold not reached")
            return
        }
        await fetch(context: context, currency: currency)
    }

    @MainActor
    func fetch(context: ModelContext, currency: CurrencyService) async {
        let accounts = (try? context.fetch(FetchDescriptor<Account>())) ?? []
        let allHoldings = accounts.flatMap { $0.holdings }
        guard !allHoldings.isEmpty else {
            Log.ticker.debug("No holdings found — skipping fetch")
            return
        }

        guard !isLoading else {
            Log.ticker.debug("Already loading — skipping concurrent fetch")
            return
        }
        isLoading = true
        errors = [:]
        defer { isLoading = false }

        if isDemo {
            let fetchedAt = Date()
            for holding in allHoldings {
                let quote = DemoMarket.quote(symbol: holding.tickerSymbol, isin: holding.isin, source: holding.priceSource)
                holding.lastPrice = quote.price
                holding.previousClose = quote.previousClose
                holding.priceCurrency = quote.currency
                holding.lastPriceFetchedAt = fetchedAt
            }
            recomputeBrokerageBalances(accounts, currency: currency)
            lastFetched = fetchedAt
            try? context.save()
            return
        }

        let yahooHoldings     = allHoldings.filter { $0.priceSource == .yahooFinance }
        let tradegateHoldings = allHoldings.filter { $0.priceSource == .tradegate }

        do {
            // Fetch Yahoo Finance prices (batched)
            if !yahooHoldings.isEmpty {
                let symbols = Array(Set(yahooHoldings.map { $0.tickerSymbol }))
                let joined = symbols.joined(separator: ",")
                Log.ticker.debug("Yahoo Finance: fetching \(symbols.count) symbol(s): \(joined, privacy: .private)")
                let prices = try await fetchYahooPrices(symbols: joined)
                Log.ticker.debug("Yahoo Finance: got \(prices.count) prices")
                let fetchedAt = Date()
                for holding in yahooHoldings {
                    if let result = prices[holding.tickerSymbol] {
                        holding.lastPrice = result.price
                        holding.previousClose = result.previousClose
                        holding.priceCurrency = result.currency
                        holding.lastPriceFetchedAt = result.tradedAt ?? fetchedAt
                        Log.ticker.debug("\(holding.tickerSymbol, privacy: .private): \(result.price, privacy: .private) \(result.currency, privacy: .private)")
                    } else {
                        Log.ticker.notice("\(holding.tickerSymbol, privacy: .private): no price in Yahoo response")
                        errors[holding.tickerSymbol] = "Price unavailable"
                    }
                }
            }

            // Fetch Tradegate prices (concurrent, one request per ISIN)
            if !tradegateHoldings.isEmpty {
                Log.ticker.debug("Tradegate: fetching \(tradegateHoldings.count) holding(s)")
                await fetchTradegatePrices(tradegateHoldings)
            }

            recomputeBrokerageBalances(accounts, currency: currency)

            lastFetched = Date()
            UserDefaults.standard.set(lastFetched, forKey: fetchedAtKey)
            try? context.save()
            Log.ticker.debug("Fetch complete, context saved")
        } catch let urlError as URLError where urlError.code == .cancelled {
            // Task was cancelled (e.g. refreshable gesture released) — not a real failure
            Log.ticker.debug("Fetch cancelled")
        } catch {
            Log.ticker.error("Yahoo Finance fetch failed: \(String(describing: error), privacy: .private)")
            for holding in yahooHoldings {
                errors[holding.tickerSymbol] = "Could not fetch price"
            }
        }
    }

    /// Recompute balances and record snapshots for all brokerage accounts.
    /// `setBalanceSnapshot` upserts per calendar day — refreshing twice
    /// in one day updates the day's row instead of adding a duplicate.
    @MainActor
    private func recomputeBrokerageBalances(_ accounts: [Account], currency: CurrencyService) {
        for account in accounts where account.type.supportsHoldings {
            let oldBalance = account.currentBalance
            account.recomputeBalance(convert: currency.convert)
            if abs(account.currentBalance - oldBalance) > 0.01 {
                account.setBalanceSnapshot(balance: account.currentBalance)
                account.updatedAt = Date()
            }
        }
    }

    // MARK: - Tradegate

    private func fetchTradegatePrices(_ holdings: [Holding]) async {
        await withTaskGroup(of: Void.self) { group in
            for holding in holdings {
                group.addTask {
                    guard !holding.isin.isEmpty else {
                        Log.ticker.notice("\(holding.tickerSymbol, privacy: .private): no ISIN — skipping Tradegate fetch")
                        return
                    }
                    do {
                        let quote = try await self.fetchTradegateQuote(isin: holding.isin)
                        await MainActor.run {
                            holding.lastPrice = quote.last
                            holding.previousClose = quote.close
                            holding.priceCurrency = "EUR"
                            holding.lastPriceFetchedAt = TradegateSession.latestTradingMoment()
                        }
                        Log.ticker.debug("Tradegate \(holding.tickerSymbol, privacy: .private) (\(holding.isin, privacy: .private)): \(quote.last, privacy: .private) EUR (prev close \(quote.close, privacy: .private))")
                    } catch {
                        await MainActor.run {
                            self.errors[holding.tickerSymbol] = "Could not fetch Tradegate price"
                        }
                        Log.ticker.error("Tradegate \(holding.tickerSymbol, privacy: .private): \(String(describing: error), privacy: .private)")
                    }
                }
            }
        }
    }

    private func fetchTradegateQuote(isin: String) async throws -> (last: Double, close: Double) {
        let url = URL(string: "https://www.tradegatebsx.com/refresh.php?isin=\(isin)")!
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        let quote = try JSONDecoder().decode(TradegateQuote.self, from: data)
        guard quote.last > 0 else { throw URLError(.cannotParseResponse) }
        return (quote.last, quote.close)
    }

    // MARK: - Private

    private var shouldFetch: Bool {
        guard let last = lastFetched else { return true }
        let minutes = UserDefaults.standard.integer(forKey: Self.refreshIntervalKey)
        let interval = TimeInterval(minutes > 0 ? minutes : 60) * 60
        return Date().timeIntervalSince(last) > interval
    }

    private func fetchCrumb() async throws -> String {
        Log.ticker.debug("Fetching crumb...")
        let cookieURL = URL(string: "https://fc.yahoo.com")!
        var req = URLRequest(url: cookieURL)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        let (_, cookieResponse) = (try? await URLSession.shared.data(for: req)) ?? (Data(), nil)
        Log.ticker.debug("Cookie response status: \((cookieResponse as? HTTPURLResponse)?.statusCode ?? -1)")

        let crumbURL = URL(string: "https://query2.finance.yahoo.com/v1/test/getcrumb")!
        var crumbReq = URLRequest(url: crumbURL)
        crumbReq.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: crumbReq)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        let crumbString = String(data: data, encoding: .utf8) ?? ""
        Log.ticker.debug("Crumb response status: \(status), crumb: '\(crumbString, privacy: .private)'")

        guard status == 200, !crumbString.isEmpty else {
            throw URLError(.userAuthenticationRequired)
        }
        return crumbString
    }

    private func fetchYahooPrices(symbols: String) async throws -> [String: YahooPrice] {
        if crumb == nil { crumb = try await fetchCrumb() }

        var components = URLComponents(string: "https://query1.finance.yahoo.com/v7/finance/quote")!
        components.queryItems = [
            URLQueryItem(name: "symbols", value: symbols),
            URLQueryItem(name: "crumb", value: crumb)
        ]

        var request = URLRequest(url: components.url!)
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        Log.ticker.debug("Quote response status: \(statusCode)")

        if statusCode == 401 {
            Log.ticker.notice("401 — refreshing crumb and retrying")
            crumb = try await fetchCrumb()
            components.queryItems = [
                URLQueryItem(name: "symbols", value: symbols),
                URLQueryItem(name: "crumb", value: crumb)
            ]
            var retry = URLRequest(url: components.url!)
            retry.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
            let (retryData, retryResponse) = try await URLSession.shared.data(for: retry)
            let retryStatus = (retryResponse as? HTTPURLResponse)?.statusCode ?? 0
            Log.ticker.debug("Retry status: \(retryStatus)")
            guard retryStatus == 200 else { throw URLError(.badServerResponse) }
            return try Self.parseYahooQuotes(from: retryData)
        }

        guard statusCode == 200 else {
            if let body = String(data: data, encoding: .utf8) {
                Log.ticker.error("Non-200 response (\(statusCode)) body: \(body, privacy: .private)")
            }
            throw URLError(.badServerResponse)
        }

        return try Self.parseYahooQuotes(from: data)
    }

    static func parseYahooQuotes(from data: Data) throws -> [String: YahooPrice] {
        do {
            let decoded = try JSONDecoder().decode(YahooQuoteResponse.self, from: data)
            var result: [String: YahooPrice] = [:]
            for quote in decoded.quoteResponse.result {
                if let price = quote.normalisedPrice {
                    result[quote.symbol] = (price, quote.normalisedPreviousClose ?? 0, quote.normalisedCurrency, quote.tradedAt)
                } else {
                    Log.ticker.notice("\(quote.symbol, privacy: .private): no price field in response, skipping")
                }
            }
            return result
        } catch {
            Log.ticker.error("JSON decode error: \(String(describing: error), privacy: .private)")
            Log.ticker.debug("Raw response: \(String(String(data: data, encoding: .utf8)?.prefix(500) ?? "nil"), privacy: .private)")
            throw error
        }
    }
}

// MARK: - Response models

/// Tradegate `refresh.php` response.
/// Numeric fields can be Doubles or German comma-decimal strings ("360,70") —
/// the API switches between them inconsistently, so each field tolerates both.
private struct TradegateQuote: Decodable {
    let last: Double
    let close: Double

    enum CodingKeys: String, CodingKey { case last, close }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        last  = try TradegateQuote.decodeNumber(c, key: .last)
        close = try TradegateQuote.decodeNumber(c, key: .close)
    }

    private static func decodeNumber(_ c: KeyedDecodingContainer<CodingKeys>, key: CodingKeys) throws -> Double {
        if let value = try? c.decode(Double.self, forKey: key) { return value }
        let str = try c.decode(String.self, forKey: key)
        return Double(str.replacingOccurrences(of: ",", with: ".")) ?? 0
    }
}

private struct YahooQuoteResponse: Decodable {
    let quoteResponse: QuoteResponse

    struct QuoteResponse: Decodable {
        let result: [Quote]
    }

    struct Quote: Decodable {
        let symbol: String
        let regularMarketPrice: Double?
        let regularMarketPreviousClose: Double?
        let preMarketPrice: Double?
        let postMarketPrice: Double?
        let regularMarketTime: TimeInterval?
        let preMarketTime: TimeInterval?
        let postMarketTime: TimeInterval?
        let currency: String?

        /// The most recent trade across the regular, pre- and post-market
        /// sessions, chosen by timestamp. Yahoo leaves stale pre/post prices in
        /// the payload outside their sessions (e.g. yesterday's postMarketPrice
        /// persists through today's regular session), so the newest time is the
        /// only reliable signal, on weekends and holidays included.
        private var latestTrade: (price: Double, time: Date?)? {
            let sessions = [(regularMarketPrice, regularMarketTime),
                            (postMarketPrice, postMarketTime),
                            (preMarketPrice, preMarketTime)]
            let timed = sessions.compactMap { price, time -> (Double, TimeInterval)? in
                guard let price, let time else { return nil }
                return (price, time)
            }
            if let newest = timed.max(by: { $0.1 < $1.1 }) {
                return (newest.0, Date(timeIntervalSince1970: newest.1))
            }
            return regularMarketPrice.map { ($0, nil) }
        }

        /// When `normalisedPrice` last traded. Nil if Yahoo sent no timestamps.
        var tradedAt: Date? { latestTrade?.time }

        /// Normalised price: GBp/GBX (pence) divided by 100 to get GBP
        var normalisedPrice: Double? {
            guard let raw = latestTrade?.price ?? regularMarketPreviousClose else { return nil }
            return isPence ? raw / 100.0 : raw
        }

        /// Normalised previous close — same pence-to-pounds rule.
        var normalisedPreviousClose: Double? {
            guard let raw = regularMarketPreviousClose else { return nil }
            return isPence ? raw / 100.0 : raw
        }

        /// Normalised currency code: GBp/GBX → GBP
        var normalisedCurrency: String {
            guard let c = currency else { return "USD" }
            return isPence ? "GBP" : c
        }

        private var isPence: Bool {
            currency == "GBp" || currency == "GBX"
        }
    }
}
