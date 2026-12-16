import ArchLensCore
import SwiftSyntax

/// Calls into databases and network libraries that are not Apple's system calls. Told by the import and the shape of the call, so always a guess.
/// shortcut: the common libraries only, add a case when a project uses another one.
enum LibraryCalls {
    private static let http: Set<String> = ["get", "post", "put", "patch", "delete", "send", "execute"]
    private static let fetches: Set<String> = ["fetchAll", "fetchOne", "fetchCount", "fetchCursor", "fetchSet"]

    static func effect(_ call: FunctionCallExprSyntax, imports: Set<String>, line: Int) -> Effect? {
        func uses(_ names: String...) -> Bool { imports.contains { module in names.contains { module.hasPrefix($0) } } }
        func effect(_ kind: Effect.Kind, _ what: String) -> Effect { Effect(kind: kind, what: what, line: line, source: .syntax) }
        if let free = call.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text {
            return free == "sqlite3_exec" ? effect(.database, "write \(free)") : free.hasPrefix("sqlite3_prepare") ? effect(.database, "read \(free)") : nil
        }
        guard let member = call.calledExpression.as(MemberAccessExprSyntax.self) else { return nil }
        let name = member.declName.baseName.text, chain = member.base.flatMap { FactCollector.chain($0) }, holder = chain?.last ?? "", label = call.arguments.first?.label?.text
        // `Todo.query(on: db)`: the model says what is read.
        let model = holder.first?.isUppercase == true && holder != "Self" ? " of \(holder)" : ""
        func database(_ way: String) -> Effect { effect(.database, "\(way) \(holder.isEmpty ? "" : holder + ".")\(name)\(model)") }
        /// `save(db)`, `save(on: db)`: without it, `insert` and `delete` are calls like any other.
        func takes(_ names: Set<String>) -> Bool { call.arguments.contains { FactCollector.chain($0.expression)?.contains { names.contains($0.lowercased()) } == true } }

        if uses("Fluent", "HummingbirdFluent"), label == "on" || name == "find" && call.arguments.contains(where: { $0.label?.text == "on" }) {
            if ["query", "find"].contains(name) { return database("read") }
            if ["save", "create", "update", "delete", "restore"].contains(name) { return database("write") }
        }
        if uses("GRDB") {
            if fetches.contains(name), takes(["db", "database"]) { return database("read") }
            if ["insert", "update", "save", "upsert", "delete", "deleteAll", "updateAll", "deleteOne"].contains(name), takes(["db", "database"]) || name == "execute" { return database("write") }
            if name == "execute", label == "sql" { return database("write") }
        }
        if uses("CoreData", "SwiftData"), holder.lowercased().hasSuffix("context") || holder.lowercased().hasSuffix("moc") {
            if ["fetch", "fetchCount", "count"].contains(name) { return database("read") }
            if ["save", "insert", "delete", "execute"].contains(name) { return database("write") }
        }
        if uses("RealmSwift"), holder.lowercased().hasSuffix("realm") {
            if name == "objects" || name == "object" { return database("read") }
            if ["write", "add", "delete", "create", "deleteAll"].contains(name) { return database("write") }
        }
        if uses("Postgres", "MySQL", "SQLKit", "SQLite"), ["query", "raw"].contains(name), holder.lowercased().contains(/(db|database|client|connection|sql|pool)$/) { return database("read") }
        if uses("Alamofire"), ["AF", "session", "Session"].contains(holder), ["request", "upload", "download", "streamRequest"].contains(name) { return effect(.network, "Alamofire.\(name)") }
        if uses("Vapor", "AsyncHTTPClient", "HummingbirdClient"), http.contains(name), holder == "client" || holder.lowercased() == "httpclient" { return effect(.network, "HTTPClient.\(name)") }
        return nil
    }
}
