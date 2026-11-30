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
        guard let url = Settings.shared.url(path: "/search", query: [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "limit", value: "1"),
            URLQueryItem(name: "total", value: "1"),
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
