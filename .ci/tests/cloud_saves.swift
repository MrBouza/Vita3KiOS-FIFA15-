// Two pretend devices, one cloud folder: no way of syncing may lose a save.
// swiftc -swift-version 5 -parse-as-library vita3k/ios/ui/CloudSync.swift .ci/tests/cloud_saves.swift
import Foundation

func L(_ key: String) -> String { key }

let fm = FileManager.default
let base = fm.temporaryDirectory.appendingPathComponent("cloud-saves-\(UUID().uuidString)", isDirectory: true)
var failures = 0
func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if !ok { failures += 1 }
    print(ok ? "  ok   \(what)" : "  FAIL \(what) (line \(line))")
}

struct Device {
    let name: String, home: URL, cloud: URL, defaults: UserDefaults
    init(_ name: String, _ cloud: URL) {
        self.name = name
        self.cloud = cloud
        home = cloud.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
        defaults = UserDefaults(suiteName: "hinoki.test.\(UUID().uuidString)")!
    }
    var save: URL { home.appendingPathComponent("savedata/PCSE00120", isDirectory: true) }
    var backups: URL { home.appendingPathComponent("Save Backups", isDirectory: true) }
    var item: CloudSaveItem { CloudSaveItem(system: "PS Vita", id: "PCSE00120", title: "A Game: Two", local: save, device: name) }
    var engine: CloudSync { CloudSync(root: cloud, defaults: defaults, backups: backups) }
    func play(_ text: String, at time: Double, size: Int = 4000) {
        try! fm.createDirectory(at: save.appendingPathComponent("sce_sys"), withIntermediateDirectories: true)
        for (name, body) in [("data.bin", text + String(repeating: "x", count: size)), ("sce_sys/param.sfo", "param")] {
            let url = save.appendingPathComponent(name)
            try! Data(body.utf8).write(to: url)
            try! fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: time)], ofItemAtPath: url.path)
        }
    }
    var text: String? { read(save) }
    @discardableResult func sync(launch: Bool = false) -> CloudSyncResult { engine.sync(item, gate: CloudGate(), atLaunch: launch) }
}
func read(_ folder: URL) -> String? {
    (try? String(contentsOf: folder.appendingPathComponent("data.bin"), encoding: .utf8)).map { String($0.prefix { $0 != "x" }) }
}
func everywhere(_ text: String, _ root: URL) -> Bool {
    let files = fm.enumerator(at: root, includingPropertiesForKeys: nil)!
    for case let url as URL in files where url.lastPathComponent == "data.bin" && read(url.deletingLastPathComponent()) == text { return true }
    return false
}
func question(_ result: CloudSyncResult) -> CloudQuestion? { if case .asks(let q) = result { return q } else { return nil } }
func isUp(_ r: CloudSyncResult) -> Bool { if case .uploaded = r { return true } else { return false } }
func isDown(_ r: CloudSyncResult) -> Bool { if case .downloaded = r { return true } else { return false } }
func isNothing(_ r: CloudSyncResult) -> Bool { if case .nothing = r { return true } else { return false } }
func isFailed(_ r: CloudSyncResult) -> Bool { if case .failed = r { return true } else { return false } }
func scene(_ name: String, _ body: (Device, Device, URL) -> Void) {
    print(name)
    let root = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let cloud = root.appendingPathComponent("cloud", isDirectory: true)
    try! fm.createDirectory(at: cloud, withIntermediateDirectories: true)
    body(Device("Old iPhone", cloud), Device("New iPhone", cloud), root)
}

@main struct Test {
    static func main() {
        scene("A new phone where the game was opened before the first sync") { old, new, root in
            old.play("REAL", at: 1000, size: 50000)
            check(isUp(old.sync()), "the old phone uploads")
            new.play("empty", at: 2000, size: 10)
            let q = question(new.sync())
            check(q?.reason == .firstSync, "the new phone asks")
            check(isUp(new.sync()) == false && read(new.cloud.appendingPathComponent("PS Vita/PCSE00120")) == "REAL", "the cloud still has the real save")
            // plays on without choosing, again and again
            for n in 1...15 { new.play("empty\(n)", at: 2000 + Double(n) * 100, size: 10); check(question(new.sync()) != nil, "still asks (\(n))") }
            check(isDown(new.engine.answer(q!, .cloud, gate: CloudGate())), "takes the cloud save")
            check(new.text == "REAL", "the real save is on the new phone")
            check(everywhere("empty15", new.backups), "the new one is in Save Backups")
            new.play("REAL+", at: 5000, size: 50000)
            check(isUp(new.sync()), "and goes up from there without a question")
            check(isDown(old.sync()) && old.text == "REAL+", "the old phone gets it")
        }
        scene("The player wrongly picks the new save") { old, new, root in
            old.play("REAL", at: 1000, size: 50000); old.sync()
            new.play("empty", at: 2000, size: 10)
            check(isUp(new.engine.answer(question(new.sync())!, .device, gate: CloudGate())), "the new save goes up")
            for n in 1...40 { new.play("later\(n)", at: 3000 + Double(n) * 10, size: 10 + n); new.sync() }
            let kept = new.engine.olderSaves(new.item)
            check(everywhere("REAL", root.appendingPathComponent("cloud/Older saves")), "the real save is still kept after 40 more")
            check(kept.count <= 13, "but not every one is (\(kept.count))")
            let real = kept.first { read($0.folder) == "REAL" }
            check(real?.place == "Old iPhone", "it is listed with its phone")
            check(isUp(new.engine.restore(real!, for: new.item)) && new.text == "REAL", "and can be had back")
            check(question(old.sync()) == nil && old.text == "REAL", "the old phone has nothing to ask")
        }
        scene("A new phone without a save") { old, new, _ in
            old.play("REAL", at: 1000); old.sync()
            check(isDown(new.sync(launch: true)) && new.text == "REAL", "it is downloaded")
            check(isNothing(new.sync()), "and nothing is left to do")
        }
        scene("Hinoki 2 left the empty save in the cloud") { old, new, root in
            old.play("REAL", at: 1000, size: 50000); old.sync()
            let folder = old.cloud.appendingPathComponent("PS Vita")
            new.play("empty", at: 2000, size: 10)
            try! fm.removeItem(at: folder.appendingPathComponent("PCSE00120"))
            try! fm.copyItem(at: new.save, to: folder.appendingPathComponent("PCSE00120"))
            try! JSONSerialization.data(withJSONObject: ["modified": 2000.0, "device": "New", "title": "A Game", "files": 2]).write(to: folder.appendingPathComponent("PCSE00120.hinoki.json"))
            let q = question(old.sync())
            check(q?.reason == .holdsLess && old.text == "REAL", "the old phone asks and keeps its save")
            check(isDown(old.engine.answer(q!, .cloud, gate: CloudGate())) && everywhere("REAL", old.backups), "a wrong answer leaves it in Save Backups")
            let back = old.engine.olderSaves(old.item).first { read($0.folder) == "REAL" }
            check(back != nil && isUp(old.engine.restore(back!, for: old.item)) && old.text == "REAL", "and it can be had back")
        }
        scene("The same on a phone that knows the sizes") { old, new, _ in
            old.play("REAL", at: 1000, size: 50000); old.sync()
            new.sync(); new.play("empty", at: 2000, size: 10)
            check(question(new.sync())?.reason == .holdsLess, "a save that lost most of itself asks")
        }
        scene("Only one file was emptied") { old, new, _ in
            for device in [old] { device.play("REAL", at: 1000, size: 5000); try! Data(count: 90000).write(to: device.save.appendingPathComponent("photos.bin")) }
            old.sync(); new.sync()
            new.play("", at: 5_000_000_000, size: 10)
            check(question(new.sync())?.reason == .holdsLess, "it asks, although most of the data is still there")
        }
        scene("The info file can't be read yet") { old, new, _ in
            old.play("REAL", at: 1000); old.sync()
            let info = new.cloud.appendingPathComponent("PS Vita/PCSE00120.hinoki.json")
            let data = try! Data(contentsOf: info)
            try! Data().write(to: info)
            new.play("empty", at: 2000)
            check(isFailed(new.sync()) && read(new.cloud.appendingPathComponent("PS Vita/PCSE00120")) == "REAL", "nothing is uploaded over it")
            try! fm.removeItem(at: info)
            check(question(new.sync()) != nil, "nor when it is missing")
            try! data.write(to: info)
            check(question(new.sync()) != nil, "asks when it is there")
        }
        scene("Half of the cloud save has arrived") { old, new, _ in
            old.play("REAL", at: 1000); old.sync()
            let file = new.cloud.appendingPathComponent("PS Vita/PCSE00120/data.bin")
            let data = try! Data(contentsOf: file)
            try! fm.removeItem(at: file)
            check(isFailed(new.sync()) && new.text == nil, "nothing is put in place")
            try! Data("RE".utf8).write(to: file)
            check(isFailed(new.sync()) && new.text == nil, "nor when a file is old")
            try! data.write(to: file)
            check(isDown(new.sync()) && new.text == "REAL", "all of it is")
        }
        scene("Both changed") { old, new, _ in
            old.play("A", at: 1000); old.sync(); new.sync()
            old.play("B", at: 2000); new.play("C", at: 1500)
            check(isUp(old.sync()), "one goes up")
            let q = question(new.sync())
            check(q?.reason == .bothChanged && new.text == "C", "the other asks")
            check(isUp(new.engine.answer(q!, .device, gate: CloudGate())), "keeps its own")
            check(everywhere("B", new.cloud.appendingPathComponent("Older saves")), "the other one is kept")
            check(isDown(old.sync()) && old.text == "C" && everywhere("B", old.backups), "and reaches the first")
        }
        scene("The same save on both (a restored phone)") { old, new, _ in
            old.play("REAL", at: 1000); old.sync()
            new.play("REAL", at: 9000)
            check(isNothing(new.sync()) && isNothing(new.sync()), "no question")
        }
        scene("The save was deleted here") { old, new, _ in
            old.play("REAL", at: 1000, size: 50000); old.sync()
            try! fm.removeItem(at: old.save)
            check(isNothing(old.sync()) && old.text == nil, "Sync now leaves it alone")
            let q = question(old.sync(launch: true))
            check(q?.reason == .deletedHere, "the start of the game asks")
            _ = old.engine.answer(q!, .startOver, gate: CloudGate())
            check(isNothing(old.sync(launch: true)), "only once")
            old.play("again", at: 2000, size: 10)
            check(isUp(old.sync()) && everywhere("REAL", old.cloud.appendingPathComponent("Older saves")), "the new one goes up, the old one is kept")
        }
        scene("The game runs, or started without waiting") { old, new, _ in
            old.play("REAL", at: 1000); old.sync()
            let gate = CloudGate(); gate.close()
            check(isFailed(new.engine.sync(new.item, gate: gate)) && new.text == nil, "a late download is dropped")
            CloudGate.setRunning(new.item)
            check(isFailed(new.sync()) && new.text == nil, "nothing changes under a running game")
            CloudGate.setRunning(nil)
            check(isDown(new.sync()), "afterwards it does")
        }
        scene("Hinoki was closed in the middle of a swap") { old, _, _ in
            old.play("REAL", at: 1000); old.sync()
            try! fm.moveItem(at: old.save, to: old.save.deletingLastPathComponent().appendingPathComponent("PCSE00120.replaced"))
            check(isNothing(old.sync(launch: true)) && old.text == "REAL", "the save is back")
        }
        scene("The backup can't be written") { old, new, _ in
            old.play("REAL", at: 1000); old.sync(); new.sync(); old.play("B", at: 2000); old.sync()
            try! Data().write(to: new.backups)
            check(isFailed(new.sync()) && new.text == "REAL", "the save here stays")
        }
        try? fm.removeItem(at: base)
        print(failures == 0 ? "All good" : "\(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}
