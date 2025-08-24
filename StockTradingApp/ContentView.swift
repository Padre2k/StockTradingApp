//
//  ContentView.swift
//  StockTradingApp
//
//  Created by Ethan Faggett on 8/24/25.
//

import SwiftUI
import Foundation
import Combine

// MARK: - App Entry
@main
struct OptionsTradingApp: App {
    @StateObject private var creds = CredentialsStore()
    
    var body: some Scene {
        WindowGroup {
            NavigationStack {
                if creds.isConfigured {
                    TradeHomeView()
                        .environmentObject(creds)
                } else {
                    OnboardingView()
                        .environmentObject(creds)
                }
            }
        }
    }
}

// MARK: - Models & Helpers
enum TradingEnvironment: String, CaseIterable, Identifiable {
    case paper = "Paper"
    case live = "Live"
    var id: String { rawValue }
}

enum OptionRight: String, CaseIterable, Identifiable {
    case call = "Call"
    case put = "Put"
    var id: String { rawValue }
    var code: String { self == .call ? "C" : "P" }
}

enum OrderSide: String, CaseIterable, Identifiable {
    case buy = "Buy"
    case sell = "Sell"
    var id: String { rawValue }
    var apiValue: String { rawValue.lowercased() }
}

enum OrderType: String, CaseIterable, Identifiable {
    case market = "Market"
    case limit = "Limit"
    var id: String { rawValue }
    var apiValue: String { rawValue.lowercased() }
}

struct OrderResult: Codable {
    let id: String
    let status: String
    let symbol: String
}

// MARK: - Credentials
final class CredentialsStore: ObservableObject {
    @Published var apiKey: String = KeychainHelper.shared.get("alpaca_api_key") ?? ""
    @Published var apiSecret: String = KeychainHelper.shared.get("alpaca_api_secret") ?? ""
    @Published var environment: TradingEnvironment = (UserDefaults.standard.string(forKey: "env") == "Live") ? .live : .paper
    
    var isConfigured: Bool { !apiKey.isEmpty && !apiSecret.isEmpty }
    
    func save() {
        KeychainHelper.shared.set(apiKey, forKey: "alpaca_api_key")
        KeychainHelper.shared.set(apiSecret, forKey: "alpaca_api_secret")
        UserDefaults.standard.set(environment.rawValue, forKey: "env")
        objectWillChange.send()
    }
    
    func clear() {
        KeychainHelper.shared.delete("alpaca_api_key")
        KeychainHelper.shared.delete("alpaca_api_secret")
        UserDefaults.standard.removeObject(forKey: "env")
        apiKey = ""; apiSecret = ""
        environment = .paper
    }
}

final class KeychainHelper {
    static let shared = KeychainHelper()
    private init() {}
    
    func set(_ value: String, forKey key: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrAccount as String: key,
                                    kSecValueData as String: data,
                                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]
        SecItemDelete(query as CFDictionary)
        SecItemAdd(query as CFDictionary, nil)
    }
    
    func get(_ key: String) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrAccount as String: key,
                                    kSecReturnData as String: kCFBooleanTrue as Any,
                                    kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data, let string = String(data: data, encoding: .utf8) else { return nil }
        return string
    }
    
    func delete(_ key: String) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrAccount as String: key]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - Alpaca API Client (Options + Paper/Live)
final class AlpacaAPI {
    private let key: String
    private let secret: String
    private let env: TradingEnvironment
    
    init(key: String, secret: String, env: TradingEnvironment) {
        self.key = key
        self.secret = secret
        self.env = env
    }
    
    private var baseURL: URL {
        switch env {
        case .paper: return URL(string: "https://paper-api.alpaca.markets")!
        case .live:  return URL(string: "https://api.alpaca.markets")!
        }
    }
    
    private var ordersURL: URL { baseURL.appending(path: "/v2/orders") }
    private var contractsURL: URL { baseURL.appending(path: "/v2/options/contracts") }
    
    private func request(_ url: URL, method: String = "GET", jsonBody: Data? = nil) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.addValue(key, forHTTPHeaderField: "APCA-API-KEY-ID")
        req.addValue(secret, forHTTPHeaderField: "APCA-API-SECRET-KEY")
        if let jsonBody { req.addValue("application/json", forHTTPHeaderField: "Content-Type"); req.httpBody = jsonBody }
        return req
    }
    
    struct OptionContract: Codable, Identifiable {
        let id: String
        let symbol: String
        let expiration_date: String
        let type: String
        let strike_price: String
        let tradable: Bool
    }
    struct ContractsResponse: Codable { let option_contracts: [OptionContract]; let page_token: String? }
    
    func fetchContracts(underlying: String, expLTE: Date? = nil) async throws -> [OptionContract] {
        var components = URLComponents(url: contractsURL, resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "underlying_symbols", value: underlying)]
        if let expLTE {
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.timeZone = .init(secondsFromGMT: 0)
            components.queryItems?.append(URLQueryItem(name: "expiration_date_lte", value: f.string(from: expLTE)))
        }
        let (data, resp) = try await URLSession.shared.data(for: request(components.url!))
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(ContractsResponse.self, from: data).option_contracts
    }
    
    // Place a single-leg options order using OCC symbol like AAPL240920C00190000
    func placeOptionOrder(symbol occ: String,
                          qty: Int,
                          side: OrderSide,
                          orderType: OrderType,
                          limitPrice: Double?) async throws -> OrderResult {
        var payload: [String: Any] = [
            "symbol": occ,
            "qty": qty,
            "side": side.apiValue,
            "type": orderType.apiValue,
            "time_in_force": "day"
        ]
        if orderType == .limit, let limitPrice { payload["limit_price"] = limitPrice }
        let body = try JSONSerialization.data(withJSONObject: payload, options: [])
        let (data, resp) = try await URLSession.shared.data(for: request(ordersURL, method: "POST", jsonBody: body))
        guard let http = resp as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if !(200..<300).contains(http.statusCode) { throw APIError.http(http.statusCode, String(data: data, encoding: .utf8) ?? "") }
        return try JSONDecoder().decode(OrderResult.self, from: data)
    }
    
    enum APIError: Error, LocalizedError { case http(Int, String)
        var errorDescription: String? {
            switch self { case .http(let code, let msg): return "HTTP \(code): \(msg)" }
        }
    }
}

// MARK: - OCC Symbol Builder
func occSymbol(underlying: String, expiry: Date, right: OptionRight, strike: Double) -> String {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 0)!
    let y = cal.component(.year, from: expiry) % 100
    let m = cal.component(.month, from: expiry)
    let d = cal.component(.day, from: expiry)
    let yy = String(format: "%02d", y)
    let mm = String(format: "%02d", m)
    let dd = String(format: "%02d", d)
    let strikeInt = Int(round(strike * 1000))
    let strikeStr = String(format: "%08d", strikeInt) // 8 digits, 3 implied decimals
    return underlying.uppercased() + yy + mm + dd + right.code + strikeStr
}

// MARK: - Views
struct OnboardingView: View {
    @EnvironmentObject var creds: CredentialsStore
    @State private var showSecrets = false
    
    var body: some View {
        Form {
            Section("Broker (Options API)") {
                Text("This starter uses **Alpaca** for paper & live options trading via official APIs.")
                Picker("Environment", selection: $creds.environment) {
                    ForEach(TradingEnvironment.allCases) { env in Text(env.rawValue).tag(env) }
                }
            }
            Section("API Credentials") {
                SecureField("API Key", text: $creds.apiKey)
                    .textContentType(.oneTimeCode)
                SecureField("API Secret", text: $creds.apiSecret)
                    .textContentType(.oneTimeCode)
                Toggle("Show", isOn: $showSecrets)
                if showSecrets {
                    Text("Key: \(creds.apiKey)")
                    Text("Secret: \(creds.apiSecret)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                Button("Save & Continue") {
                    creds.save()
                }
                .buttonStyle(.borderedProminent)
                .disabled(creds.apiKey.isEmpty || creds.apiSecret.isEmpty)
            }
            Section(footer: Text("Keys are stored in iOS Keychain and never logged.")) { EmptyView() }
        }
        .navigationTitle("Connect Broker")
    }
}

struct TradeHomeView: View {
    @EnvironmentObject var creds: CredentialsStore
    @State private var underlying: String = "AAPL"
    @State private var expiry: Date = Calendar.current.date(byAdding: .month, value: 1, to: Date()) ?? Date()
    @State private var right: OptionRight = .call
    @State private var strike: String = "190"
    @State private var qty: Int = 1
    @State private var side: OrderSide = .buy
    @State private var orderType: OrderType = .limit
    @State private var limitPrice: String = "1.00"
    @State private var placing = false
    @State private var alert: String?
    @State private var contracts: [AlpacaAPI.OptionContract] = []
    
    var body: some View {
        List {
            Section("Connection") {
                HStack { Label("Broker", systemImage: "building.columns"); Text("Alpaca") }
                HStack { Label("Mode", systemImage: "switch.2"); Text(creds.environment.rawValue) }
                Button(role: .destructive) { creds.clear() } label: { Label("Disconnect", systemImage: "rectangle.portrait.and.arrow.right") }
            }
            Section("Find Contracts (optional)") {
                HStack {
                    TextField("Underlying (e.g., AAPL)", text: $underlying)
                        .textInputAutocapitalization(.characters)
                    DatePicker("Expiry", selection: $expiry, displayedComponents: .date)
                }
                Button("Fetch Nearby Contracts") { Task { await loadContracts() } }
                if !contracts.isEmpty {
                    ScrollView(.horizontal) {
                        HStack {
                            ForEach(contracts) { c in
                                VStack(alignment: .leading) {
                                    Text(c.symbol).font(.caption.monospaced())
                                    Text("$\(c.strike_price) \(c.type.uppercased())")
                                    Text(c.expiration_date)
                                }
                                .padding(6)
                                .background(.thinMaterial)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                        }.padding(.vertical, 4)
                    }
                }
            }
            Section("Build Order") {
                Picker("Side", selection: $side) { ForEach(OrderSide.allCases) { Text($0.rawValue).tag($0) } }
                Picker("Right", selection: $right) { ForEach(OptionRight.allCases) { Text($0.rawValue).tag($0) } }
                HStack { Text("Strike"); TextField("e.g. 190", text: $strike).keyboardType(.decimalPad) }
                Stepper("Qty: \(qty)", value: $qty, in: 1...100)
                Picker("Type", selection: $orderType) { ForEach(OrderType.allCases) { Text($0.rawValue).tag($0) } }
                if orderType == .limit { HStack { Text("Limit"); TextField("1.00", text: $limitPrice).keyboardType(.decimalPad) } }
                Text("OCC Symbol: \(previewOCC())").font(.footnote).monospaced()
                Button {
                    Task { await place() }
                } label: {
                    if placing { ProgressView() } else { Label("Place Order", systemImage: "paperplane") }
                }
                .buttonStyle(.borderedProminent)
                .disabled(placing)
            }
        }
        .navigationTitle("Options Trade")
        .alert("Order Result", isPresented: Binding(get: { alert != nil }, set: { if !$0 { alert = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(alert ?? "") }
    }
    
    private func previewOCC() -> String {
        let strikeVal = Double(strike) ?? 0
        return occSymbol(underlying: underlying, expiry: expiry, right: right, strike: strikeVal)
    }
    
    private func api() -> AlpacaAPI { AlpacaAPI(key: creds.apiKey, secret: creds.apiSecret, env: creds.environment) }
    
    private func loadContracts() async {
        do {
            let items = try await api().fetchContracts(underlying: underlying, expLTE: expiry)
            contracts = Array(items.prefix(12))
        } catch {
            alert = "Failed to load contracts: \(error.localizedDescription)"
        }
    }
    
    private func place() async {
        placing = true
        defer { placing = false }
        do {
            let occ = previewOCC()
            let limit = Double(limitPrice)
            let result = try await api().placeOptionOrder(symbol: occ, qty: qty, side: side, orderType: orderType, limitPrice: limit)
            alert = "Order \(result.id) submitted for \(result.symbol) — status: \(result.status)"
        } catch {
            alert = error.localizedDescription
        }
    }
}

// MARK: - Notes
/*
 WHAT THIS APP DOES
 - Securely stores Alpaca API key/secret in Keychain
 - Lets you toggle between Paper and Live environments
 - Builds OCC option symbols and submits single-leg orders via /v2/orders
 - (Optional) fetches nearby contracts via /v2/options/contracts
 
 EXTENDING IT
 - Add Positions and Orders tabs using /v2/positions and /v2/orders
 - Add websockets for fills/updates
 - Add Tradier support by implementing an analogous client using OAuth and their /v1/accounts/{id}/orders endpoints
 - Add validation for options approval levels (see Alpaca account config)
 
 IMPORTANT
 - Test in PAPER first. Options carry substantial risk.
 - Never hardcode keys; keep them in Keychain and consider Keychain sharing for multi-target setups.
 */

//#Preview {
//    ContentView()
//}
