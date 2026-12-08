import Foundation
import UserNotifications

/// Deep check (Shoot mode): reads every file on a memory card and each copy of it in the shoot's main and
/// backup folders, and compares xxHash64 fingerprints of the contents. Read-only: it never writes to any drive.
/// The card file and all its copies are read at the same time (the check takes as long as the slowest drive, not
/// the sum). With the shoot's `deepLater` (default on) only the main folder is compared during the shoot; the card's
/// fingerprints are saved (`deep.hashes`) and the backups (`deep.later`, also any that weren't connected) are checked
/// later against them (`startLater`), even after the card was formatted.
/// Checks run one at a time; a card's result is saved in the shoot (`cards[i]["deep"]`, or in a card log round).
final class DeepCheck {
    static let shared = DeepCheck()

    private let queue = DispatchQueue(label: "drivedex.deep", qos: .utility)
    private lazy var db = DB()                       // only touched on `queue`
    private let lock = NSLock()
    private var live: [String: [String: Any]] = [:]  // card key (or "later:" + key) -> progress shown in the app
    private var stopKeys = Set<String>()

    private struct Stop: Error { let reason: String }
    private struct ReadFailed: Error { let message: String }

    /// Live progress of queued / running checks, by card key.
    func state() -> [String: [String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return live
    }

    /// Queues a deep check of one card. Returns an error message, or nil.
    func start(shoot uuid: String, card key: String) -> String? {
        guard queueJob(key, uuid) else { return nil }
        queue.async { self.run(uuid, key) }
        return nil
    }

    /// Queues the later check of the backups of a card round (current card or a card log round, by its key).
    func startLater(shoot uuid: String, card key: String) -> String? {
        guard queueJob("later:" + key, uuid) else { return nil }
        queue.async { self.runLater(uuid, key) }
        return nil
    }

    private func queueJob(_ k: String, _ uuid: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if live[k] != nil { return false }          // already queued or running
        live[k] = ["phase": "queued", "uuid": uuid]
        stopKeys.remove(k)
        return true
    }

    func stop(_ key: String) {
        lock.lock(); stopKeys.insert(key); lock.unlock()
    }

    private func setLive(_ key: String, _ values: [String: Any]) {
        lock.lock(); live[key, default: [:]].merge(values) { _, new in new }; lock.unlock()
    }

    private func addDone(_ key: String, _ n: Int) {
        lock.lock()
        let d = (live[key]?["done"] as? Int64 ?? 0) + Int64(n)
        live[key]?["done"] = d
        lock.unlock()
    }

    private func stopReason(_ key: String, _ mounts: [URL]) -> String? {
        lock.lock(); let asked = stopKeys.contains(key); lock.unlock()
        if asked { return "Stopped" }
        if mounts.contains(where: { Scanner.shared.isEjecting($0) || !FileManager.default.fileExists(atPath: $0.path) }) {
            return "Stopped: a drive was ejected or disconnected"
        }
        return nil
    }

    static func hex(_ v: UInt64) -> String { String(format: "%016llx", v) }

    // MARK: - reading

    /// Fingerprint of a file's contents, read straight from the drive (caching off).
    private func fingerprint(_ url: URL, key: String, mounts: [URL]) throws -> UInt64 {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw ReadFailed(message: String(cString: strerror(errno))) }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)
        let size = 8 << 20
        let buf = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        defer { buf.deallocate() }
        var x = XXH64()
        var sinceCheck = 0
        while true {
            let n = read(fd, buf, size)
            if n < 0 {
                if errno == EINTR { continue }
                throw ReadFailed(message: String(cString: strerror(errno)))
            }
            if n == 0 { break }
            x.update(UnsafeRawBufferPointer(start: buf, count: n))
            addDone(key, n)
            sinceCheck += n
            if sinceCheck >= 64 << 20 {
                sinceCheck = 0
                if let r = stopReason(key, mounts) { throw Stop(reason: r) }
            }
        }
        return x.digest()
    }

    private struct FileItem { let url: URL; let rel: String; let name: String; let size: Int64 }

    /// Regular files under `root` (hidden files and macOS helper files left out, like a scan).
    private func listFiles(_ root: URL, include: (String, String) -> Bool = { _, _ in true }) -> [FileItem] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        let opts: FileManager.DirectoryEnumerationOptions = Settings.includeHidden ? [] : [.skipsHiddenFiles]
        guard let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: opts,
                                                      errorHandler: { _, _ in true }) else { return [] }
        let rootPath = root.standardizedFileURL.path
        var out: [FileItem] = []
        for case let u as URL in en {
            let n = u.lastPathComponent
            if n.hasPrefix("._") || n == ".DS_Store" || n == ".Spotlight-V100" || n == ".fseventsd" || n == ".Trashes" {
                if n.hasPrefix(".") && n != ".DS_Store" && !n.hasPrefix("._") { en.skipDescendants() }
                continue
            }
            guard let v = try? u.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
            let full = u.standardizedFileURL.path
            var rel = full.hasPrefix(rootPath) ? String(full.dropFirst(rootPath.count)) : full
            if rel.hasPrefix("/") { rel.removeFirst() }
            if !include(n, (rel as NSString).deletingLastPathComponent) { continue }
            out.append(FileItem(url: u, rel: rel, name: n, size: Int64(v.fileSize ?? 0)))
        }
        return out
    }

    // MARK: - destinations

    private struct Dest { let name: String; let path: String; let mount: URL?; let root: URL?; var index: [String: [URL]] = [:] }

    /// The shoot's main folder and backup folders, in order (root nil = not connected / not on this Mac).
    private func destinations(_ shoot: [String: Any], online: [String: VolumeInfo]) -> [Dest] {
        var specs: [[String: Any]] = []
        if let m = shoot["main"] as? [String: Any] { specs.append(m) }
        specs += shoot["backups"] as? [[String: Any]] ?? []
        return specs.map { spec in
            if spec["local"] as? Bool == true {
                let root = Shoots.localRoot(spec)
                return Dest(name: Shoots.localName(spec), path: spec["path"] as? String ?? "",
                            mount: root == nil ? nil : URL(fileURLWithPath: "/"), root: root)
            }
            let k = spec["key"] as? String ?? ""
            let path = (spec["path"] as? String ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            let name = db.row("SELECT COALESCE(NULLIF(label,''), name) AS n FROM drives WHERE key=?", [k])?["n"] as? String ?? "?"
            guard let v = online[k] else { return Dest(name: name, path: path, mount: nil, root: nil) }
            return Dest(name: name, path: path, mount: v.url, root: path.isEmpty ? v.url : v.url.appendingPathComponent(path, isDirectory: true))
        }
    }

    private func index(_ dests: inout [Dest], only: Set<Int>) {
        for i in dests.indices where only.contains(i) {
            guard let root = dests[i].root else { continue }
            var idx: [String: [URL]] = [:]
            for f in listFiles(root) { idx[matchKey(f.name) + "\u{0}" + String(f.size), default: []].append(f.url) }
            dests[i].index = idx
        }
    }

    // MARK: - the check

    private func run(_ uuid: String, _ key: String) {
        let t0 = Date()
        defer { lock.lock(); live.removeValue(forKey: key); stopKeys.remove(key); lock.unlock() }
        guard let shoot = Shoots.get(db, uuid) else { return }
        let online = Scanner.onlineMap()
        guard let card = online[key] else {
            save(uuid, key, ["state": "error", "error": "The card isn't connected.", "at": Date().timeIntervalSince1970]); return
        }

        var dests = destinations(shoot, online: online)
        // During the shoot only the main folder is read (backups later, from the saved fingerprints).
        let mainOnly = shoot["deepLater"] as? Bool ?? true
        let active = Set(dests.indices.filter { dests[$0].root != nil && (!mainOnly || $0 == 0) })
        let mounts = [card.url] + active.compactMap { dests[$0].mount }

        setLive(key, ["phase": "listing", "started": t0.timeIntervalSince1970])
        let skip = Shoots.skipSet((shoot["cards"] as? [[String: Any]] ?? []).first { $0["key"] as? String == key } ?? [:])
        let files = listFiles(card.url) { Shoots.counts($0, parent: $1, shoot: shoot) }   // only what the shoot checks
            .filter { skip.isEmpty || !skip.contains($0.rel + "\u{0}" + String($0.size)) }   // minus files set aside
        index(&dests, only: active)
        let cardBytes = files.reduce(Int64(0)) { $0 + $1.size }
        setLive(key, ["phase": "checking", "total": cardBytes * Int64(1 + active.count), "done": Int64(0), "files": files.count,
                      "mainOnly": mainOnly && dests.count > 1])

        var ok = [Int](repeating: 0, count: dests.count)
        var missing = [Int](repeating: 0, count: dests.count)
        var different = [Int](repeating: 0, count: dests.count)
        var problems: [[String: Any]] = []
        var hashes: [String: String] = [:]
        var unreadable = 0
        var stoppedReason: String? = nil

        fileLoop: for (n, f) in files.enumerated() {
            if let r = stopReason(key, mounts) { stoppedReason = r; break }
            setLive(key, ["file": f.rel, "index": n + 1])
            // Read the card file and every candidate copy at the same time (usually all on different drives).
            let fk = matchKey(f.name) + "\u{0}" + String(f.size)
            var jobs: [(dest: Int, url: URL)] = [(-1, f.url)]
            for j in active.sorted() { for c in dests[j].index[fk] ?? [] { jobs.append((j, c)) } }
            var results = [Result<UInt64, Error>](repeating: .failure(ReadFailed(message: "not read")), count: jobs.count)
            let rLock = NSLock()
            DispatchQueue.concurrentPerform(iterations: jobs.count) { i in
                let r = Result { try self.fingerprint(jobs[i].url, key: key, mounts: mounts) }
                rLock.lock(); results[i] = r; rLock.unlock()
            }
            for r in results { if case .failure(let e as Stop) = r { stoppedReason = e.reason; break fileLoop } }
            let want: UInt64
            switch results[0] {
            case .success(let v): want = v
            case .failure(let e):
                let msg = (e as? ReadFailed)?.message ?? e.localizedDescription
                unreadable += 1
                problems.append(["name": f.name, "parent": (f.rel as NSString).deletingLastPathComponent, "size": f.size,
                                 "dest": -1, "reason": "Couldn't read it on the card: \(msg)"])
                continue
            }
            hashes[f.rel + "\u{0}" + String(f.size)] = Self.hex(want)
            for j in active.sorted() {
                let mine = jobs.indices.filter { jobs[$0].dest == j }
                if mine.isEmpty {
                    missing[j] += 1
                    if problems.count < 300 {
                        problems.append(["name": f.name, "parent": (f.rel as NSString).deletingLastPathComponent, "size": f.size, "dest": j,
                                         "reason": "No copy with the same name and size"])
                    }
                    continue
                }
                var detail = ""
                var match = false
                for i in mine {
                    switch results[i] {
                    case .success(let v): if v == want { match = true }
                    case .failure(let e): detail = (e as? ReadFailed)?.message ?? e.localizedDescription
                    }
                }
                if match { ok[j] += 1; continue }
                different[j] += 1
                if problems.count < 300 {
                    problems.append(["name": f.name, "parent": (f.rel as NSString).deletingLastPathComponent, "size": f.size, "dest": j,
                                     "reason": detail.isEmpty ? "The copy's contents are different" : "Couldn't read the copy: \(detail)"])
                }
            }
        }

        let bad = unreadable + different.reduce(0, +) + missing.reduce(0, +)
        let later = dests.indices.filter { !active.contains($0) }
        let state: String
        if stoppedReason != nil { state = "stopped" }
        else if files.isEmpty { state = "empty" }
        else if bad > 0 { state = "problems" }
        else if !later.isEmpty { state = "partial" }
        else { state = "verified" }
        var destResults: [[String: Any]] = []
        for j in dests.indices {
            destResults.append(["name": dests[j].name, "path": dests[j].path, "connected": active.contains(j),
                                "later": !active.contains(j), "ok": ok[j], "missing": missing[j], "different": different[j]])
        }
        var result: [String: Any] = [
            "state": state, "at": Date().timeIntervalSince1970, "seconds": Date().timeIntervalSince(t0),
            "mac": SyncFolder.machine, "files": files.count, "bytes": cardBytes, "unreadable": unreadable,
            "dests": destResults, "problems": problems, "stopped": stoppedReason ?? "",
        ]
        if state == "partial" { result["later"] = later; result["hashes"] = hashes }   // for checking the backups later
        save(uuid, key, result)

        let label = ((shoot["cards"] as? [[String: Any]] ?? []).first { $0["key"] as? String == key }?["label"] as? String) ?? card.name
        let msg: String
        switch state {
        case "verified": msg = "\(label): deep check passed. Every file matches on all copies, safe to format."
        case "partial":
            msg = active.contains(0) && later.count == dests.count - 1 && mainOnly
                ? "\(label): every file matches on the main drive. Check the backups later (the fingerprints are saved)."
                : "\(label): every file matches on the connected copies. The others can be checked later."
        case "problems": msg = "\(label): deep check found \(bad) problem\(bad == 1 ? "" : "s"). Don't format the card yet."
        case "stopped": msg = "\(label): deep check \(stoppedReason?.lowercased() ?? "stopped")."
        default: msg = "\(label): the card is empty."
        }
        notify(msg)
    }

    /// Checks the backups of a round that was deep-checked with "backups later", against the saved fingerprints.
    /// The card isn't needed. Each pending backup that's connected now is read; the others stay pending.
    private func runLater(_ uuid: String, _ key: String) {
        let lk = "later:" + key
        let t0 = Date()
        defer { lock.lock(); live.removeValue(forKey: lk); stopKeys.remove(lk); lock.unlock() }
        guard let shoot = Shoots.get(db, uuid), var deep = Self.deepOf(shoot, key) else { return }
        let hashes = deep["hashes"] as? [String: String] ?? [:]
        let pending = (deep["later"] as? [Any] ?? []).compactMap { ($0 as? Int) ?? ($0 as? NSNumber)?.intValue }
        var dests = destinations(shoot, online: Scanner.onlineMap())
        let active = Set(pending.filter { $0 < dests.count && dests[$0].root != nil })
        guard !active.isEmpty, !hashes.isEmpty else { return }
        let mounts = active.compactMap { dests[$0].mount }
        setLive(lk, ["phase": "listing", "started": t0.timeIntervalSince1970])
        index(&dests, only: active)
        let items: [(name: String, parent: String, size: Int64, hash: String)] = hashes.compactMap { k, h in
            let parts = k.split(separator: "\u{0}", maxSplits: 1).map(String.init)
            guard parts.count == 2, let size = Int64(parts[1]) else { return nil }
            return ((parts[0] as NSString).lastPathComponent, (parts[0] as NSString).deletingLastPathComponent, size, h)
        }
        let total = items.reduce(Int64(0)) { $0 + $1.size } * Int64(active.count)
        setLive(lk, ["phase": "checking", "total": total, "done": Int64(0), "files": items.count])

        var ok = [Int: Int](), missing = [Int: Int](), different = [Int: Int]()
        var problems = deep["problems"] as? [[String: Any]] ?? []
        var stopped: String? = nil
        let pLock = NSLock()
        let order = active.sorted()
        fileLoop: for (n, f) in items.enumerated() {
            if let r = stopReason(lk, mounts) { stopped = r; break }
            setLive(lk, ["file": f.parent.isEmpty ? f.name : f.parent + "/" + f.name, "index": n + 1])
            let fk = matchKey(f.name) + "\u{0}" + String(f.size)
            var stopHere: String? = nil
            DispatchQueue.concurrentPerform(iterations: order.count) { i in
                let j = order[i]
                let cands = dests[j].index[fk] ?? []
                var result = cands.isEmpty ? "missing" : "different", detail = ""
                for c in cands {
                    do { if Self.hex(try self.fingerprint(c, key: lk, mounts: mounts)) == f.hash { result = "ok"; break } }
                    catch let s as Stop { pLock.lock(); stopHere = s.reason; pLock.unlock(); return }
                    catch { detail = (error as? ReadFailed)?.message ?? error.localizedDescription }
                }
                pLock.lock()
                switch result {
                case "ok": ok[j, default: 0] += 1
                case "missing": missing[j, default: 0] += 1
                default: different[j, default: 0] += 1
                }
                if result != "ok" && problems.count < 300 {
                    problems.append(["name": f.name, "parent": f.parent, "size": f.size, "dest": j,
                                     "reason": result == "missing" ? "No copy with the same name and size"
                                        : detail.isEmpty ? "The copy's contents are different" : "Couldn't read the copy: \(detail)"])
                }
                pLock.unlock()
            }
            if let r = stopHere { stopped = r; break fileLoop }
        }

        let label = Self.labelOf(shoot, key)
        if let r = stopped { notify("\(label): backup check \(r.lowercased())."); return }   // nothing saved; try again later
        var dr = deep["dests"] as? [[String: Any]] ?? []
        for j in order where j < dr.count {
            dr[j]["connected"] = true; dr[j]["later"] = false
            dr[j]["ok"] = ok[j] ?? 0; dr[j]["missing"] = missing[j] ?? 0; dr[j]["different"] = different[j] ?? 0
            dr[j]["at"] = Date().timeIntervalSince1970; dr[j]["mac"] = SyncFolder.machine
        }
        let left = pending.filter { !active.contains($0) }
        let bad = order.reduce(0) { $0 + (missing[$1] ?? 0) + (different[$1] ?? 0) }
        deep["dests"] = dr; deep["problems"] = problems; deep["later"] = left
        deep["laterAt"] = Date().timeIntervalSince1970
        if bad > 0 { deep["state"] = "problems" }
        else if left.isEmpty { deep["state"] = "verified" }
        if left.isEmpty || bad > 0 { deep.removeValue(forKey: "hashes"); if bad > 0 { deep["later"] = [Int]() } }
        Self.setDeep(db, uuid, key, deep)
        notify(bad > 0 ? "\(label): \(bad) file\(bad == 1 ? "" : "s") on the backups don't match the card's fingerprints."
               : left.isEmpty ? "\(label): the backups match too. Every copy is verified."
               : "\(label): the connected backups match. Connect the others to check them too.")
    }

    // MARK: - saving

    private func notify(_ msg: String) {
        let c = UNMutableNotificationContent()
        c.title = "DriveDex"
        c.body = msg
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    private func save(_ uuid: String, _ key: String, _ result: [String: Any]) {
        guard var s = Shoots.get(db, uuid) else { return }
        var cards = s["cards"] as? [[String: Any]] ?? []
        guard let i = cards.firstIndex(where: { $0["key"] as? String == key }) else { return }
        cards[i]["deep"] = result
        s["cards"] = cards
        Shoots.put(db, s)
    }

    /// The deep check result of a round: the current round of a card, or a round in a card's log (by its card key).
    static func deepOf(_ s: [String: Any], _ key: String) -> [String: Any]? {
        for c in s["cards"] as? [[String: Any]] ?? [] {
            if c["key"] as? String == key { return c["deep"] as? [String: Any] }
            for h in c["history"] as? [[String: Any]] ?? [] where h["key"] as? String == key { return h["deep"] as? [String: Any] }
        }
        return nil
    }

    static func labelOf(_ s: [String: Any], _ key: String) -> String {
        for c in s["cards"] as? [[String: Any]] ?? [] {
            let rounds = c["history"] as? [[String: Any]] ?? []
            if c["key"] as? String == key { return c["label"] as? String ?? "Card" }
            if let i = rounds.firstIndex(where: { $0["key"] as? String == key }) { return "\(c["label"] as? String ?? "Card"), round \(i + 1)" }
        }
        return "Card"
    }

    static func setDeep(_ db: DB, _ uuid: String, _ key: String, _ deep: [String: Any]) {
        guard var s = Shoots.get(db, uuid) else { return }
        var cards = s["cards"] as? [[String: Any]] ?? []
        outer: for i in cards.indices {
            if cards[i]["key"] as? String == key { cards[i]["deep"] = deep; break }
            var rounds = cards[i]["history"] as? [[String: Any]] ?? []
            for r in rounds.indices where rounds[r]["key"] as? String == key {
                rounds[r]["deep"] = deep; cards[i]["history"] = rounds; break outer
            }
        }
        s["cards"] = cards
        Shoots.put(db, s)
    }
}
