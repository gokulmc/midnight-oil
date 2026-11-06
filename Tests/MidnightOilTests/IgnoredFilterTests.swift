import XCTest
@testable import MidnightOil

final class IgnoredFilterTests: XCTestCase {
    func testFilterAgainstARealRepo() throws {
        let r = T.tempDir("ign") + "/r"
        T.initRepo(r)
        T.write(r + "/.gitignore", ".env\n*.local.json\nnode_modules/\ndist/\nbig.bin\nmodels/\ncache/\n")
        T.write(r + "/tracked.txt", "t")
        T.git(r, "add", "-A"); T.git(r, "commit", "-qm", "i")

        T.write(r + "/.env", "SECRET=1")
        T.write(r + "/config.local.json", "{}")
        T.write(r + "/node_modules/pkg/index.js", "x")
        T.write(r + "/dist/out.js", "x")
        T.sparse(r + "/big.bin", bytes: 60 << 20)                       // over the 50 MiB file cap
        for i in 0..<5 { T.sparse(r + "/models/w\(i).bin", bytes: 50 << 20) }   // 250 MiB dir, each file at the cap
        T.write(r + "/cache/small.dat", "ok")                           // small ignored dir: kept

        let res = try IgnoredFilter.list(repo: r)
        XCTAssertEqual(Set(res.kept.map(\.path)), [".env", "config.local.json", "cache/"])
        let why = Dictionary(uniqueKeysWithValues: res.skipped.map { ($0.path, $0.reason) })
        XCTAssertEqual(why["node_modules/"], "denylist")
        XCTAssertEqual(why["dist/"], "denylist")
        XCTAssertEqual(why["big.bin"], "file>50MiB")
        XCTAssertEqual(why["models/"], "dir>200MiB")
        XCTAssertEqual(res.bytes, Int64(8 + 2 + 2))
    }

    func testDenylistMatchesAnyComponent() {
        let root = T.tempDir("deny")
        T.write(root + "/a/node_modules/x", "x"); T.write(root + "/ok.txt", "x")
        let r = IgnoredFilter.filter(entries: ["a/node_modules/", "deep/build/out", ".DS_Store", "ok.txt", "missing"], root: root)
        XCTAssertEqual(r.kept.map(\.path), ["ok.txt"])
        XCTAssertEqual(r.skipped.map(\.reason), ["denylist", "denylist", "denylist"])
    }

    /// The Swift and Python filters must agree (they are twins).
    func testMatchesPythonTwin() throws {
        let root = T.tempDir("twin")
        T.write(root + "/.env", "1"); T.write(root + "/node_modules/a", "1")
        T.sparse(root + "/big.bin", bytes: 51 << 20)
        T.sparse(root + "/exact.bin", bytes: 50 << 20)
        for i in 0..<5 { T.sparse(root + "/models/w\(i).bin", bytes: 50 << 20) }
        let entries = [".env", "node_modules/", "big.bin", "exact.bin", "models/"]
        let swift = IgnoredFilter.filter(entries: entries, root: root)

        let script = QPCRemote.bundledScript()!.path
        let code = """
        import importlib.machinery, importlib.util, json, sys
        l = importlib.machinery.SourceFileLoader("m", sys.argv[1]); s = importlib.util.spec_from_loader("m", l)
        m = importlib.util.module_from_spec(s); l.exec_module(m)
        k, sk = m.filter_ignored(sys.argv[2], json.loads(sys.argv[3]))
        print(json.dumps({"kept": [x["path"] for x in k], "skipped": {x["path"]: x["reason"] for x in sk}}))
        """
        let data = try JSONSerialization.data(withJSONObject: entries)
        let r = SleepHold.shell("/usr/bin/env", ["python3", "-c", code, script, root, String(data: data, encoding: .utf8)!], timeout: 60)!
        let py = try JSONSerialization.jsonObject(with: Data(r.output.utf8)) as! [String: Any]
        XCTAssertEqual(py["kept"] as? [String], swift.kept.map(\.path))
        XCTAssertEqual(py["skipped"] as? [String: String], Dictionary(uniqueKeysWithValues: swift.skipped.map { ($0.path, $0.reason) }))
    }
}
