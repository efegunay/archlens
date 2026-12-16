import ArchLensCore
import Foundation

/// What calls do outside the code, by the library they come from.
enum PythonEffects {
    private static let http: Set<String> = ["requests", "httpx", "aiohttp", "urllib", "urllib3", "curl_cffi", "cloudscraper", "requests_html", "tls_client", "http", "niquests", "pycurl", "hrequests", "treq"]
    static let browsers: Set<String> = ["selenium", "seleniumbase", "playwright", "patchright", "undetected_chromedriver", "nodriver", "zendriver", "pyppeteer", "splinter", "cloakbrowser", "camoufox", "DrissionPage", "selenium_driverless", "seleniumwire", "botasaurus", "pydoll", "hrequests"]
    /// Their own names: no library uses them for something else that the code may also use.
    private static let onlyVisits: Set<String> = ["goto", "uc_open", "uc_open_with_reconnect", "uc_open_with_tab", "uc_open_with_disconnect", "activate_cdp_mode", "visit", "go_to", "google_get"]
    private static let services: Set<String> = ["boto3", "botocore", "openai", "anthropic", "google", "stripe", "twilio", "slack_sdk", "telegram", "telebot", "discord", "smtplib", "ftplib", "paramiko", "pysftp", "websocket", "websockets", "socket",
                                                "sendgrid", "gspread", "praw", "tweepy", "yfinance", "firebase_admin", "heroku3", "elasticsearch"]
    private static let databases: Set<String> = ["sqlite3", "psycopg2", "psycopg", "pymysql", "MySQLdb", "mysql", "asyncpg", "sqlalchemy", "sqlmodel", "pymongo", "motor", "peewee", "duckdb", "pyodbc", "cx_Oracle", "oracledb", "aiosqlite", "cassandra", "databases", "supabase", "tortoise", "flask_sqlalchemy"]
    private static let gets: Set<String> = ["get", "post", "put", "patch", "delete", "head", "options", "request", "send", "urlopen", "urlretrieve", "stream", "ws_connect"]
    private static let visits: Set<String> = ["get", "open", "reload", "refresh"]
    /// Calls that give something to work with. `get` on what another call gives looks into an answer: `requests.get(url).headers.get("x")`.
    private static let makers: Set<String> = ["session", "client", "resource", "launch", "launch_persistent_context", "new_page", "new_context", "new_tab", "newPage", "start", "get_tab", "latest_tab", "connect", "query", "filter", "select", "create_client", "create_driver"]
    private static let calls: Set<String> = ["create", "send", "sendmail", "send_message", "sendall", "connect", "put", "get", "recv", "login", "retrbinary", "storbinary", "open", "open_sftp", "exec_command", "invoke_model", "update", "append_row", "get_all_records", "generate_content", "publish", "index", "search", "download"]
    private static let dbReads: Set<String> = ["filter", "get", "all", "first", "last", "count", "exists", "aggregate", "annotate", "values", "values_list", "exclude", "find", "find_one", "aggregate", "fetchone", "fetchall", "fetchmany", "fetch", "fetchrow", "fetchval", "scalars", "scalar", "query", "select", "raw", "in_bulk", "iterator"]
    private static let dbWrites: Set<String> = ["create", "get_or_create", "update_or_create", "bulk_create", "bulk_update", "delete", "update", "save", "insert_one", "insert_many", "update_one", "update_many", "delete_one", "delete_many", "replace_one", "bulk_write", "add", "add_all", "merge", "commit", "executemany", "insert", "upsert"]

    /// A browser, page or tab, and not something that it answered: `driver.get_log("browser")[0].get("level")`.
    private static func isBrowser(_ path: ArraySlice<String>) -> Bool {
        guard let last = path.last(where: { $0 != "()" && $0 != "[]" }) else { return false }
        return path.last == "()" ? last.first?.isUppercase == true || makers.contains(last) || last.contains(/(?i)driver|browser|page|tab$/) : last.contains(/(?i)^(driver|browser|page|pages|.*_tab|tab|tabs|cdp|sb)$/)
    }

    /// `path` is the call with where it comes from: selenium, webdriver, Chrome, get.
    static func find(_ path: [String]) -> (kind: Effect.Kind, what: String)? {
        guard let root = path.first, let name = path.last, path.count > 1 else { return nil }
        let what = path.filter { $0 != "()" && $0 != "[]" }.suffix(2).joined(separator: ".")
        if browsers.contains(root), onlyVisits.contains(name) { return (.network, "browser \(what)") }
        if root == "scrapy" || root == "scrapy_splash" || root == "scrapy_playwright" { return name.hasSuffix("Request") ? (.network, "scrapy.\(name)") : nil }
        if name == "get" || name == "index" || name == "update" || name == "send" {
            let before = path.dropLast(), last = before.lastIndex(of: "()")
            if let last, last > 0, let maker = path[last - 1].first(where: { $0 != "_" }), maker.isLowercase, !makers.contains(path[last - 1]), gets.contains(path[last - 1]) || last == before.count - 1 { return nil }
        }
        if http.contains(root), gets.contains(name) { return (.network, "\(root).\(name)") }
        if browsers.contains(root), visits.contains(name), isBrowser(path.dropLast()) { return (.network, "browser \(what)") }
        // Every call on a client of Amazon's asks Amazon something.
        if root == "boto3" ? path.count > 3 && !path.dropFirst(3).dropLast().contains("()") || path.count > 3 && path.contains("resource") && !["get", "read", "decode"].contains(name) : services.contains(root) && path.count > 2 && calls.contains(name) { return (.network, "\(root) \(what)") }
        if databases.contains(root) {
            if name == "execute" && root != "supabase" || dbReads.contains(name) && name != "all" { return (.database, "read \(what)") }
            return dbWrites.contains(name) ? (.database, "write \(what)") : nil
        }
        // `os.getcwd().replace("a", "b")` is about a text.
        if ["os", "shutil", "subprocess", "asyncio"].contains(root), path.contains("()") { return nil }
        switch (root, name) {
        case ("subprocess", "run"), ("subprocess", "Popen"), ("subprocess", "call"), ("subprocess", "check_call"), ("subprocess", "check_output"), ("os", "system"), ("os", "popen"), ("asyncio", "create_subprocess_exec"), ("asyncio", "create_subprocess_shell"):
            return (.process, what)
        case ("os", "remove"), ("os", "unlink"), ("os", "rmdir"), ("shutil", "rmtree"), ("pathlib", "unlink"), ("pathlib", "rmdir"): return (.fileWrite, "remove \(what)")
        case ("os", "makedirs"), ("os", "mkdir"), ("pathlib", "mkdir"): return (.fileWrite, "mkdir \(what)")
        case ("os", "rename"), ("os", "replace"), ("shutil", "copy"), ("shutil", "copy2"), ("shutil", "copyfile"), ("shutil", "copytree"), ("shutil", "move"), ("pathlib", "write_text"), ("pathlib", "write_bytes"), ("pathlib", "rename"), ("openpyxl", "save"), ("PIL", "save"), ("torch", "save"), ("joblib", "dump"), ("numpy", "save"), ("cv2", "imwrite"), ("matplotlib", "savefig"):
            return (.fileWrite, what)
        case ("pathlib", "read_text"), ("pathlib", "read_bytes"), ("openpyxl", "load_workbook"), ("torch", "load"), ("joblib", "load"), ("numpy", "load"), ("cv2", "imread"): return (.fileRead, what)
        case ("PIL", "open"): return (.fileRead, what)
        case ("pandas", _) where name.hasPrefix("read_"): return name.contains("sql") ? (.database, "read \(what)") : (.fileRead, what)
        case ("pandas", "to_sql"): return (.database, "write \(what)")
        case ("pandas", "to_csv"), ("pandas", "to_excel"), ("pandas", "to_parquet"), ("pandas", "to_json"): return (.fileWrite, what)
        default: return nil
        }
    }

    /// Nothing is known about the value, but its name and what is called on it say enough for a guess.
    static func guess(_ chain: [String], usesDjango: Bool, usesBrowser: Bool) -> (kind: Effect.Kind, what: String)? {
        guard chain.count > 1, let name = chain.last else { return nil }
        let words = chain.filter { $0 != "()" }, what = words.suffix(2).joined(separator: "."), holder = words.dropLast().last ?? ""
        if let manager = chain.firstIndex(where: { $0 == "objects" || $0.hasSuffix("_set") }), manager < chain.count - 1 {
            // `Product.objects.filter(...).delete()` is one use: the last call says what happens.
            let model = manager > 0 && chain[manager] == "objects" ? " of " + chain[manager - 1] : ""
            return dbWrites.contains(name) ? (.database, "write \(what)\(model)") : dbReads.contains(name) ? (.database, "read \(what)\(model)") : nil
        }
        if ["cursor", "cur", "conn", "connection", "db", "session", "engine"].contains(holder) {
            if name == "execute" || name.hasPrefix("fetch") { return (.database, "read \(what)") }
            if ["commit", "executemany", "add", "add_all"].contains(name) { return (.database, "write \(what)") }
        }
        if usesDjango, name == "save", !["form", "image", "img", "wb", "workbook", "plt", "fig"].contains(holder) { return (.database, "write \(what)") }
        let last = holder.split(separator: "_").last.map(String.init) ?? holder
        if ["driver", "browser", "drv"].contains(last), name == "get" || onlyVisits.contains(name) { return (.network, "browser \(what)") }
        if ["page", "tab", "popup"].contains(last), name == "goto" { return (.network, "browser \(what)") }
        if usesBrowser, onlyVisits.contains(name) || ["sb", "tab", "page"].contains(last) && name == "get" { return (.network, "browser \(what)") }
        if name.hasPrefix("to_"), ["to_csv", "to_excel", "to_parquet"].contains(name) { return (.fileWrite, what) }
        if ["write_text", "write_bytes"].contains(name) { return (.fileWrite, what) }
        return ["read_text", "read_bytes"].contains(name) ? (.fileRead, what) : nil
    }
}

extension Linker {
    private func usesBrowser(_ facts: FileFacts) -> Bool { facts.imports.contains { PythonEffects.browsers.contains(($0.loads ?? $0.module).first ?? "") } }

    mutating func addEffects() {
        let places = Dictionary(uniqueKeysWithValues: nodes.enumerated().map { ($1.id, $0) })
        let usesDjango = files.contains { $0.imports.contains { ($0.loads ?? $0.module).first == "django" } }
        for (file, facts) in files.enumerated() {
            let usesBrowser = usesBrowser(facts)
            func place(_ from: Int?) -> Int? { places[from.map { ids[file][$0] } ?? "file:\(facts.path)"] }
            for (from, branches) in facts.branches { if let place = place(from < 0 ? nil : from) { nodes[place].branches = branches } }
            for use in facts.uses where use.isCall {
                var found: (kind: Effect.Kind, what: String)?, isSure = true
                let target = resolve(use.chain, from: use.from, file)
                var path = use.chain == ["open"] && target == nil ? ["open"] : []
                if let target, case .outside(let origin) = target.meaning { (path, isSure) = (origin, target.isSure) }
                if !path.isEmpty {
                    let isWritten = facts.writes.contains(use.line)
                    found = path == ["open"] || path.first == "pathlib" && path.last == "open" ? (isWritten ? .fileWrite : .fileRead, "open") : PythonEffects.find(path)
                }
                if found == nil, let last = use.chain.last, target.map({ if case .declaration = $0.meaning { $0.left.contains("objects") || last == "save" && $0.left.contains("save") } else { true } }) ?? true {
                    (found, isSure) = (PythonEffects.guess(use.chain, usesDjango: usesDjango, usesBrowser: usesBrowser), use.chain.contains("objects"))
                }
                guard let found, let place = place(use.from) else { continue }
                nodes[place].effects = (nodes[place].effects ?? []) + [Effect(kind: found.kind, what: found.what, line: use.line, source: isSure ? .index : .syntax)]
            }
        }
        for queue in queues {
            for (uses, word) in [(queue.writers, "put"), (queue.readers, "take")] {
                for use in uses {
                    // A task does not take itself out: its worker does.
                    guard let place = places[use.id], word == "put" || nodes[place].triggers?.contains(where: { $0.event == "task" }) != true else { continue }
                    nodes[place].effects = (nodes[place].effects ?? []) + [Effect(kind: .queue, what: "\(word) \(queue.name)", line: use.line, source: use.confirmed ? .index : .syntax)]
                }
            }
        }
    }
}
