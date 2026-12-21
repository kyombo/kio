import SwiftUI

struct AppError: LocalizedError {
    let text: String
    var errorDescription: String? { text }
}

struct PickRow: Identifiable {
    let id = UUID()
    var match: String, kickoff: String, score: String
    var p: [Double]
    var why: String
    var top: Double { p.max() ?? 0 }
    var confidence: String { top >= 55 ? "High" : (top >= 42 ? "Medium" : "Low") }
}

private enum Finder {
    struct Matches: Decodable { let matches: [Match] }
    struct Match: Decodable { let status: String; let utcDate: String; let homeTeam, awayTeam: Side }
    struct Side: Decodable { let id: Int?; let name: String?; let shortName: String? }

    static func day(_ offset: Int) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date().addingTimeInterval(Double(offset) * 86400))
    }

    static func codes(_ text: String) -> [String] {
        let map = [("premier league", "PL"), ("epl", "PL"), ("la liga", "PD"), ("laliga", "PD"), ("serie a", "SA"), ("bundesliga", "BL1"),
                   ("ligue 1", "FL1"), ("champions", "CL"), ("eredivisie", "DED"), ("primeira", "PPL"), ("championship", "ELC")]
        var res: [String] = []
        for part in text.lowercased().split(separator: ",") {
            if let hit = map.first(where: { part.contains($0.0) }), !res.contains(hit.1) { res.append(hit.1) }
        }
        return res
    }

    static func statistics(_ leagues: String, days: Int, key: String) async throws -> [PickRow] {
        let list = codes(leagues)
        if list.isEmpty { throw AppError(text: "Try: Premier League, La Liga, Serie A, Bundesliga, Ligue 1, Champions League.") }
        var out: [PickRow] = []
        for (n, code) in list.enumerated() {
            if n > 0 && n % 4 == 0 { try await Task.sleep(nanoseconds: 7_000_000_000) }
            let fx: Matches = try await FootballData.get("/competitions/\(code)/matches?dateFrom=\(day(0))&dateTo=\(day(days - 1))", key)
            let coming = fx.matches.filter { $0.status == "SCHEDULED" || $0.status == "TIMED" }
            if coming.isEmpty { continue }
            let table = try await FootballData.table(code, key)
            for m in coming {
                guard let h = table.first(where: { $0.id == m.homeTeam.id }), let a = table.first(where: { $0.id == m.awayTeam.id }) else { continue }
                let r = FootballData.predict(h, a)
                out.append(PickRow(match: "\(m.homeTeam.shortName ?? m.homeTeam.name ?? "?") vs \(m.awayTeam.shortName ?? m.awayTeam.name ?? "?")",
                                   kickoff: m.utcDate.replacingOccurrences(of: "T", with: " ").replacingOccurrences(of: ":00Z", with: " UTC"),
                                   score: r.score, p: r.p.map { $0 * 100 }, why: "Table stats only: no injuries or line-ups."))
            }
        }
        return out
    }

    static func claude(_ leagues: String, days: Int, key: String) async throws -> [PickRow] {
        let system = "You are a careful football analyst. Use web search to find REAL upcoming fixtures in the date window, then check form, injuries and home advantage. Never invent matches. Give honest probabilities adding to 100. Reply with ONLY a JSON array of at most 8 objects: {\"match\":\"Home vs Away\",\"kickoff\":\"YYYY-MM-DD HH:MM UTC\",\"score\":\"2:1\",\"homeWin\":45,\"draw\":27,\"awayWin\":28,\"why\":\"one short sentence\"}."
        let body: [String: Any] = [
            "model": "claude-sonnet-5-5", "max_tokens": 3000, "system": system,
            "messages": [["role": "user", "content": "Today is \(day(0)) (UTC). Leagues: \(leagues). Window: \(day(0)) to \(day(days - 1))."]],
            "tools": [["type": "web_search_20250305", "name": "web_search", "max_uses": 6] as [String: Any]]
        ]
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!, timeoutInterval: 180)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(key, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = root["content"] as? [[String: Any]] else { throw AppError(text: "Claude returned an error. Check the Anthropic key and credit.") }
        let text = content.compactMap { $0["text"] as? String }.joined(separator: "\n")
        guard let a = text.range(of: "\\[\\s*\\{", options: .regularExpression), let b = text.range(of: "\\}\\s*\\]", options: [.regularExpression, .backwards]),
              a.lowerBound < b.upperBound,
              let arr = try? JSONSerialization.jsonObject(with: Data(String(text[a.lowerBound..<b.upperBound]).utf8)) as? [[String: Any]] else { return [] }
        return arr.compactMap { d in
            let p = ["homeWin", "draw", "awayWin"].map { (d[$0] as? NSNumber)?.doubleValue ?? 0 }
            let sum = p.reduce(0, +)
            guard let match = d["match"] as? String, sum > 0 else { return nil }
            return PickRow(match: match, kickoff: d["kickoff"] as? String ?? "", score: d["score"] as? String ?? "",
                           p: p.map { $0 * 100 / sum }, why: d["why"] as? String ?? "")
        }
    }
}

struct AIPicksView: View {
    @EnvironmentObject var store: Store
    @AppStorage("footballDataKey") private var footballKey = ""
    @AppStorage("anthropicKey") private var anthropicKey = ""
    @State private var leagues = "Premier League, La Liga, Serie A, Champions League"
    @State private var useClaude = false
    @State private var days = 3
    @State private var busy = false
    @State private var status = "Predictions are estimates, never certain."
    @State private var rows: [PickRow] = []

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("Leagues", text: $leagues)
                    Picker("Method", selection: $useClaude) {
                        Text("Statistics model").tag(false)
                        Text("Claude AI").tag(true)
                    }.pickerStyle(.segmented)
                    Picker("Period", selection: $days) {
                        Text("Today").tag(1)
                        Text("Today and tomorrow").tag(2)
                        Text("Next 3 days").tag(3)
                        Text("Next 7 days").tag(7)
                    }
                    Button(busy ? "Working…" : "Find matches") { Task { await find() } }.disabled(busy)
                    Text(status).font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(rows) { r in
                    Section {
                        HStack { Text(r.match).fontWeight(.bold); Spacer(); Text(r.confidence).font(.caption).foregroundColor(Theme.emerald) }
                        Text("\(r.kickoff) · likely \(r.score)").font(.caption)
                        Text(r.why).font(.footnote).foregroundStyle(.secondary)
                        HStack {
                            ForEach(0..<3, id: \.self) { i in
                                Button("\(["Home", "Draw", "Away"][i]) \(Int(r.p[i].rounded()))%") {
                                    store.pendingChance = r.p[i]
                                    store.selectedTab = 3
                                }
                                .buttonStyle(.bordered).font(.caption).frame(maxWidth: .infinity)
                            }
                        }
                    }
                }
                Text("18+ only. Bet only what you can afford to lose.").font(.caption2)
            }
            .navigationTitle("AI picks")
        }
    }

    private func find() async {
        let key = (useClaude ? anthropicKey : footballKey).trimmingCharacters(in: .whitespaces)
        if key.isEmpty { status = "Add the \(useClaude ? "Anthropic" : "football-data.org") key in Settings first."; return }
        busy = true
        rows = []
        status = "Searching… this can take a minute."
        do {
            let found = try await useClaude ? Finder.claude(leagues, days: days, key: key) : Finder.statistics(leagues, days: days, key: key)
            rows = found.sorted { $0.top > $1.top }
            status = rows.isEmpty ? "No matches found." : "Found \(rows.count), most confident first."
        } catch {
            status = error.localizedDescription
        }
        busy = false
    }
}
