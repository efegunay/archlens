import ArchLensCore
import Foundation

/// What calls do outside the code, by the library they come from.
enum PythonEffects {
    private static let http: Set<String> = ["requests", "httpx", "aiohttp", "urllib", "urllib3", "curl_cffi", "cloudscraper", "requests_html", "tls_client", "http", "niquests", "pycurl"]
    private static let browsers: Set<String> = ["selenium", "seleniumbase", "playwright", "patchright", "undetected_chromedriver", "nodriver", "zendriver", "pyppeteer", "splinter", "cloakbrowser", "camoufox", "DrissionPage", "selenium_driverless"]
    private static let services: Set<String> = ["boto3", "botocore", "openai", "anthropic", "google", "stripe", "twilio", "slack_sdk", "telegram", "telebot", "discord", "smtplib", "ftplib", "paramiko", "pysftp", "websocket", "websockets", "socket",
                                                "sendgrid", "gspread", "praw", "tweepy", "yfinance", "firebase_admin", "heroku3", "elasticsearch"]
    private static let databases: Set<String> = ["sqlite3", "psycopg2", "psycopg", "pymysql", "MySQLdb", "mysql", "asyncpg", "sqlalchemy", "sqlmodel", "pymongo", "motor", "peewee", "duckdb", "pyodbc", "cx_Oracle", "oracledb", "aiosqlite", "cassandra", "databases", "supabase", "tortoise", "flask_sqlalchemy"]
    private static let gets: Set<String> = ["get", "post", "put", "patch", "delete", "head", "options", "request", "send", "urlopen", "urlretrieve", "stream", "ws_connect"]
    private static let visits: Set<String> = ["get", "goto", "open", "uc_open", "uc_open_with_reconnect", "uc_open_with_tab", "visit", "activate_cdp_mode", "reload", "refresh"]
    private static let calls: Set<String> = ["create", "send", "sendmail", "send_message", "sendall", "connect", "put", "get", "recv", "login", "retrbinary", "storbinary", "open", "open_sftp", "exec_command", "invoke_model", "update", "append_row", "get_all_records", "generate_content", "publish", "index", "search", "download"]
    private static let dbReads: Set<String> = ["filter", "get", "all", "first", "last", "count", "exists", "aggregate", "annotate", "values", "values_list", "exclude", "find", "find_one", "aggregate", "fetchone", "fetchall", "fetchmany", "fetch", "fetchrow", "fetchval", "scalars", "scalar", "query", "select", "raw", "in_bulk", "iterator"]
    private static let dbWrites: Set<String> = ["create", "get_or_create", "update_or_create", "bulk_create", "bulk_update", "delete", "update", "save", "insert_one", "insert_many", "update_one", "update_many", "delete_one", "delete_many", "replace_one", "bulk_write", "add", "add_all", "merge", "commit", "executemany", "insert", "upsert"]

    /// `path` is the call with where it comes from: selenium, webdriver, Chrome, get.
    static func find(_ path: [String]) -> (kind: Effect.Kind, what: String)? {
        guard let root = path.first, let name = path.last, path.count > 1 else { return nil }
        let what = path.filter { $0 != "()" }.suffix(2).joined(separator: ".")
        if http.contains(root), gets.contains(name) { return (.network, "\(root).\(name)") }
        if browsers.contains(root), visits.contains(name) { return (.network, "browser \(what)") }
        // Every call on a client of Amazon's asks Amazon something.
        if root == "boto3" ? path.count > 3 : services.contains(root) && path.count > 2 && calls.contains(name) { return (.network, "\(root) \(what)") }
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
    static func guess(_ chain: [String], usesDjango: Bool) -> (kind: Effect.Kind, what: String)? {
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
        if ["driver", "browser"].contains(holder), name == "get" || name == "goto" || name == "uc_open" || holder == "page" && name == "goto" { return (.network, "browser \(what)") }
        if holder == "page", name == "goto" { return (.network, "browser \(what)") }
        if name.hasPrefix("to_"), ["to_csv", "to_excel", "to_parquet"].contains(name) { return (.fileWrite, what) }
        if ["write_text", "write_bytes"].contains(name) { return (.fileWrite, what) }
        return ["read_text", "read_bytes"].contains(name) ? (.fileRead, what) : nil
    }
}

extension Linker {
    /// Where a name comes from: `driver` made by `webdriver.Chrome()` is selenium, webdriver, Chrome, (). Nil when the source does not say.
    private func origin(_ chain: [String], from: Int?, _ file: Int, depth: Int = 0) -> [String]? {
        guard depth < 6, let name = chain.first else { return nil }
        let facts = files[file], rest = chain.dropFirst()
        func made(_ made: [String]?, _ from: Int?, _ rest: ArraySlice<String>) -> [String]? {
            guard let made, made.first != name else { return nil }
            return origin(made, from: from, file, depth: depth + 1).map { $0 + ["()"] + rest }
        }
        if name == "self", let from, let owner = facts.owner(of: from), let attribute = rest.first {
            return made(facts.declarations[owner].instances[attribute] ?? nil, from, rest.dropFirst())
        }
        var around = from
        while let index = around {
            let declaration = facts.declarations[index]
            if !declaration.isClass, declaration.locals.contains(name) { return made(declaration.instances[name] ?? nil, index, rest) }
            around = declaration.parent
        }
        if let value = facts.instances[name] { return made(value, nil, rest) }
        if let item = imports[file][name] {
            if case .file(let other) = module(item.module, level: item.level, from: file)?.meaning { return item.member.flatMap { origin([$0] + rest, from: nil, other, depth: depth + 1) } }
            return item.level > 0 ? nil : item.module + (item.member.map { [$0] } ?? []) + rest
        }
        return name == "open" && rest.isEmpty && !facts.globals.contains(name) ? ["open"] : nil
    }

    mutating func addEffects() {
        let places = Dictionary(uniqueKeysWithValues: nodes.enumerated().map { ($1.id, $0) })
        let usesDjango = files.contains { $0.imports.contains { ($0.loads ?? $0.module).first == "django" } }
        for (file, facts) in files.enumerated() {
            func place(_ from: Int?) -> Int? { places[from.map { ids[file][$0] } ?? "file:\(facts.path)"] }
            for (from, branches) in facts.branches { if let place = place(from < 0 ? nil : from) { nodes[place].branches = branches } }
            for use in facts.uses where use.isCall {
                var found: (kind: Effect.Kind, what: String)?, isSure = true
                if let path = origin(use.chain, from: use.from, file) {
                    let isWritten = facts.writes.contains(use.line)
                    found = path == ["open"] || path.first == "pathlib" && path.last == "open" ? (isWritten ? .fileWrite : .fileRead, "open") : PythonEffects.find(path)
                }
                if found == nil, let last = use.chain.last, resolve(use.chain, from: use.from, file).map({ if case .declaration = $0.meaning { $0.left.contains("objects") || last == "save" && $0.left.contains("save") } else { true } }) ?? true {
                    (found, isSure) = (PythonEffects.guess(use.chain, usesDjango: usesDjango), use.chain.contains("objects"))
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
