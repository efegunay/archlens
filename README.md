# ArchLens

Maps the architecture of a codebase, so you can see what is where, how it connects and what a change touches. First language: Swift. See [PLAN.md](PLAN.md).

```bash
swift run -c release archlens serve ~/MyApp
```

opens the project's map in the browser:

- **Files**: every file as a box, as large as its code, grouped by target. Pick a file, type or function to color what uses it (blue) and what it uses (orange), and to list its callers and calls.
- **Screens**: which SwiftUI screen opens which, and how.
- A filled dot is a connection confirmed by the compiler, an empty one is matched by name. Files edited since their last build have a yellow border.

Reload the page to scan again. Only this Mac can reach the map (`--port`, default 4170), and nothing is written to the project. `--no-open` leaves the browser alone.

`archlens scan ~/MyApp --out out/graph.json` writes the same graph as JSON.

Both take these options. `--exclude` takes comma separated directory names or paths (default `build,.build,DerivedData`). Hidden directories are always skipped. Use a release build: debug is about 20 times slower.

## The index

If the project was built with Xcode or SwiftPM, the compiler left an index of what every name means, and ArchLens uses it. It looks in the project's own directories (`build`, `.build`...) and in DerivedData for projects at that path. `--index-store <Index.noindex/DataStore>` picks one instead. ArchLens never builds the project.

With several indexes, each file uses every build newer than its last edit. A file edited since it was last built is matched by name until you build again; the scan lists those files. Without an index everything is matched by name.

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
| `calls` | to a function or written initializer; to the type when its initializer is not written out (or the edge is by name) |
| `references` | a type named in code, a function passed as a value, an extension to its type, an override or implementation to what it overrides |
| `conforms`, `inherits` | between project types only; `inheritedTypes` has the rest |
| `navigates` | sheet, fullScreenCover, popover, navigationDestination, NavigationLink, and scenes to their first screen |
| `ownsState` | a state wrapper whose type is in the project; `detail` says which (`@Bindable` borrows, it does not own) |

`source` is `index` (resolved by the compiler, `confidence` 1) or `syntax` (read from the text). By name, `confidence` is 0.8 with one visible match and 0.6 when several match and the nearest was taken. Containment is always 1.

## Limits

- Screens, state and navigation always come from the text. Not found: views behind a helper (`.sheet { detail() }`) and `TabView` tabs.
- A call through a protocol goes to the protocol's method; follow the `override` references to the implementations.
- Using a property or an enum case of a type is not an edge unless the type is named.
- By name only (no index, edited files, inactive `#if` branches): no calls through a value (`controller.pair()`), implicit members or inherited methods, and overloads that differ only by type can be mixed up.

## Development

```bash
swift test
```

`indexstore-db` is pinned to the Swift release of the installed Xcode: update it and `swift-syntax` together.

`ArchLensCore` has the schema and the `Analyzer` protocol, `SwiftAnalyzer` reads Swift (`FactCollector` per file, `Linker` across files, `ModuleMap` for targets, `IndexReader` and `IndexStoreAnalyzer` for the compiler's index), `archlens` is the CLI and the map (`Web/index.html`, plain HTML built into the binary).
