import ArchLensCore
import Foundation

/// What a project is written in: what most of its files are.
/// shortcut: one language a project; link both when a project with two needs it.
enum Language {
    case swift, python

    init(of root: URL, excluding: Set<String>) {
        var swift = 0, python = 0
        let walker = FileManager.default.enumerator(atPath: root.path)
        while let path = walker?.nextObject() as? String {
            let name = (path as NSString).lastPathComponent
            if walker?.fileAttributes?[.type] as? FileAttributeType == .typeDirectory {
                if name.hasPrefix(".") || excluding.contains(name) || excluding.contains(path) || ["node_modules", "site-packages"].contains(name) { walker?.skipDescendants() }
            } else if [".swift", ".m", ".mm"].contains(where: name.hasSuffix) { swift += 1 } else if name.hasSuffix(".py") || name.hasSuffix(".ipynb") { python += 1 }
        }
        self = python > swift ? .python : .swift
    }
}
