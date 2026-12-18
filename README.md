# ArchLens

Maps the architecture of a codebase, so you can see what is where, how it connects and what a change touches. Languages: Swift and Python (see [Python](#python)). See [PLAN.md](PLAN.md).

## Install

```bash
brew install efegunay/tap/archlens
```

Needs a Mac with Apple silicon and macOS 26 or later. Then, in the folder of a project:

```bash
archlens serve
```

This opens the project in the browser, for someone who does not read code. Every page answers one question in plain words; names from the code are small and grey, and the code itself is behind "Show the code".

- **The intro**: once for each project, scrolling zooms out from one line of its code to its whole map. Press ArchLens, at the top of the list of pages, to see it again.
- **What is this app?**: two sentences from the project's readme, one picture, and where to go next.
- **How it works**: the big parts in layers (what you see, what it does, what it talks to, what is shared), a column per app. Blue is the main way from a tap to its result. Pick a part to look inside. "All files, as a map" shows every file as a block, as large as its code.
- **What you can see**: which screen opens which, and how, with the buttons of each.
- **What happens when…**: pick a button, or any action with ⌘K, and follow it in numbered steps with what each one does outside the code. "Who asks whom" draws the same as a UML sequence diagram, "Show the code" lists every call.
- **What did AI change?**: what could break since the last commit and in your uncommitted work: the screens to try first and what to do there, the risks, and the two commits that are compared. Open a changed file to see where it changed, and which lines were removed and added. `--since <commit>` and `--working-tree` choose what the page starts with.
- **Which version?**: the last 30 commits as a tree, with the side branches. Drag the line or pick a commit: it and everything after it show as Changed on every page.
- **I’m new here**: the same in up to eight stops.

A file's page (from a part, the map of files or ⌘K) shows what it remembers, what it can do, who uses it and what it uses, and the types in it as a UML diagram.

The words are made from names and comments in the code by fixed rules (`Words.swift`, `Plain.swift`), so the same code always reads the same and nothing is sent anywhere. Claude can write better ones if you ask for it, see below.

A solid line is an exact link, confirmed by the compiler; a dotted one is a best guess by name. The bottom of the sidebar says how many files are up to date with the last build. Places in the code open in your IDE when you pick them: choose one of the installed ones at the bottom of the sidebar. Xcode is the first choice for Swift, PyCharm and then VS Code for Python.

Reload the page to scan again; only files that changed are read. Only this Mac can reach the map (`--port`, default 4170), and nothing is written to the project. `--no-open` leaves the browser alone.

`archlens scan ~/MyApp --out out/graph.json` writes the same graph as JSON.

`archlens diff ~/MyApp` prints the same changes: new, changed and deleted code, the screens, code and test files they can affect, and why. Screens are in the order to check them: first the ones whose own code changed, then by how many changes they have or use, then by what that code can do (network, files, keychain). It takes `--since`, `--working-tree` and `--depth` (steps to follow, default 3) like the map, `--language en` for an English summary (default Turkish), and `--out` for JSON. Comments, formatting and moved code do not count as changes. The repository is only read.

`archlens flow ~/MyApp "Add"` prints the Flow of a button as Markdown; without a name it lists the buttons. It also takes `Type.method(_:)`, a bare function name, a screen or `File.swift:120`, with `--depth` (default 6), `--language en` and `--out`. Nothing leaves your Mac.

## Claude's explanation

**Explain it in my words** on “What did AI change?”, or `archlens diff --summarize`, lets Claude write what changed, why it may matter, what to check by hand and what is risky. It runs the `claude` command of your Mac with your login, so [Claude Code](https://claude.com/claude-code) must be installed and signed in.

- Nothing is sent until you press the button or pass the flag. Each time uses your Claude plan.
- Sent to Anthropic: the changed lines of changed code files with a few lines around them, commit titles, and the names and paths of code, screens and tests that can be affected. "See exactly what is sent" on the page shows the exact text first. Check it for passwords or keys in the changed code.
- `claude` runs without tools, plugins, project files or a saved session.
- At most 60,000 characters of changed lines are sent, smallest files first; the page and the terminal name the files left out.

## Let Claude read the code

“Who draws the map” on the left switches “How it works” and “What happens when…” from ArchLens's own map to one that Claude writes. `archlens read --level 1 ~/MyApp` does the same in the terminal. It is off until you ask for it, and works the same for every language.

- **Level 1** sends ArchLens's map as text (paths, names, comments, who calls whom), then the files Claude asks for: at most 12% of the code (at least 30,000 characters on small projects, at most 200,000), in at most 4 requests.
- **Level 2** (`--level 2`) sends all code, one piece after the other, and never anything that ArchLens found: Claude writes notes about each file, then draws the map from its notes. So a tick is a second opinion. You see the files, the size and a rough time first, and can leave out files or folders (`--skip Some/Folder/`). It takes much more of your plan than level 1.
- The notes of level 2 are kept as they arrive. If you stop it, or your plan's limit is reached, the next start goes on from there; later only changed files are read again.
- **Level 3** (`--level 3`) is level 2 with a team: ArchLens splits the files into at most 12 pieces, several Claudes read them at the same time (5, or `--helpers 1` to `8`), and one puts all notes together. Faster, for about the same usage. ArchLens's map only decides who reads which files; it is not sent. Levels 2 and 3 share their notes, so after one the other has little left to read. `--fresh` reads everything again.
- You first see the exact text and the limit. Nothing is sent before you press Start, or answer `y`. `--dry-run` only shows it; `--out sent.txt` writes the exact text of the first request to a file. Claude gets no tools; ArchLens reads the files itself, and only source files of the map inside the project. Tests and files whose names sound secret are never sent, and what looks like a key is cut out.
- ArchLens then checks every link and step: **✓** it found that call too, **?** the code is there but ArchLens has no such link (often two programs that talk over a network), **!** the file or name is not in the project, **+** a link that Claude left out. A tick is about the link, not the sentence. Level 1 starts from ArchLens's map, so many ticks are expected. “How it works” shows the parts without lines; press one to see what it talks to.
- The result is kept in `~/Library/Caches/ArchLens`. The ticks are made again for the code as it is now; after an edit only the changed files are sent again, when you ask for it.

## Make it clearer with Claude

The switch on “What is this app?”, or `archlens describe ~/MyApp`, lets Claude correct what the pages say. It is off until you ask for it, and uses the same `claude` command. It only changes the pages, never your code.

- **Parts** (`--only parts`): sorts the types into parts named by what they do for a person. The lines between the parts are still counted in the code, and “From the code” shows the old map.
- **Names** (`--only pages`): corrects the names and sentences of screens, controls and code that starts by itself. A control with a real text keeps it. The card lists every corrected name with the old one.
- **Unused** (with the names): screens that nothing names and controls with an empty action leave the pages. Claude can only choose from the ones that ArchLens found in the code itself: never a button of an alert, which closes it, and never a screen that a package offers to other projects. The card lists each one with the reason and a link to the code. Not for Python, which finds code by name while it runs, and not for Objective-C screens.
- **Sentences** (`--only texts`): a sentence for types, functions and properties. At most 15 functions a file and 5 properties a type; the rest keep the texts made from names.
- **One action**: “Tidy up with Claude” on “What happens when…” tells a long action in a few steps and shows what it left out. A link that Claude adds counts as found only when that line is in the code and only one function has that name. Anything else is marked “AI suggestion”.

Before you use it:

- You first see the size and the exact text. Nothing is sent before you press the button, or answer `y` in the terminal. `--dry-run` only shows it; `--out sent.txt` writes the exact text to a file.
- Sent to Anthropic: file paths, names, property types, the first sentence of comments, the code lines of controls, single lines of an action, and the first lines of code without a comment. Tests are not sent. Files whose names sound secret (`Secrets.swift`, `APIKeys.swift`, `.env`...) are never read for this, and what looks like a key or password in code is cut out. A short password in a plain string is not recognized: look at the text first.
- The answers are kept in `~/Library/Caches/ArchLens`, not in the project. After an edit only what changed is sent again, when you ask for it.
- Claude can be wrong. Switching it off brings everything back at once.

## Pictures of the real screens

The switch on “What you can see” shows how the screens really look, with made-up values. It is off until you ask for it, because it **builds the project and runs code of it: use it only for a project that you trust**. The page first lists which screens it would show, and nothing happens before you press the button.

- ArchLens copies the project to its own folder in `~/Library/Caches/ArchLens`, builds the copy with Xcode in place of the app's own start, shows one screen after another and deletes the copy. The project itself is not changed. Building can download packages and run the project's build scripts.
- Screens that start something real just by being shown are left out: the network, a server, the camera, sound, other programs. ArchLens reads this from the code, so a call it does not know or cannot follow is not found. Leave out more yourself under “Choose the screens”; the list is kept.
- A Mac app runs without the network, the Keychain, other programs and your files. An iPhone or iPad app runs in a simulator of its own (“ArchLens iPhone” or “ArchLens iPad”), where the network cannot be switched off.
- A screen without a picture says why: its values cannot be made up, it stops without real data, or it shows nothing.
- Where a button on the picture has the same text as one in the code, pressing it opens what it does.

## Options

`archlens tour ~/MyApp --out tour.md` writes the Tour as Markdown (`--language en` for English). It is made from the map alone: nothing leaves your Mac.

All of them take these options. `--exclude` takes comma separated directory names or paths (default `build,.build,DerivedData`). Hidden directories are always skipped. Use a release build: debug is about 20 times slower.

## The index

If the project was built with Xcode or SwiftPM, the compiler left an index of what every name means, and ArchLens uses it. It looks in the project's own directories (`build`, `.build`...) and in DerivedData for projects at that path. `--index-store <Index.noindex/DataStore>` picks one instead. ArchLens never builds the project in its own place.

With several indexes, each file uses every build newer than its last edit. A file edited since it was last built is matched by name until you build again; the scan lists those files. Without an index everything is matched by name.

`archlens serve ~/MyApp --fresh-index` keeps the links exact while you edit. A few seconds after an edit it updates a copy of the project in `~/Library/Caches/ArchLens`, builds every scheme of the copy in the background, and says in the terminal when to reload the page. Neither the project nor the builds you make in Xcode are touched.

- **Keep links exact** under “Why some are guesses” does the same from the page, which then offers to reload itself when new links are ready. The switch is remembered for the project; switching it off stops the build and deletes the copy.
- It is off until you ask for it, because building **runs the project's scripts, macros and plugins and can download packages: use it only for a project that you trust**.
- The first build takes as long as a clean build, later ones only build what changed. The copy and its builds stay until you switch it off on the page, about 1 GB for a medium project.
- A file counts as up to date only when the copy that was built has the same text. Code that does not compile can keep links by name; the terminal shows the first errors.

## Swift and Objective-C

`.swift`, `.m` and `.mm` files make one map, also when they call each other: `loadItemsForUser:` in Objective-C and `loadItems(forUser:)` in Swift are the same method. Headers are read for classes and the types of properties.

- Besides buttons, "What happens when…" has what else starts code: a screen, the app, messages, timers, gestures and notifications, and what the system asks for (widgets, Siri and Shortcuts, links that open the app, time in the background).
- "How it starts" takes the place of the screens in a project without an app. It finds commands (ArgumentParser, Vapor commands, `main.swift`, scripts with `#!`) and web addresses (Vapor, Hummingbird) with the prefixes of their groups; Vapor's queues and AWS Lambda are in "What happens when…" too.
- Screens of UIKit and AppKit are linked by storyboard segues and by the controller that code makes; a link that only says that one is made has the detail `makes`.
- The Composable Architecture: `store.send(.addTapped)` leads to the case of the reducer that answers it.
- `database` and `network` effects of common libraries (Core Data, SwiftData, Fluent, GRDB, Realm, SQLite, Alamofire) come from the import and the shape of the call (`LibraryCalls.swift`), so they are always guesses.

## Python

A project with more `.py` and `.ipynb` than `.swift`, `.m` and `.mm` files is read as Python. Nothing has to be installed, and no code of the project runs. Virtual environments, `node_modules` and hidden folders are skipped.

- A link is certain (`source: index`) when imports and definitions lead to it, also through `import *` and for scripts that import files next to them. It is a guess when ArchLens has to work out what a variable holds, or when only one method in the project has the name.
- A value is followed to where it is made: through parameters, results of functions, lists, `with`, `getattr` and `importlib` with a written name. So a worker that gets its browser from a helper still shows what it opens. A program that another one runs (`subprocess`, Scrapy's `crawl`) is a link too, with `detail` `run`.
- `module` is the first folder of a file, with tests apart. A file with an `if __name__ == "__main__"` has `isEntry`.
- "How it starts" takes the place of the screens. It finds scripts (`__main__`, code outside functions, `argparse`, Click, Typer, `[project.scripts]`, Django commands, Scrapy, Streamlit), web addresses (Django, Django REST, Flask, FastAPI, Starlette, aiohttp), timers (APScheduler, `schedule`), chat bots, cloud functions and tasks (Celery, RQ, Dramatiq). Commands and schedules in Dockerfiles, Compose, Procfile, crontab, shell scripts, systemd, supervisor and GitHub Actions count too: the start then has `by`, the files that do it.
- `queues` joins programs that never call each other, by the name of the queue: Redis lists and channels, HotQueue, scrapy-redis, RabbitMQ, Kafka, SQS, Celery and RQ. `programs` lists what can be started that gets there. A name can come from a setting, a parameter, a dictionary or the default of an environment variable; one that is put together while the program runs is not found. A list where everything taken is put straight back, such as a pool of proxies, is not a queue.
- Notebooks are read cell by cell, but "What did AI change?" does not compare them.
- Not found: addresses in Tornado. A plugin of a program that ArchLens does not know (`hosts` in `Linker.swift`) can look like a script.
- "What happens when…" follows a command, web address, timer or task step by step, with the conditions. `effects` also has `database` and `queue`. What a call does is known from the library it comes from (`Effects.swift`); for a value that nothing is known about, names such as `cursor.execute` or `driver.get` give a guess. A library that is not in the list is not marked.
- Names put together while the program runs are not followed.

## The graph

| Node | |
|---|---|
| `module` | Xcode or SwiftPM target, or the directory when no target claims a file |
| `file` | |
| `type` | struct, class, enum, protocol, actor, extension (see `declaration`) |
| `screen` | any SwiftUI `View`, and any class that inherits from a UIKit or AppKit view, controller or window, small components included; `state` lists its property wrappers |
| `function` | methods, initializers, free functions |

`taps` lists the buttons, tap gestures and controls (`Toggle`, `Slider`, `Picker`... with a `set:` of their own) in a type or function, also those made by the project's own button views. For UIKit and AppKit: `@IBAction`, `action: #selector(…)`, `UIAction` and `UIAlertAction`. Texts that are only a key are looked up in the project's `.xcstrings` and English `.strings` files, and the title of an `@IBAction` in its `.storyboard` or `.xib`. A helper or own view such as `iconButton(_ key:)` gives one tap for each call, with the `title`, `icon` (SF Symbol) and `section` it gets there; `isIconOnly` means that nothing is written on it, and `keywords` are the names in the code that also describe it. One without a text has a `hint`: what it is, its icon and the first thing it does. `members` lists what a type stores, or the cases of an enum, and `imports` what a file imports. `isEntry` marks `@main`, `doc` is the first sentence of its `///` comment. `effects` lists what a type or function does outside the code: `network`, `fileWrite`, `fileRead`, `settings`, `keychain`, `process`, `system` (other apps, clipboard...), `database`, `queue` and `state` (a property that SwiftUI watches changes).

| Edge | |
|---|---|
| `contains` | same as `parent` |
| `calls` | to a function or written initializer; to the type when its initializer is not written out (or the edge is by name) |
| `references` | a type named in code, a function passed as a value, an extension to its type, an override or implementation to what it overrides |
| `conforms`, `inherits` | between project types only; `inheritedTypes` has the rest |
| `navigates` | `Tab`, sheet, fullScreenCover, popover, navigationDestination, NavigationLink, scenes to their first screen, `present`, `pushViewController` and the like, and `NSHostingView` or `UIHostingController` to theirs |
| `ownsState` | a state wrapper whose type is in the project; `detail` says which (`@Bindable` borrows, it does not own) |
| `network` | from code that sends a message to the code that answers it in another program, for Swift: an enum or type that one side encodes and the other decodes. `detail` is `message`, `connection` between the functions that send and receive the bytes, or `socket` between a script and a Unix socket listener. Always a guess |

`source` is `index` (resolved by the compiler, `confidence` 1) or `syntax` (read from the text). By name, `confidence` is 0.8 with one visible match and 0.6 when several match and the nearest was taken. Containment is always 1. `otherLines` has the repeated uses of the same connection.

`callbacks` has links that nobody writes as a call, always with `confidence` 0.6. `callback`: code that runs a closure property, to what the closure calls. `answer`: `return [.play(id)]`, to what another function does in `case .play`. Edges of the kind `updates` go from a change of state to the screens that show it.

## Limits

- Objective-C is read by its own small reader: conditions, macros and the types of results are not, so fewer links are found by name and steps have no "only if". In a built project the compiler gives the exact links. Changes to headers are not listed.
- A web address that is put together while the program runs shows the code that makes it, as `‹SiteURL.faq›`.
- Screens, state and navigation always come from the text. Not found: views behind a helper (`.sheet { detail() }`) and `TabView` tabs written with `.tabItem`.
- A call through a protocol goes to the protocol's method; follow the `override` references to the implementations.
- Using a property or an enum case of a type is not an edge unless the type is named.
- By name only (no index, edited files, inactive `#if` branches): calls through a value (`controller.pair()`) are found only when the type of the value is written nearby; no implicit members, no members of extensions of outside types (`AudioObjectID`) or inherited methods, and overloads that differ only by type can be mixed up.

- "Can be affected" means that a path of uses leads there, not that something breaks. Reading a changed property or state is not followed, and what used deleted code is not listed.
- Changes are always compared with the files as they are now. To see an old commit, check it out in a copy.
- The short summary comes from a template. Claude's explanation can be wrong, and is gone when the page reloads.

- Plain names are only as good as the names in the code, and parts are grouped by the last word of a type's name (`Store`, `Monitor`, `Client`...). The arrow from a phone app to a Mac app means that both use the network, not that a link was found.
- The tour shows at most 5 flows, from up to two apps: the ones that go through the most files and can update the most screens, each from another screen. The most code is not always what people use most.

- A Flow shows everything that can run, not which branch runs each time. Closures kept in a property and enum cases that other code answers are followed as guesses. Not followed: messages to another program (the graph has them as `network`), closures passed to a part that is used in more than 8 places, notifications, delegates called by the system, computed properties and `didSet`. The step before such a gap looks like the end.
- The text and icon of a shared button are worked out from what is written in the code: cases, lists and `switch`es. What comes from a file, the network or a setting is not known, and such buttons stay one line.
- Pictures of SF Symbols are drawn by this Mac while you look. A “?” means that the symbol does not exist here: often a wrong name in the code.
- Taps are told apart by line: two buttons on one line share a Flow. `flow.json` also marks steps that changed in the compared commits (`added`, `modified`, or `uses` for direct users of changed code); for the tapped control only its own lines count. A control bound directly to a state (`$on`) and `.onChange` are not listed.
- An index made before the project was moved to another directory does not count. Build once in the new place.
- Network, file and system calls come from a list of common Apple APIs (`SystemCalls.swift`) and a few common libraries (`LibraryCalls.swift`). Anything not in those lists is not marked: "no effect found" does not mean that there is none.

- Messages between programs are found when the source shows both ends: encoding and an enum case here, decoding and a `switch` there. Raw bytes and text protocols are not read (except `#!` scripts in strings that talk to a Unix socket). An enum counts as a message only when a case carries a value, and a state shown in more than 3 places gets no `updates`.

## Development

Building needs Xcode 27 (Swift 6.4). `swift run -c release archlens serve ~/MyApp` runs it from the source.

```bash
swift test
```

`scripts/release.sh 0.1.0` makes the file that Homebrew installs, for a GitHub release; then change the version and `sha256` in `Formula/archlens.rb` of [homebrew-tap](https://github.com/efegunay/homebrew-tap).

`scripts/check-page.py` opens every page of a running map in Chrome and reports errors, bad text, overlaps and crossing lines. It uses the page on disk, so no build is needed after an edit, and never reaches Claude or an IDE.

`scripts/measure-ticks.sh` counts steps and links by verdict (`match`, `only`, `missing`), reports how many matching links were guessed, and totals the pairs of parts and uses Claude left out without capping the list. Because readings go stale, manually check that a map change does not lower `all` or raise `control, wrong steps` on the same saved readings.

`indexstore-db` is pinned to the Swift release of the installed Xcode: update it and `swift-syntax` together.

`ArchLensCore` has the schema and the `Analyzer` protocol, `SwiftAnalyzer` reads Swift (`FactCollector` per file, `Linker` across files, `ModuleMap` for targets, `IndexReader` and `IndexStoreAnalyzer` for the compiler's index), `PythonAnalyzer` reads Python with tree-sitter, `archlens` is the CLI and the pages (`Web/index.html`, plain HTML built into the binary).

## License

MIT, see [LICENSE](LICENSE).
