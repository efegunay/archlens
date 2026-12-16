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
    #expect(graph.queues?.map(\.name) == ["jobs"])
    #expect(graph.queues?.first?.writers.map(\.programs) == [["file:load.py"]] && graph.queues?.first?.readers.map(\.programs) == [["file:work.py"]])
}

/// The usual libraries, each written the way its own guide does.
@Test func findsStartsInOtherLibraries() async throws {
    let project = try Project([
        "pyproject.toml": "[project]\nname = \"shop\"\n[project.scripts]\nshop = \"shop.cli:main\"\nshop-sync = 'shop.sync:run'\n\n[tool.x]\nother = \"a.b:c\"\n",
        "src/shop/__init__.py": "",
        "src/shop/__main__.py": "from shop.cli import main\nmain()\n",
        "src/shop/cli.py": "import click\n@click.group()\ndef main(): pass\n@main.command()\ndef add_item(): pass\n@main.command('drop')\ndef remove(): pass\n",
        "src/shop/sync.py": "def run(): pass\n",
        "one.py": "import typer\napp = typer.Typer()\n@app.command()\ndef only(): pass\nif __name__ == '__main__':\n    app()\n",
        "api/main.py": "from fastapi import FastAPI\nfrom .users import router as users_router\napp = FastAPI()\napp.include_router(users_router, prefix='/v1')\n@app.get('/')\nasync def root(): pass\n",
        "api/users.py": "from fastapi import APIRouter\nfrom .jobs import mail\nrouter = APIRouter(prefix='/users')\n@router.get('')\ndef all(): pass\n@router.post('/{id}/mail')\ndef send(id): mail.delay(id)\n",
        "api/jobs.py": "from celery import Celery\napp = Celery('shop')\n@app.task\ndef mail(id): pass\n",
        "web/app.py": "from flask import Flask\nfrom web.blog import blog\ndef create_app():\n    app = Flask(__name__)\n    app.register_blueprint(blog, url_prefix='/news')\n    return app\n",
        "web/blog.py": "from flask import Blueprint\nblog = Blueprint('blog', __name__, url_prefix='/blog')\n@blog.route('/<id>', methods=['GET', 'POST'])\ndef post(id): pass\n",
        "rest/urls.py": "router = DefaultRouter()\nrouter.register('people', People)\nurlpatterns = [path('api/', include(router.urls))]\nclass People(ViewSet): pass\n",
        "bot.py": "import discord\nbot = discord.Bot()\n@bot.command()\nasync def hello(ctx): pass\nbot.run('x')\n",
        "timer.py": "import schedule\ndef clean(): pass\nschedule.every().day.at('10:30').do(clean)\nwhile True:\n    schedule.run_pending()\n",
        "cloud.py": "def handler(event, context): pass\n",
        "plugin.py": "import host\nhost.add_thing(1)\npart = host.Part()\ndef OnInit(): pass\n",
        "lines/names.py": "TOPIC = 'orders'\n",
        "lines/out.py": "from kafka import KafkaProducer\nfrom names import TOPIC\nproducer = KafkaProducer()\ndef push(x): producer.send(TOPIC, x)\n",
        "lines/make.py": "from out import push\nfor x in range(3):\n    push(x)\n",
        "lines/take.py": "import names\nfrom kafka import KafkaConsumer\nfor x in KafkaConsumer(names.TOPIC): print(x)\n",
        "rabbit.py": "def go(c):\n    c.basic_publish(exchange='', routing_key='hello', body='x')\n    c.basic_consume(queue='hello', on_message_callback=go)\n",
        "page view.py": "import streamlit as st\nst.title('x')\n",
    ])
    let graph = try await project.graph()
    let found = Set(graph.nodes.flatMap { node in (node.triggers ?? []).map { "\($0.kind.rawValue) \($0.detail ?? "-") in \(node.id.split(separator: ":")[1])" } })
    let expected: Set = [
        "script shop-sync in src/shop/sync.py/run()", "script python -m shop in src/shop/__main__.py", "script shop add-item in src/shop/cli.py/add_item()", "script shop drop in src/shop/cli.py/remove()", "script python one.py in one.py/only()",
        "script uvicorn api.main:app in api/main.py", "web / in api/main.py/root()", "web /v1/users in api/users.py/all()", "web POST /v1/users/{id}/mail in api/users.py/send()",
        "script celery -A api.jobs worker in api/jobs.py", "queue mail in api/jobs.py/mail()", "script flask --app web.app run in web/app.py", "web GET, POST /news/<id> in web/blog.py/post()", "web /api/people/ in rest/urls.py/People",
        "message /hello in bot.py/hello()", "script python bot.py in bot.py", "timer - in timer.py/clean()", "script python timer.py in timer.py", "message - in cloud.py/handler()",
        "script python lines/make.py in lines/make.py", "script python lines/take.py in lines/take.py", "queue orders in lines/take.py", "queue hello in rabbit.py/go()", "script streamlit run \"page view.py\" in page view.py",
    ]
    #expect(found.subtracting(expected) == [])
    #expect(expected.subtracting(found) == [])
    let lines = Dictionary(uniqueKeysWithValues: (graph.queues ?? []).map { ($0.name, $0) })
    #expect(lines["orders"]?.writers.map(\.programs) == [["file:lines/make.py"]] && lines["orders"]?.readers.map(\.programs) == [["file:lines/take.py"]])
    #expect(lines["mail"]?.writers.map(\.id) == ["function:api/users.py/send()"] && lines["mail"]?.readers.map(\.id) == ["function:api/jobs.py/mail()"])
    #expect(lines["mail"]?.readers.map(\.programs) == [[]])
}

@Test func findsWhatCodeDoesOutside() async throws {
    let graph = try await Project([
        "main.py": "import os, subprocess, requests\nfrom selenium import webdriver\nfrom models import Product\nfrom shared import db\nclass Job:\n    def __init__(self):\n        self.driver = webdriver.Chrome()\n        self.jobs = HotQueue('jobs')\n"
            + "    def run(self, use_it, rows):\n        self.driver.get('https://a.b')\n        if use_it is None:\n            return\n        elif rows:\n            Product.objects.filter(a=1).delete()\n        else:\n            self.jobs.put(1)\n"
            + "        try:\n            requests.post('x')\n        except Exception:\n            open('log', 'a')\n        os.getcwd().replace('a', 'b')\n        {}.get('x')\n        db.execute('select 1')\n        subprocess.run(['ls'])\nif __name__ == '__main__':\n    Job().run(1, [])\n",
        "shared.py": "import sqlite3\ndb = sqlite3.connect('x')\n", "models.py": "from django.db import models\nclass Product(models.Model): pass\n",
    ]).graph()
    let run = try #require(graph.nodes.first { $0.name == "run()" })
    #expect(run.effects?.map { "\($0.line) \($0.kind.rawValue) \($0.what)" } == ["10 network browser Chrome.get", "14 database write filter.delete of Product", "14 database read objects.filter of Product", "18 network requests.post", "20 fileWrite open",
                                                                                   "23 database read connect.execute", "24 process subprocess.run", "16 queue put jobs"])
    #expect(run.effects?.contains { $0.kind == .fileWrite && $0.line == 21 } == false)
    #expect(run.branches?.compactMap(\.plain) == ["If “use it” is not set", "If there are rows", "Otherwise", "If something goes wrong"])
    let trigger = try #require(graph.nodes.first { $0.name == "main.py" }?.triggers?.first?.id), flow = try #require(Flow(from: trigger, in: graph))
    #expect(flow.start.steps.contains { $0.name == "Job.run()" } && Set(flow.effects.map(\.effect.kind)) == [.network, .database, .fileWrite, .process, .queue])
}

/// What a program does is often behind a value that another function made or passed on.
@Test func followsValuesToWhereTheyAreMade() async throws {
    let graph = try await Project([
        "pages.py": "from playwright.sync_api import sync_playwright\ndef make():\n    p = sync_playwright().start()\n    return p.chromium.launch()\ndef visit(page, seen): page.goto('https://a.b')\n"
            + "def given():\n    page = make().new_page()\n    visit(page, {})\ndef listed():\n    tabs = [make().new_page()]\n    for tab in tabs: tab.goto('x')\nclass Shop:\n    def __init__(self): self.page = make().new_page()\n"
            + "    def look(self):\n        p = self.page\n        p.goto('y')\ndef size(page): page.viewport_size.get('width')\n",
        "jobs/work.py": "from threading import Thread\nclass Worker(Thread):\n    def run(self): print(1)\n",
        "start.py": "import importlib\nif __name__ == '__main__':\n    Kind = getattr(importlib.import_module('jobs.work'), 'Worker')\n    threads = [Kind() for _ in range(3)]\n    for t in threads: t.start()\n",
        "boot.py": "import subprocess, sys\nif __name__ == '__main__': subprocess.Popen([sys.executable, 'tools/clean.py'])\n",
        "tools/clean.py": "import shutil\nshutil.rmtree('old')\n",
    ]).graph()
    let visits = Set(graph.nodes.filter { $0.effects?.contains { $0.what.hasPrefix("browser") } == true }.map(\.name))
    #expect(visits.isSuperset(of: ["visit()", "listed()", "look()"]) && !visits.contains("size()"))
    #expect(graph.edges.contains { $0.from == "file:start.py" && $0.to == "function:jobs/work.py/Worker.run()" })
    #expect(graph.edges.contains { $0.from == "file:boot.py" && $0.to == "file:tools/clean.py" && $0.detail == "run" })
}

@Test func findsQueuesByNamesFromElsewhere() async throws {
    let graph = try await Project([
        "settings.py": "import os\nJOBS = os.getenv('JOBS', 'jobs')\nNAMES = {'mail': 'mails'}\n",
        "put.py": "import redis, settings\nfrom settings import NAMES\nr = redis.Redis()\ndef send(name, x): r.lpush(name, x)\nclass Out:\n    key = 'outs'\n    def go(self): r.rpush(self.key, 1)\nr.lpush(settings.JOBS, 1)\nr.lpush(NAMES['mail'], 1)\nsend('given', 2)\n",
        "take.py": "import redis\nfrom settings import JOBS\nr = redis.Redis()\nwhile True: print(r.brpop(JOBS))\n",
        // A shared list: what is taken goes straight back. The second one only puts back what failed.
        "pool.py": "from hotqueue import HotQueue\nproxies = HotQueue('proxies')\ntries = HotQueue('tries')\ndef pick():\n    one = proxies.get()\n    proxies.put(one)\n    return one\ndef work():\n    job = tries.get()\n    try:\n        print(job)\n    except Exception:\n        tries.put(job)\n",
        "shop/spiders/parts.py": "from scrapy_redis.spiders import RedisSpider\nclass Parts(RedisSpider):\n    name = 'parts'\n    redis_key = 'parts:start_urls'\n    def parse(self, response): yield {}\n",
        "shop/run.py": "from scrapy.crawler import CrawlerProcess\nfrom shop.spiders.parts import Parts\nif __name__ == '__main__':\n    process = CrawlerProcess()\n    process.crawl(Parts)\n    process.start()\n",
    ]).graph()
    let queues = Dictionary(uniqueKeysWithValues: (graph.queues ?? []).map { ($0.name, $0) })
    #expect(Set(queues.keys) == ["jobs", "mails", "given", "outs", "tries", "parts:start_urls"])
    #expect(queues["jobs"]?.readers.map(\.id) == ["file:take.py"])
    #expect(queues["parts:start_urls"]?.readers.first?.programs.contains("file:shop/run.py") == true)
}

@Test func saysConditionsInWords() async throws {
    let source = "import sys\ndef go(proxy, use_proxy, rows, status, x):\n" + ["not proxy", "use_proxy", "not use_proxy", "len(rows) > 5", "sys.platform == 'linux'", "status == 'done'", "False", "x[0](1)[2] @ 3"].map { "    if \($0): print(1)\n" }.joined()
    let words = try await Project(["a.py": source]).graph().nodes.first { $0.name == "go()" }?.branches?.compactMap(\.plain)
    #expect(words?.prefix(5) == ["If there is no proxy", "If “use proxy” is on", "If “use proxy” is off", "If there are more than 5 rows", "If it runs on Linux"], "\(words ?? [])")
    #expect(words?.contains("Never, it is switched off in the code") == true, "\(words ?? [])")
}

@Test func findsWhatStartsAProgramBesidesTheCode() async throws {
    let graph = try await Project([
        "Dockerfile": "FROM python:3\n# python old.py\nCMD [\"python\", \"-u\", \"/app/work.py\"]\n",
        "compose.yml": "services:\n  api:\n    command: uvicorn api:app --port 80\n  mail:\n    command:\n      - python\n      - -m\n      - tools.mail\n",
        "deploy/crontab": "MAILTO=me\n0 5 * * * cd /srv && /usr/bin/python3 tools/clean.py >> log\n@daily python3 old.py\n",
        ".github/workflows/night.yml": "on:\n  schedule:\n    - cron: '30 2 * * 1'\njobs:\n  a:\n    steps:\n      - run: python tools/report.py\n",
        "work.py": "if __name__ == '__main__': print(1)\n", "old.py": "def a(): pass\n", "tools/mail.py": "def a(): pass\n", "tools/clean.py": "print(1)\n", "tools/report.py": "print(1)\n",
        "api.py": "from fastapi import FastAPI\napp = FastAPI()\n",
        "fl/device_keys.py": "import channels\nimport mixer\nmixer.x()\n", "blender.py": "import bpy\nbpy.ops.x()\n", "mixer_like.py": "import mixer\nmixer.x()\n",
    ]).graph()
    let found = Set(graph.nodes.flatMap { node in (node.triggers ?? []).map { "\($0.kind.rawValue) \($0.detail ?? "-") by \($0.by?.joined(separator: ",") ?? "-") in \(node.name)" } })
    #expect(found == [
        "script python work.py by Dockerfile in work.py", "script uvicorn api:app by compose.yml in api.py", "script python tools/mail.py by compose.yml in mail.py",
        "script python tools/clean.py by - in clean.py", "timer 0 5 * * * by deploy/crontab in clean.py", "timer @daily by deploy/crontab in old.py",
        "script python tools/report.py by - in report.py", "timer 30 2 * * 1 by .github/workflows/night.yml in report.py", "script python mixer_like.py by - in mixer_like.py",
    ])
}

@Test func readsNotebooks() async throws {
    let cells: [[String: Any]] = [["cell_type": "markdown", "source": ["# Sales\n", "def no(): pass"]], ["cell_type": "code", "outputs": [], "source": ["%matplotlib inline\n", "import requests\n", "def load(url):\n", "    return requests.get(url)"]], ["cell_type": "code", "outputs": [], "source": ["%%bash\n", "ls"]], ["cell_type": "code", "source": ["load('x')"]]]
    let text = String(decoding: try JSONSerialization.data(withJSONObject: ["cells": cells], options: [.prettyPrinted, .sortedKeys]), as: UTF8.self)
    let graph = try await Project(["Sales.ipynb": text, "other.ipynb": "not json"]).graph()
    let load = try #require(graph.nodes.first { $0.name == "load()" })
    #expect(load.lineRange?.start == text.split(separator: "\n", omittingEmptySubsequences: false).firstIndex { $0.contains("def load") }.map { $0 + 1 })
    #expect(load.effects?.map(\.what) == ["requests.get"] && !graph.nodes.contains { $0.name == "no()" })
    #expect(graph.edges.contains { $0.from == "file:Sales.ipynb" && $0.to == load.id })
    #expect(graph.nodes.first { $0.name == "Sales.ipynb" }?.triggers?.map(\.detail) == ["jupyter lab Sales.ipynb"])
}
