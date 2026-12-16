import ArchLensCore
import Foundation
import Testing
@testable import PythonAnalyzer

/// A project in a temporary directory.
private final class Project {
    let root = FileManager.default.temporaryDirectory.appending(path: "archlens-python-\(UUID().uuidString)")

    init(_ files: [String: String]) throws { for (path, source) in files { try write(path, source) } }
    deinit { try? FileManager.default.removeItem(at: root) }

    func write(_ path: String, _ source: String) throws {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(source.utf8).write(to: url)
    }

    func graph() async throws -> Graph { try await PythonAnalyzer().analyze(root: root, excluding: ["build"]) }

    /// `calls main.py -> store.py/Store`, with a `?` for a guess.
    func links() async throws -> Set<String> {
        Set(try await graph().edges.map { edge in
            func short(_ id: String) -> Substring { id.split(separator: ":", maxSplits: 1)[1] }
            return "\(edge.kind.rawValue) \(short(edge.from)) -> \(short(edge.to))\(edge.source == .index ? "" : "?")"
        })
    }

    func git(_ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/git")
        process.arguments = ["-C", root.path, "-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"] + arguments
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }
}

@Test func followsImports() async throws {
    let links = try await Project([
        "main.py": "import pkg.store\nfrom pkg import tools as t\nfrom pkg.store import Store as S, LIMIT\nimport requests\n"
            + "def go():\n    t.clean()\n    pkg.store.load()\n    S().save()\n    print(LIMIT)\n    requests.get('x')\n",
        "pkg/__init__.py": "", "pkg/tools.py": "def clean(): pass\n",
        "pkg/store.py": "from .tools import clean\nLIMIT = 3\ndef load(): clean()\nclass Store:\n    def save(self): self.check()\n    def check(self): pass\n",
        "pkg/get.py": "def get(): pass\n",
    ]).links()
    #expect(links == [
        "references main.py -> pkg/store.py", "references main.py -> pkg/tools.py", "references pkg/store.py -> pkg/tools.py",
        "calls main.py/go() -> pkg/tools.py/clean()", "calls main.py/go() -> pkg/store.py/load()", "calls main.py/go() -> pkg/store.py/Store",
        "calls main.py/go() -> pkg/store.py/Store.save()", "references main.py/go() -> pkg/store.py",
        "calls pkg/store.py/load() -> pkg/tools.py/clean()", "calls pkg/store.py/Store.save() -> pkg/store.py/Store.check()",
    ])
}

/// Scripts that are started from their own folder, `import *`, and threads.
@Test func followsScriptsAsTheyAreWritten() async throws {
    let links = try await Project([
        "app/models.py": "from django.db import models\nclass Product(models.Model):\n    name = models.CharField()\n",
        "scraper/helpers.py": "def log(text): pass\n",
        "scraper/worker.py": """
            from threading import Thread
            from app.models import *
            from helpers import log
            class Worker(Thread):
                def run(self):
                    for row in Product.objects.filter(done=False): log(row)
            if __name__ == '__main__':
                t = Worker()
                t.start()
                Thread(target=log).start()
            """,
    ]).links()
    #expect(links.isSuperset(of: [
        "references scraper/worker.py/Worker.run() -> app/models.py/Product", "calls scraper/worker.py/Worker.run() -> scraper/helpers.py/log()",
        "calls scraper/worker.py -> scraper/worker.py/Worker", "calls scraper/worker.py -> scraper/worker.py/Worker.run()?", "references scraper/worker.py -> scraper/helpers.py/log()",
    ]))
}

/// A name of its own in a function is not the one of the file.
@Test func localNamesHide() async throws {
    let links = try await Project(["a.py": "def save(): pass\ndef one(save): save()\ndef two():\n    save = 1\n    print(save)\ndef three():\n    with open('x') as save: save.x()\n"
        + "    try: pass\n    except Exception as save: print(save)\ndef four(): save()\n"]).links()
    #expect(links == ["calls a.py/four() -> a.py/save()"])
}

@Test func guessesAreMarked() async throws {
    let project = try Project(["a.py": "class Queue:\n    def push_back(self): pass\n    def get(self): pass\nclass User:\n    def __init__(self, other): \n        self.queue = Queue()\n"
        + "    def run(self, other):\n        self.queue.get()\n        other.push_back()\n        other.get()\n"])
    #expect(try await project.links() == ["calls a.py/User.__init__() -> a.py/Queue", "calls a.py/User.run() -> a.py/Queue.get()?", "calls a.py/User.run() -> a.py/Queue.push_back()?"])
}

@Test func classesInherit() async throws {
    let links = try await Project(["a.py": "class Base:\n    def go(self): pass\n", "b.py": "import a\nclass Own(a.Base):\n    def go(self): super().go()\n"]).links()
    #expect(links == ["references b.py -> a.py", "inherits b.py/Own -> a.py/Base", "references b.py/Own.go() -> a.py/Base.go()", "calls b.py/Own.go() -> a.py/Base.go()"])
}

/// Files that import each other, a class of its own name and a file that does not parse must not stop the scan.
@Test func oddFilesAreRead() async throws {
    let graph = try await Project(["a.py": "from b import *\nfrom .missing import x\nX = X()\nclass A(A): pass\nx.y()\nz()\n", "b.py": "from a import *\nz = z\n", "broken.py": "def (:\n  ok(\n", "empty.py": "",
                                   "venv/pyvenv.cfg": "", "venv/lib/other.py": "x = 1\n", "build/made.py": ""]).graph()
    #expect(graph.nodes.filter { $0.kind == .file }.map(\.name) == ["a.py", "b.py", "broken.py", "empty.py"])
    #expect(graph.metadata.filesWithSyntaxErrors == ["broken.py"])
}

@Test func readsDeclarations() async throws {
    let graph = try await Project(["job.py": "\"\"\"Loads the products. Every night.\"\"\"\nfrom enum import Enum\nclass Kind(Enum):\n    BIG = 1\nclass Box:\n    def __init__(self):\n        self.kind = Kind()\n"
        + "@timed\ndef run():\n    def inner(): pass\nif __name__ == '__main__':\n    run()\n", "tests/test_job.py": ""]).graph()
    let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
    #expect(nodes["file:job.py"]?.isEntry == true && nodes["file:job.py"]?.doc == "Loads the products.")
    #expect(nodes["type:job.py/Kind"]?.members == [Member(name: "BIG", isCase: true)])
    #expect(nodes["type:job.py/Box"]?.members == [Member(name: "kind", type: "Kind")])
    #expect(nodes["function:job.py/Box.__init__()"]?.declaration == "init")
    #expect(nodes["function:job.py/run()"]?.lineRange == LineRange(start: 8, end: 10))
    #expect(nodes["function:job.py/run().inner()"]?.parent == "function:job.py/run()")
    #expect(nodes["file:tests/test_job.py"]?.parent == "module:Tests")
}

@Test func findsChanges() async throws {
    let project = try Project(["a.py": "LIMIT = 1\ndef same():\n    # old\n    return  1\ndef indent(x):\n    if x:\n        one()\n        two()\ndef gone(): pass\ndef text(): return 'a b'\n",
                               "b.py": "from a import indent\ndef user(): indent(1)\n"])
    try project.git("init", "-q")
    try project.git("add", "-A")
    try project.git("commit", "-q", "-m", "First")
    try project.write("a.py", "LIMIT = 1\ndef same():\n    \"\"\"New words.\"\"\"\n    # new\n    return 1\ndef indent(x):\n    if x:\n        one()\n    two()\ndef text(): return 'a  b'\nclass New:\n    def made(self): pass\n")
    let graph = try await project.graph(), git = Git(root: project.root)
    let changes = try PythonChanges.read(since: git.commit("HEAD"), git: git, root: project.root, graph: graph, excluding: [])
    #expect(Set(changes.changes.map { "\($0.status.rawValue) \($0.name)" }) == ["modified indent()", "modified text()", "deleted gone()", "added New"])
    #expect(Impact(of: changes, in: graph, depth: 3).affected.map(\.id).contains("function:b.py/user()"))
    #expect(try SummaryRequest(Impact(of: changes, in: graph, depth: 3), graph: graph, git: git)?.files == ["a.py"])
}

@Test func findsWhatStartsCode() async throws {
    let graph = try await Project([
        "load.py": "import argparse\nfrom names import key\nparser = argparse.ArgumentParser()\nparser.add_argument('--store')\ndef start():\n    jobs = HotQueue(key('jobs'), redis_client=r)\n    jobs.put(1)\n    {}.get('jobs')\nif __name__ == '__main__':\n    start()\n",
        "names.py": "def key(name): return f'shop:{name}'\n",
        "work.py": "class Worker:\n    def run(self):\n        self.jobs = HotQueue('jobs')\n        self.jobs.get()\n        self.seen.get(1)\n        self.driver.get('https://example.com')\nWorker().run()\n",
        "site/urls.py": "from django.urls import include, path\nurlpatterns = [path('shop/', include('shop.urls')), path('admin/', admin.site.urls)]\n",
        "shop/urls.py": "from . import views\nurlpatterns = [path('', views.home), path('cart/', views.Cart.as_view())]\n",
        "shop/views.py": "def home(request): pass\nclass Cart(View): pass\n",
        "api.py": "@app.route('/buy', methods=['POST'])\ndef buy(): pass\n@app.get('/price')\ndef price(): pass\n@cache.get('x')\ndef other(): pass\n",
        "tests/test_a.py": "if __name__ == '__main__': run()\n",
    ]).graph()
    let found = graph.nodes.flatMap { node in (node.triggers ?? []).map { "\($0.kind.rawValue) \($0.detail ?? "") in \(node.id)" } }
    #expect(Set(found) == ["script python load.py --store in file:load.py", "script python work.py in file:work.py", "queue jobs in function:work.py/Worker.run()",
                           "web /shop/ in function:shop/views.py/home()", "web /shop/cart/ in type:shop/views.py/Cart", "web /admin/ in file:site/urls.py",
                           "web POST /buy in function:api.py/buy()", "web /price in function:api.py/price()"])
    #expect(graph.queues == [Queue(name: "jobs", writers: [.init(id: "function:load.py/start()", line: 7, confirmed: true)], readers: [.init(id: "function:work.py/Worker.run()", line: 4, confirmed: true)])])
}
