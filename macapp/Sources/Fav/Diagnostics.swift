import Foundation

func favLog(_ message: String) {
    FileHandle.standardError.write(Data(("[fav] " + message + "\n").utf8))
}

enum SelfTest {
    static func run(query: String) -> Int32 {
        let settings = Settings.shared
        // the same adoption the Settings button does, so a 403 can be traced
        // to a missing share file, a denied volume or a stale token
        print("share: \(settings.sharePath) · \(settings.adoptPublishedSettings())")
        guard let url = settings.searchURL(for: query) else {
            print("bad url from settings \(settings.host):\(settings.port)")
            return 1
        }
        let token = settings.token.isEmpty ? "none" : "\(settings.token.count) chars"
        print("token: \(token)")
        print("GET \(url.absoluteString)")
        let semaphore = DispatchSemaphore(value: 0)
        var code: Int32 = 2
        var request = URLRequest(url: url)
        settings.applyToken(to: &request)
        settings.session.dataTask(with: request) { data, response, error in
            if let error { print("error: \(error.localizedDescription)") }
            if let http = response as? HTTPURLResponse { print("status: \(http.statusCode)") }
            if let data, let text = String(data: data.prefix(240), encoding: .utf8) {
                print("body: \(text)")
                code = 0
            }
            semaphore.signal()
        }.resume()
        _ = semaphore.wait(timeout: .now() + 20)
        return code
    }
}

/// `--libtest`: compare the local replica's match counts with the server's
/// exact counts, so the two search implementations cannot drift apart.
enum LibraryTest {
    static func run(queries: [String] = [
        "report", "a", "invoice", "IMG_", "dmg", "pdf", "2024", "报告", "报",
        "^IMG", "dmg$", "ext:pdf", "is:dir", "report ext:pdf", "zzyyx",
        "is:file", "ext:.PDF", "会议", "^报告", "jpg is:file", "Copy", "copy",
        "in:proxy", "in:proxy report", "report in:proxy", "in:/Volumes/data/tools",
        "in:CERTS ext:crt", "is:dir in:proxy", "in:no-such-folder-xyz",
        "in:\"MSI Afterburner\"", "in:\"MSI Afterburner\" is:dir",
        "in:\"documents/webscrapbook\"",
        "report | invoice", "report !draft", "!folder:", "folder:",
        "ext:pdf;docx;jpg", "ext:dmg;iso;pkg", "*.pdf", "IMG_*", "*report*",
        "\"report\"", "\"report.pdf\"", "size:>1gb", "size:<1kb", "size:>0b !folder:",
        "dm:today", "dm:thisweek", "dm:lastmonth", "dm:>2020-01-01",
        "regex:^IMG", "regex:report.*pdf", "case:IMG_", "case:img_",
        "path:proxy", "proxy/ report", "pic:", "doc:", "exe:", "video:", "audio:",
        "is:file !ext:pdf !folder:", "a | zzyyx", "foo/ | report ext:pdf",
    ]) -> Int32 {
        Library.shared.start()
        guard wait(until: { Library.shared.ready }, timeout: 120) else {
            print("library did not load")
            return 1
        }
        print("library ready: \(Library.shared.entries.formatted()) entries")

        var failures = 0
        print(String(format: "%-22@ %10@ %10@ %8@", "query" as NSString, "local" as NSString,
                     "server" as NSString, "ms" as NSString))
        for query in queries {
            let local = search(query)
            let server = serverTotal(query)
            let mark = local == server ? "ok" : "MISMATCH"
            print(String(format: "%-22@ %10d %10d %8.1f  %@", query as NSString, local,
                         server, localMs, mark as NSString))
            if local != server { failures += 1 }
        }
        print(failures == 0 ? "PASS" : "FAIL (\(failures) mismatches)")
        return failures == 0 ? 0 : 1
    }

    private static var localMs: Double = 0
    private static var localHits = 0

    private static func search(_ query: String) -> Int {
        localHits = -1
        Library.shared.search(query, limit: 0) { hits, elapsed in
            localHits = hits.count
            localMs = elapsed
        }
        _ = wait(until: { localHits >= 0 }, timeout: 60)
        return max(localHits, 0)
    }

    private static func serverTotal(_ query: String) -> Int {
        let tz = TimeZone.current.secondsFromGMT() / 60
        guard let url = Settings.shared.url(path: "/search", query: [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "limit", value: "1"),
            URLQueryItem(name: "total", value: "1"),
            URLQueryItem(name: "tz", value: String(tz)),
        ]) else { return -1 }
        var request = URLRequest(url: url)
        Settings.shared.applyToken(to: &request)
        var total = -1
        Settings.shared.session.dataTask(with: request) { data, _, _ in
            guard let data,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return }
            total = object["total"] as? Int ?? object["count"] as? Int ?? -1
        }.resume()
        _ = wait(until: { total >= 0 }, timeout: 60)
        return total
    }

    private static func wait(until condition: () -> Bool, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }
}

/// `--synctest <query> <seconds>`: watch one query while the share changes.
enum SyncTest {
    static func run(query: String, seconds: Double) -> Int32 {
        Library.shared.start()
        Library.shared.setVisible(true)  // as if the window were open
        guard Pump.wait(until: { Library.shared.ready }, timeout: 120) else {
            print("library did not load")
            return 1
        }
        let started = Date()
        var tick = 0
        while Date().timeIntervalSince(started) < seconds {
            var count = -1
            var elapsed = 0.0
            Library.shared.search(query, limit: 0) { hits, ms in
                count = hits.count
                elapsed = ms
            }
            _ = Pump.wait(until: { count >= 0 }, timeout: 30)
            let at = Int(Date().timeIntervalSince(started))
            if at != tick || tick == 0 {
                tick = at
                print(String(format: "t=%3ds count=%d seq=%d %.1fms | %@", at, count,
                             Library.shared.seq, elapsed, Library.shared.syncNote))
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return 0
    }
}

enum Pump {
    static func wait(until condition: () -> Bool, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }
}

/// `--bench <query> [n]`: raw local scan timings, no UI involved.
enum Bench {
    static func run(queries: [String], repeats: Int) -> Int32 {
        Library.shared.start()
        guard Pump.wait(until: { Library.shared.ready }, timeout: 120) else {
            print("library did not load")
            return 1
        }
        for query in queries {
            var samples: [Double] = []
            var count = 0
            var sample: [UInt32] = []
            for _ in 0..<repeats {
                var done = false
                var elapsed = 0.0
                Library.shared.search(query, limit: 0) { ids, ms in
                    count = ids.count
                    elapsed = ms
                    sample = Array(ids.prefix(6))
                    done = true
                }
                _ = Pump.wait(until: { done }, timeout: 30)
                samples.append(elapsed)
            }
            samples.sort()
            print(String(format: "%-14@ %7d hits   min %5.1f ms  median %5.1f ms  max %5.1f ms",
                         query as NSString, count, samples.first ?? 0,
                         samples[samples.count / 2], samples.last ?? 0))
            for slot in sample {
                if let row = Library.shared.describe(slot) { print("    \(row.path)") }
            }
        }
        return 0
    }
}


/// `--scopetest`: checks the query built for Finder's "Search in Fav".
enum FinderScopeTest {
    static func run() -> Int32 {
        let cases: [(path: String, macRoot: String, expected: String, mask: UInt8, scope: String?)] = [
            ("/Volumes/data/Downloads", "/Volumes/data", "smb: in:\"Downloads\" ", 1, "downloads"),
            ("/Volumes/data", "/Volumes/data", "smb: ", 1, nil),
            ("/Volumes/data/", "/Volumes/data/", "smb: ", 1, nil),
            ("/Volumes/data/drivers/tools", "/Volumes/data", "smb: in:\"drivers/tools\" ", 1, "drivers/tools"),
            ("/Users/max/Downloads", "/Volumes/data", "local: in:\"/Users/max/Downloads\" ", 2, "users/max/downloads"),
            ("/Applications/Utilities", "/Volumes/data", "local: in:\"/Applications/Utilities\" ", 2, "applications/utilities"),
            ("/", "/Volumes/data", "local: ", 2, nil),
            ("/Volumes/data-old/Downloads", "/Volumes/data", "local: in:\"/Volumes/data-old/Downloads\" ", 2, "volumes/data-old/downloads"),
        ]
        var failures = 0
        for item in cases {
            let actual = FinderScope.query(for: item.path, macRoot: item.macRoot)
            let parsed = Replica.parse(actual)
            let scopeText = parsed.groups
                .flatMap { $0 }
                .compactMap { clause -> String? in
                    guard case .scope(let needle) = clause.predicate else { return nil }
                    return String(decoding: needle, as: UTF8.self)
                }
                .first
            let ok = actual == item.expected
                && parsed.sourceMask == item.mask && scopeText == item.scope
            if !ok {
                failures += 1
                print("FAIL \(item.path): got \(actual.debugDescription) mask=\(parsed.sourceMask) scope=\(scopeText ?? "nil") expected \(item.expected.debugDescription) mask=\(item.mask) scope=\(item.scope ?? "nil")")
            }
        }
        print(failures == 0 ? "scopetest: PASS" : "scopetest: FAIL (\(failures))")
        return failures == 0 ? 0 : 1
    }
}

/// `--qtest <snapshot> <query>...`: run queries against a snapshot file with
/// no server involved (used to check the local parser against the server's).
enum QueryTest {
    static func run(path: String, queries: [String]) -> Int32 {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            print("cannot read \(path)")
            return 1
        }
        let replica = Replica()
        do {
            try replica.load(data)
        } catch {
            print("load error: \(error.localizedDescription)")
            return 1
        }
        replica.compact()
        print("entries: \(replica.count)")
        for query in queries {
            let started = CFAbsoluteTimeGetCurrent()
            let hits = replica.search(query, limit: 0)
            let ms = (CFAbsoluteTimeGetCurrent() - started) * 1000
            print(String(format: "%@ -> %d (%.1f ms)", query as NSString, hits.count, ms))
            for slot in hits.prefix(8) {
                if let row = replica.describe(slot) {
                    print("    \(row.name)  [\(row.folder)] size=\(row.size)")
                }
            }
        }
        return 0
    }
}


/// `--qsort <snapshot> <query>`: print the leading rows for each sort key in
/// both directions (checks sorting without a server or window).
enum QuerySortTest {
    static func run(path: String, query: String) -> Int32 {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return 1 }
        let replica = Replica()
        do { try replica.load(data) } catch { print("load error: \(error)"); return 1 }
        replica.compact()
        let hits = replica.search(query, limit: 0)
        print("hits:", hits.count)
        for key in Replica.SortKey.allCases {
            for ascending in [true, false] {
                let started = CFAbsoluteTimeGetCurrent()
                let sorted = replica.sorted(hits, by: key, ascending: ascending)
                let ms = (CFAbsoluteTimeGetCurrent() - started) * 1000
                let names = sorted.prefix(5).compactMap { replica.describe($0) }.map { row in
                    key == .size ? "\(row.name)(\(row.size))" : (key == .mtime ? "\(row.name)(\(row.mtimeNs))" : row.name)
                }
                print(String(format: "%@ %@ %.1f ms: %@", key.rawValue, ascending ? "asc" : "desc", ms, names.joined(separator: " | ") as NSString))
            }
        }
        return 0
    }
}
