import Foundation

/// A Python program that a command starts.
enum Command: Equatable {
    /// `python -u work.py`
    case file(String)
    /// `python -m shop.work`
    case module(String)
    /// `uvicorn shop.api:app`, `celery -A shop.jobs worker`
    case server(String)
    /// `scrapy crawl shop`
    case spider(String)

    static func find(in text: String) -> [Command] {
        text.matches(of: /(?:^|[\s\/;&|"'(])(?:(?:python[\d.]*w?(?:\.exe)?|py)((?:\s+-[a-zA-Z](?![a-zA-Z]))*)\s+["']?([\w.\/\\\-]+)|scrapy\s+crawl\s+([\w.\-]+)|(?:uvicorn|gunicorn|hypercorn|daphne|granian)\s[^\n;&|]*?([A-Za-z_][\w.]*):\w+|gunicorn\s+([\w.]*wsgi)\b|celery\s[^\n;&|]*?-A\s+([\w.]+))/).compactMap { found in
            if let spider = found.3 { return .spider(String(spider)) }
            if let server = found.4 ?? found.5 ?? found.6 { return .server(String(server)) }
            guard let name = found.2 else { return nil }
            if found.1?.hasSuffix("-m") == true { return .module(String(name)) }
            return name.hasSuffix(".py") ? .file(String(name)) : nil
        } + (text.contains(/^\S+\.py$/) ? [.file(text)] : [])
    }
}

/// A file besides the code that starts a program: a Dockerfile, a crontab, a shell script.
struct Starter {
    var path: String
    var command: Command
    /// `0 5 * * *`
    var schedule: String?

    static func isOne(_ name: String) -> Bool {
        let name = name.lowercased()
        return ["dockerfile", "containerfile", "procfile", "makefile", "crontab"].contains { name.hasPrefix($0) } || [".dockerfile", ".yml", ".yaml", ".sh", ".bash", ".zsh", ".bat", ".cmd", ".ps1", ".service", ".cron"].contains { name.hasSuffix($0) }
            || name.hasPrefix("supervisor") && name.hasSuffix(".conf")
    }

    static func find(in text: String, path: String) -> [Starter] {
        let name = (path as NSString).lastPathComponent.lowercased(), isCron = name.contains("cron") && !name.hasSuffix("ml")
        var text = text.replacing(/(?m)^\s*(#|::|(?i:rem)\s).*$/, with: "")
        var schedule: String?
        if name.hasSuffix(".yml") || name.hasSuffix(".yaml") {
            // GitHub Actions and Kubernetes.
            schedule = text.firstMatch(of: /(?:cron|schedule):\s*["']?((?:[\d*\/,\-A-Z]+[ ]+){4}[\d*\/,\-A-Z]+)/).map { String($0.1) }
            // A command can be a list, one word on each line.
            text.replace(/\n\s+-\s+(?=["']?[\w.\/\-]+["']?\s*(\n|$))/, with: " ")
        }
        return text.split(separator: "\n").flatMap { line -> [Starter] in
            var line = String(line).replacing(/[\[\],"']+/, with: " "), time = schedule
            if isCron, let found = line.firstMatch(of: /^\s*(@\w+|(?:[\d*\/\-A-Za-z]+\s+){4}[\d*\/\-A-Za-z]+)\s/) { (time, line) = (String(found.1), String(line[found.range.upperBound...])) }
            return Command.find(in: line).map { Starter(path: path, command: $0, schedule: time) }
        }
    }
}
