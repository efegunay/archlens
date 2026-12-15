# ArchLens

Maps the architecture of a codebase, so you can see what is where, how it connects and what a change touches. First language: Swift. See [PLAN.md](PLAN.md).

This is the first prototype: a CLI that reads Swift source and writes a graph as JSON. The scanned project does not have to build, and nothing is written to it.

```bash
swift run -c release archlens scan ~/MyApp --out out/graph.json
```

`--exclude` takes comma separated directory names or paths (default `build,.build,DerivedData`). Hidden directories are always skipped. Use a release build: debug is about 20 times slower.

## The graph

| Node | |
|---|---|
| `module` | Xcode or SwiftPM target, or the directory when no target claims a file |
| `file` | |
| `type` | struct, class, enum, protocol, actor, extension (see `declaration`) |
| `screen` | any SwiftUI `View`, small components included; `state` lists its property wrappers |
| `function` | methods, initializers, free functions |

| Edge | |
|---|---|
| `contains` | same as `parent` |
| `calls` | to a function, or to a type for `Type(...)` |
| `references` | a type named in code; an extension to its type |
| `conforms`, `inherits` | between project types only; `inheritedTypes` has the rest |
| `navigates` | sheet, fullScreenCover, popover, navigationDestination, NavigationLink, and scenes to their first screen |
| `ownsState` | a state wrapper whose type is in the project; `detail` says which (`@Bindable` borrows, it does not own) |

`confidence` is 1 for containment, 0.8 for a name with one visible match, 0.6 when several match and the nearest was taken.

## Limits

Names are matched by spelling and scope, without the compiler. Not found: calls through a value (`controller.pair()`), implicit members (`.make()`), functions passed as values, inherited and protocol extension methods, views behind a helper (`.sheet { detail() }`), `TabView` tabs. Overloads that differ only by type can be mixed up. An Index Store analyzer (`Analyzer` protocol in `ArchLensCore`) is meant to fix these.

## Development

```bash
swift test
```

`ArchLensCore` has the schema and the `Analyzer` protocol, `SwiftAnalyzer` reads Swift (`FactCollector` per file, `Linker` across files, `ModuleMap` for targets), `archlens` is the CLI.
