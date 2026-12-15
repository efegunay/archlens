# ArchLens

Maps the architecture of a codebase, so you can see what is where, how it connects and what a change touches. First language: Swift. See [PLAN.md](PLAN.md).

```bash
swift run -c release archlens serve ~/MyApp
```

opens the project's map in the browser:

- **Home**: the project in one picture: its apps, programs and shared modules, which uses which, what changed and one tap followed through the code.
- **Map**: every file as a block, as large as its code, grouped by target. Pick a module's name to zoom in. Pick a file to see which files use it and which it uses, and the types and functions in it. "Highlight changes" colors what changed.
- **Screens**: which SwiftUI screen opens which, and how, with the buttons of each.
- **Flows**: pick a button, tap or any function (find it with ⌘K) and follow what runs after it, as a diagram or step by step, to the network, files, settings, the Keychain, processes, other apps and state changes. Steps that only pass a call on are folded, and so are calls where no effect was found. A function also lists who uses it.
- **Changes**: which screens to check first after the last commit and your uncommitted work, and why; then every file that changed or uses a change. The menu on top compares with an older commit. `--since <commit>` and `--working-tree` choose what the page starts with.
- **Tour**: a first look in up to five stops: where the app starts, the modules, the main screens, the most used types, and one tap followed through the code.

A solid line is an exact link, confirmed by the compiler; a dotted one is a best guess by name. The bottom of the sidebar says how many files are up to date with the last build. Places in the code open in Xcode when you pick them.

Reload the page to scan again. Only this Mac can reach the map (`--port`, default 4170), and nothing is written to the project. `--no-open` leaves the browser alone.

`archlens scan ~/MyApp --out out/graph.json` writes the same graph as JSON.

`archlens diff ~/MyApp` prints the same changes: new, changed and deleted code, the screens, code and test files they can affect, and why. Screens are in the order to check them: first the ones whose own code changed, then by how many changes they have or use, then by what that code can do (network, files, keychain). It takes `--since`, `--working-tree` and `--depth` (steps to follow, default 3) like the map, `--language en` for an English summary (default Turkish), and `--out` for JSON. Comments, formatting and moved code do not count as changes. The repository is only read.

`archlens flow ~/MyApp "Add"` prints the Flow of a button as Markdown; without a name it lists the buttons. It also takes `Type.method(_:)`, a bare function name or `File.swift:120`, with `--depth` (default 6), `--language en` and `--out`. Nothing leaves your Mac.

## Claude's explanation

**Explain with Claude** on the Changes page, or `archlens diff --summarize`, lets Claude write what changed, why it may matter, what to check by hand and what is risky. It runs the `claude` command of your Mac with your login, so [Claude Code](https://claude.com/claude-code) must be installed and signed in.

- Nothing is sent until you press the button or pass the flag. Each time uses your Claude plan.
- Sent to Anthropic: the changed lines of changed Swift files with a few lines around them, commit titles, and the names and paths of code, screens and tests that can be affected. "See exactly what is sent" on the page shows the exact text first. Check it for passwords or keys in the changed code.
- `claude` runs without tools, plugins, project files or a saved session.
- At most 60,000 characters of changed lines are sent, smallest files first; the page and the terminal name the files left out.

## Options

`archlens tour ~/MyApp --out tour.md` writes the Tour as Markdown (`--language en` for English). It is made from the map alone: nothing leaves your Mac.

All of them take these options. `--exclude` takes comma separated directory names or paths (default `build,.build,DerivedData`). Hidden directories are always skipped. Use a release build: debug is about 20 times slower.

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

`taps` lists the buttons, tap gestures and controls (`Toggle`, `Slider`, `Picker`... with a `set:` of their own) in a type or function, also those made by the project's own button views. One without a text has a `hint`: what it is, its icon and the first thing it does. `isEntry` marks `@main`, `doc` is the first sentence of its `///` comment. `effects` lists what a type or function does outside the code: `network`, `fileWrite`, `fileRead`, `settings`, `keychain`, `process`, `system` (other apps, clipboard...) and `state` (a property that SwiftUI watches changes).

| Edge | |
|---|---|
| `contains` | same as `parent` |
| `calls` | to a function or written initializer; to the type when its initializer is not written out (or the edge is by name) |
| `references` | a type named in code, a function passed as a value, an extension to its type, an override or implementation to what it overrides |
| `conforms`, `inherits` | between project types only; `inheritedTypes` has the rest |
| `navigates` | sheet, fullScreenCover, popover, navigationDestination, NavigationLink, scenes to their first screen, and `NSHostingView` or `UIHostingController` to theirs |
| `ownsState` | a state wrapper whose type is in the project; `detail` says which (`@Bindable` borrows, it does not own) |

`source` is `index` (resolved by the compiler, `confidence` 1) or `syntax` (read from the text). By name, `confidence` is 0.8 with one visible match and 0.6 when several match and the nearest was taken. Containment is always 1. `otherLines` has the repeated uses of the same connection.

## Limits

- Screens, state and navigation always come from the text. Not found: views behind a helper (`.sheet { detail() }`) and `TabView` tabs.
- A call through a protocol goes to the protocol's method; follow the `override` references to the implementations.
- Using a property or an enum case of a type is not an edge unless the type is named.
- By name only (no index, edited files, inactive `#if` branches): calls through a value (`controller.pair()`) are found only when the type of the value is written nearby; no implicit members, no members of extensions of outside types (`AudioObjectID`) or inherited methods, and overloads that differ only by type can be mixed up.

- "Can be affected" means that a path of uses leads there, not that something breaks. Reading a changed property or state is not followed, and what used deleted code is not listed.
- Changes are always compared with the files as they are now. To see an old commit, check it out in a copy.
- The short summary comes from a template. Claude's explanation can be wrong, and is gone when the page reloads.

- The Tour shows one tap, the one that passes through the most modules and files.

- A Flow shows everything that can run, not what runs each time: conditions are not read. Not followed: closures stored in a property and called later, notifications, delegates called by the system, computed properties and `didSet`. The step before such a gap looks like the end.
- Taps are told apart by line: two buttons on one line share a Flow. `flow.json` also marks steps that changed in the compared commits (`added`, `modified`, or `uses` for direct users of changed code); for the tapped control only its own lines count. A control bound directly to a state (`$on`) and `.onChange` are not listed.
- An index made before the project was moved to another directory does not count. Build once in the new place.
- Network, file and system calls come from a list of common Apple APIs (`SystemCalls.swift`). Anything else, such as a third-party library, is not marked: "no effect found" does not mean that there is none.

## Development

```bash
swift test
```

`scripts/check-page.py` opens every page of a running map in Chrome and reports errors, bad text and overlaps. It uses the page on disk, so no build is needed after an edit, and never reaches Claude or Xcode.

`indexstore-db` is pinned to the Swift release of the installed Xcode: update it and `swift-syntax` together.

`ArchLensCore` has the schema and the `Analyzer` protocol, `SwiftAnalyzer` reads Swift (`FactCollector` per file, `Linker` across files, `ModuleMap` for targets, `IndexReader` and `IndexStoreAnalyzer` for the compiler's index), `archlens` is the CLI and the map (`Web/index.html`, plain HTML built into the binary).
