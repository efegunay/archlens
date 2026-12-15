import Foundation
import SwiftParser
import SwiftSyntax

/// Which target each file belongs to, read from Package.swift and .xcodeproj files.
struct ModuleMap {
    private var files: [String: String] = [:]
    private var directories: [String: String] = [:]

    /// `manifests` and `projects` are relative to `root`.
    init(root: URL, manifests: [String], projects: [String]) throws {
        for manifest in manifests {
            let source = String(decoding: try Data(contentsOf: root.appending(path: manifest)), as: UTF8.self)
            addPackage(source: source, directory: (manifest as NSString).deletingLastPathComponent)
        }
        for project in projects {
            // A project that is not generated yet (XcodeGen) or is broken falls back to directories.
            guard let data = try? Data(contentsOf: root.appending(path: project + "/project.pbxproj")),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            else { continue }
            addProject(plist, directory: (project as NSString).deletingLastPathComponent)
        }
    }

    /// The target of `path`, or its directory when no target claims it.
    func module(of path: String) -> String {
        if let target = files[path] { return target }
        var directory = (path as NSString).deletingLastPathComponent
        let fallback = directory.isEmpty ? "(root)" : directory
        while !directory.isEmpty {
            if let target = directories[directory] { return target }
            directory = (directory as NSString).deletingLastPathComponent
        }
        return fallback
    }

    mutating func addPackage(source: String, directory: String) {
        let finder = PackageTargetFinder(viewMode: .sourceAccurate)
        finder.walk(Parser.parse(source: source))
        for target in finder.targets { directories[Self.join(directory, target.path)] = target.name }
    }

    mutating func addProject(_ plist: [String: Any], directory: String) {
        guard let objects = plist["objects"] as? [String: [String: Any]],
              let project = objects.values.first(where: { $0["isa"] as? String == "PBXProject" }) else { return }

        var paths: [String: String] = [:]
        func resolve(_ id: String, base: String) {
            guard paths[id] == nil, let object = objects[id] else { return }
            let path = object["path"] as? String ?? ""
            switch object["sourceTree"] as? String {
            case "<group>": paths[id] = Self.join(base, path)
            case "SOURCE_ROOT": paths[id] = Self.join(directory, path)
            default: return     // SDK, build products, absolute: not in the source tree.
            }
            for child in object["children"] as? [String] ?? [] { resolve(child, base: paths[id]!) }
        }
        if let main = project["mainGroup"] as? String { resolve(main, base: directory) }

        // shortcut: a file in several targets goes to the first one, until nodes can have many modules.
        for id in project["targets"] as? [String] ?? [] {
            guard let target = objects[id], let name = target["name"] as? String else { continue }
            // shortcut: membership exceptions are ignored, read them if a synchronized folder is split.
            for group in target["fileSystemSynchronizedGroups"] as? [String] ?? [] {
                if let path = paths[group], directories[path] == nil { directories[path] = name }
            }
            for phase in (target["buildPhases"] as? [String] ?? []).compactMap({ objects[$0] })
            where phase["isa"] as? String == "PBXSourcesBuildPhase" {
                for file in (phase["files"] as? [String] ?? []).compactMap({ objects[$0]?["fileRef"] as? String }) {
                    if let path = paths[file], files[path] == nil { files[path] = name }
                }
            }
        }
    }

    /// Joins relative paths and resolves `.` and `..`.
    private static func join(_ base: String, _ path: String) -> String {
        var parts: [Substring] = []
        for part in (base + "/" + path).split(separator: "/") where part != "." {
            if part == "..", let last = parts.last, last != ".." { parts.removeLast() } else { parts.append(part) }
        }
        return parts.joined(separator: "/")
    }
}

private final class PackageTargetFinder: SyntaxVisitor {
    var targets: [(name: String, path: String)] = []

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        guard let kind = node.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text,
              ["target", "executableTarget", "testTarget", "macro", "plugin"].contains(kind),
              let name = string(node, "name") else { return .visitChildren }
        let parent = ["testTarget": "Tests", "plugin": "Plugins"][kind] ?? "Sources"
        targets.append((name, string(node, "path") ?? "\(parent)/\(name)"))
        return .skipChildren    // `.target(name:)` inside is a dependency.
    }

    private func string(_ call: FunctionCallExprSyntax, _ label: String) -> String? {
        call.arguments.first { $0.label?.text == label }?
            .expression.as(StringLiteralExprSyntax.self)?.representedLiteralValue
    }
}
