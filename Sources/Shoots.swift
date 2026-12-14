import Foundation

/// Shoot mode: a named session (e.g. "XP shoot") with one main folder and some backup folders.
/// While a shoot is active on this Mac, every new local drive that gets plugged in (memory cards) is
/// catalogued straight away and added to the shoot. DriveDex then shows, card by card, whether all of
/// its files are on the main drive and on every backup ("safe to format"). DriveDex never copies or
/// changes anything: the copying is done with the Finder or a copy tool.
///
/// Stored in the `shoots` table as JSON (drives referenced by key, so it means the same on every Mac)
/// and shared between Macs as `shoots.json` in the sync folder (newest version of each shoot wins).
enum Shoots {
    static let proxyExts: Set<String> = ["lrv", "lrf", "thm"]

    /// What counts on a memory card when a shoot checks "only photos, videos and audio" (the default): camera RAW
    /// and JPEG/HEIF photos, video files and audio recordings. Everything else (thumbnails, previews such as LRV/LRF,
    /// index and database files, XML/SRT sidecars) is ignored, because people usually don't copy those.
    static let mediaExts: Set<String> = [
        // photos: RAW from all major brands, DNG, JPEG, HEIF, TIFF
        "arw", "srf", "sr2", "cr2", "cr3", "crw", "nef", "nrw", "raf", "orf", "rw2", "rwl", "pef", "srw", "x3f", "3fr",
        "fff", "iiq", "erf", "mef", "mos", "dcr", "kdc", "raw", "gpr", "dng", "jpg", "jpeg", "heic", "heif", "hif", "tif", "tiff",
        // video
        "mp4", "mov", "mxf", "mts", "m2ts", "m4v", "avi", "mkv", "braw", "r3d", "crm", "insv", "insp", "360", "mpg", "mpeg", "3gp",
        // audio recorders
        "wav", "bwf", "aif", "aiff", "flac", "mp3", "m4a",
    ]

    /// Whether a file on a card is part of the check, for this shoot.
    /// Camera folders that only hold previews (thumbnails, proxy clips), not footage: ignored with "media only".
    static let previewFolders: Set<String> = ["thmbnl", "thumbnail", "thumbnails", ".thumbnails", "proxy", "proxies"]
    static func inPreviewFolder(_ parent: String) -> Bool {
        let parts = parent.lowercased().split(separator: "/").map(String.init)
        if parts.contains(where: { previewFolders.contains($0) }) { return true }
        // Sony: M4ROOT/SUB and XDROOT/Sub hold low-resolution proxy clips
        if let i = parts.firstIndex(where: { $0 == "m4root" || $0 == "xdroot" }), parts.dropFirst(i + 1).first == "sub" { return true }
        return false
    }

    static func counts(_ name: String, parent: String = "", shoot s: [String: Any]) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        if s["mediaOnly"] as? Bool ?? true { return mediaExts.contains(ext) && !inPreviewFolder(parent) }
        return !(s["skipProxies"] as? Bool ?? true) || !proxyExts.contains(ext)
    }

    static var activeID: String {
        get { Settings.d.string(forKey: "activeShoot") ?? "" }
        set { Settings.d.set(newValue, forKey: "activeShoot") }
    }

    static func ensureTable(_ db: DB) {
        _ = db.exec("CREATE TABLE IF NOT EXISTS shoots(uuid TEXT PRIMARY KEY, json TEXT, updated REAL)")
    }

    static func all(_ db: DB, includeDeleted: Bool = false) -> [[String: Any]] {
        ensureTable(db)
        return db.rows("SELECT json FROM shoots ORDER BY updated DESC").compactMap { r in
            guard let s = r["json"] as? String, let data = s.data(using: .utf8),
                  let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            if !includeDeleted && o["deleted"] as? Bool == true { return nil }
            return o
        }
    }

    static func get(_ db: DB, _ uuid: String) -> [String: Any]? {
        ensureTable(db)
        guard let s = db.row("SELECT json FROM shoots WHERE uuid=?", [uuid])?["json"] as? String,
              let data = s.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// Saves a shoot (stamping `updated` unless `keepStamp`) and shares it.
    static func put(_ db: DB, _ shoot: [String: Any], keepStamp: Bool = false) {
        ensureTable(db)
        var s = shoot
        guard let uuid = s["uuid"] as? String, !uuid.isEmpty else { return }
        if !keepStamp { s["updated"] = Date().timeIntervalSince1970 }
        guard let data = try? JSONSerialization.data(withJSONObject: s), let json = String(data: data, encoding: .utf8) else { return }
        db.run("INSERT OR REPLACE INTO shoots(uuid, json, updated) VALUES(?,?,?)", [uuid, json, s["updated"] as? Double ?? 0])
        if !keepStamp { Scanner.shared.exportShoots() }
    }

    /// Keys of all drives that are memory cards of some shoot -> name of the newest such shoot.
    static func cardKeys(_ db: DB) -> [String: String] {
        var out: [String: String] = [:]
        for s in all(db).reversed() {
            for c in s["cards"] as? [[String: Any]] ?? [] { if let k = c["key"] as? String { out[k] = s["name"] as? String ?? "" } }
        }
        return out
    }

    /// A destination can also be a folder on a Mac's internal drive: {"local": true, "mac": <computer name>,
    /// "path": <full path>}. It's only checked on that Mac (live); other Macs just show where it is.
    static func localRoot(_ spec: [String: Any]) -> URL? {
        guard spec["local"] as? Bool == true, (spec["mac"] as? String) == SyncFolder.machine,
              let p = spec["path"] as? String, !p.isEmpty else { return nil }
        return URL(fileURLWithPath: p, isDirectory: true)
    }

    static func localName(_ spec: [String: Any]) -> String { "\(spec["mac"] as? String ?? "Mac") · internal drive" }

    static func destKeys(_ s: [String: Any]) -> [String] {
        var keys: [String] = []
        if let m = s["main"] as? [String: Any], let k = m["key"] as? String { keys.append(k) }
        for b in s["backups"] as? [[String: Any]] ?? [] { if let k = b["key"] as? String { keys.append(k) } }
        return keys
    }

    /// Camera folders that mark a drive as a memory card (photo cameras, Sony, Canon, Panasonic, DJI, GoPro, Blackmagic…).
    static let cardMarkers = ["DCIM", "PRIVATE", "CLIP", "M4ROOT", "XDROOT", "AVCHD", "CONTENTS", "MISC", "CANONMSC", "DJI", "Blackmagic"]

    static func looksLikeCard(_ v: VolumeInfo) -> Bool {
        let fm = FileManager.default
        return cardMarkers.contains { fm.fileExists(atPath: v.url.appendingPathComponent($0).path) }
    }

    /// Adds a drive to a shoot as a memory card (no-op if it's already one).
    // MARK: - one row per physical card

    /// Card names many cards share: they don't identify a card.
    static let genericNames: Set<String> = ["no name", "untitled", "sd card", "sd_card", "sdcard", "eos_digital", "dji", "gopro",
                                            "card", "sdxc", "sdhc", "nikon", "canon", "lumix", "sony", "memory card", "removable", "disk"]
    static func isGeneric(_ n: String) -> Bool {
        let t = n.trimmingCharacters(in: .whitespaces).lowercased()
        return t.isEmpty || genericNames.contains(t) || t.range(of: #"^untitled( \d+)?$"#, options: .regularExpression) != nil
    }
    /// The name this card row's card has now, or will have after the format DriveDex did.
    static func nextName(_ c: [String: Any]) -> String {
        ((c["ready"] as? [String: Any])?["name"] as? String) ?? ((c["formatted"] as? [String: Any])?["name"] as? String) ?? (c["vol"] as? String ?? "")
    }

    /// Key of a card file the user set aside ("not part of this shoot"): path on the card + size.
    static func skipKey(_ parent: String, _ name: String, _ size: Int64) -> String {
        (parent.isEmpty ? name : parent + "/" + name) + "\u{0}" + String(size)
    }
    /// A deep check that verified the card against the main folder (the backups may still be pending, "later").
    static func deepMainOK(_ deep: [String: Any]?) -> Bool {
        guard let d = deep else { return false }
        if d["state"] as? String == "verified" { return true }
        guard d["state"] as? String == "partial", let m = (d["dests"] as? [[String: Any]])?.first else { return false }
        func n(_ k: String) -> Int { (m[k] as? Int) ?? (m[k] as? NSNumber)?.intValue ?? 0 }
        return m["connected"] as? Bool == true && n("missing") == 0 && n("different") == 0 && n("ok") > 0
    }
    static func skipSet(_ c: [String: Any]) -> Set<String> { Set(c["skip"] as? [String] ?? []) }

    /// Counted files and bytes in a card's catalog.
    static func cardStats(_ db: DB, key: String, shoot s: [String: Any], skip: Set<String> = []) -> (Int, Int64) {
        guard let d = db.row("SELECT id, gen FROM drives WHERE key=?", [key]), let id = d["id"] as? Int, let gen = d["gen"] as? Int else { return (0, 0) }
        var n = 0, b: Int64 = 0
        for r in db.rows("SELECT name, parent, size FROM entries WHERE drive_id=? AND gen=? AND is_dir <> 1", [id, gen]) {
            let name = r["name"] as? String ?? "", parent = r["parent"] as? String ?? "", size = Int64(r["size"] as? Int ?? 0)
            if counts(name, parent: parent, shoot: s) && !skip.contains(skipKey(parent, name, size)) { n += 1; b += size }
        }
        return (n, b)
    }

    /// A record of the card's current round, for its history (the log).
    static func roundSnapshot(_ db: DB, _ c: [String: Any], shoot s: [String: Any], state: String? = nil) -> [String: Any] {
        let key = c["key"] as? String ?? ""
        let (n, b) = cardStats(db, key: key, shoot: s, skip: skipSet(c))
        var r: [String: Any] = ["key": key, "vol": c["vol"] ?? "", "start": c["roundStart"] ?? c["added"] ?? 0,
                                "end": Date().timeIntervalSince1970, "files": n, "bytes": b, "mac": c["mac"] ?? ""]
        if let deep = c["deep"] as? [String: Any] {
            // Backups still to check against the saved fingerprints: keep the whole result for the later check.
            if !(deep["later"] as? [Any] ?? []).isEmpty, deep["hashes"] != nil { r["deep"] = deep }
            else { r["deep"] = ["state": deep["state"] ?? "", "at": deep["at"] ?? 0] as [String: Any] }
        }
        if let f = c["formatted"] { r["formatted"] = f }
        if let st = state { r["state"] = st }
        if let sk = c["skip"] as? [String], !sk.isEmpty { r["skipped"] = sk.count }
        return r
    }

    /// The card in row `c` starts a new round with a new identity (after formatting): the round so far goes to its history.
    static func startRound(_ db: DB, card c: inout [String: Any], shoot s: [String: Any], newKey: String, vol: String,
                           state: String? = nil, start: Any? = nil) {
        var hist = c["history"] as? [[String: Any]] ?? []
        hist.append(roundSnapshot(db, c, shoot: s, state: state))
        c["history"] = Array(hist.suffix(300))
        c["key"] = newKey; c["vol"] = vol; c["roundStart"] = start ?? Date().timeIntervalSince1970; c["mac"] = SyncFolder.machine
        for k in ["deep", "formatted", "ready", "skip"] { c.removeValue(forKey: k) }
    }

    /// A row this newly plugged-in card continues: same fixed name as that row's card (or the name DriveDex formatted
    /// it with), and that row's card isn't connected right now.
    static func continuedRow(_ cards: [[String: Any]], vol: String, key: String, online: [String: VolumeInfo]) -> Int? {
        guard !isGeneric(vol) else { return nil }
        let t = vol.lowercased()
        return cards.lastIndex { ($0["key"] as? String) != key && nextName($0).lowercased() == t && online[$0["key"] as? String ?? ""] == nil }
    }

    /// Older shoots: rows that are one physical card (a formatted row whose name the next row has) become one row.
    static func mergeRounds(_ db: DB, _ s: inout [String: Any]) -> Bool {
        let cards = s["cards"] as? [[String: Any]] ?? []
        var out: [[String: Any]] = []
        var changed = false
        for c in cards {
            let vol = (c["vol"] as? String ?? "").lowercased()
            if !isGeneric(vol), let i = out.lastIndex(where: {
                ($0["formatted"] != nil || $0["ready"] != nil) && nextName($0).lowercased() == vol && ($0["key"] as? String) != (c["key"] as? String) }) {
                var r = out[i]
                startRound(db, card: &r, shoot: s, newKey: c["key"] as? String ?? "", vol: c["vol"] as? String ?? "",
                           state: "formatted", start: c["added"])
                for k in ["deep", "formatted", "ready"] { if let v = c[k] { r[k] = v } }
                r["history"] = (r["history"] as? [[String: Any]] ?? []) + (c["history"] as? [[String: Any]] ?? [])
                out[i] = r
                changed = true
            } else {
                out.append(c)
            }
        }
        if changed { s["cards"] = out }
        return changed
    }

    static func addCard(_ db: DB, _ uuid: String, key: String, vol: String) -> Bool {
        guard var s = get(db, uuid), s["deleted"] as? Bool != true else { return false }
        var cards = s["cards"] as? [[String: Any]] ?? []
        if !cards.contains(where: { $0["key"] as? String == key }) {
            if let i = continuedRow(cards, vol: vol, key: key, online: Scanner.onlineMap()) {
                var c = cards[i]                       // the same card again (formatted since): one row, new round
                startRound(db, card: &c, shoot: s, newKey: key, vol: vol, state: "formatted")
                cards[i] = c
            } else {
                cards.append(["key": key, "label": "Card \(cards.count + 1)", "vol": vol,
                              "added": Date().timeIntervalSince1970, "mac": SyncFolder.machine])
            }
        }
        s["cards"] = cards
        s["notCards"] = (s["notCards"] as? [String] ?? []).filter { $0 != key }
        put(db, s)
        return true
    }

    /// Called by the scanner before a volume is scanned. Returns the active shoot's name if this drive is one of
    /// its memory cards. A new drive only becomes a card by itself when the shoot has "add cards automatically"
    /// on and the drive looks like a camera card; otherwise DriveDex asks (the normal new-drive notice offers
    /// "Add to <shoot>"). Returns nil for normal drives.
    static func claimCard(_ v: VolumeInfo, db: DB) -> String? {
        let active = activeID
        guard !active.isEmpty, v.kind == "drive", !v.isDiskImage, var s = get(db, active), s["deleted"] as? Bool != true,
              s["done"] as? Bool != true else { return nil }
        if destKeys(s).contains(v.key) { return nil }
        var cards = s["cards"] as? [[String: Any]] ?? []
        if cards.contains(where: { $0["key"] as? String == v.key }) { return s["name"] as? String ?? "" }
        let known = db.row("SELECT id FROM drives WHERE key=?", [v.key]) != nil
        if known && cardKeys(db)[v.key] == nil { return nil }       // a normal drive the user already has
        let notCards = s["notCards"] as? [String] ?? []
        if notCards.contains(v.key) { return nil }                 // the user said "not a card"
        if let i = continuedRow(cards, vol: v.name, key: v.key, online: Scanner.onlineMap()) {
            var c = cards[i]                           // the same card again (it has a fixed name): new round, no question
            startRound(db, card: &c, shoot: s, newKey: v.key, vol: v.name, state: "formatted")
            cards[i] = c
            s["cards"] = cards
            put(db, s)
            return s["name"] as? String ?? ""
        }
        guard s["autoAdd"] as? Bool == true, looksLikeCard(v) else { return nil }   // ask instead
        cards.append(["key": v.key, "label": "Card \(cards.count + 1)", "vol": v.name,
                      "added": Date().timeIntervalSince1970, "mac": SyncFolder.machine])
        s["cards"] = cards
        put(db, s)
        return s["name"] as? String ?? ""
    }

    // MARK: - checking

    private struct Dest {
        let key: String, name: String, path: String, online: Bool
        var live: Bool
        let lastScan: Double?
        var have: Set<String> = []
        var error: String = ""
    }

    private static func fileKey(_ name: String, _ size: Int64) -> String { matchKey(name) + "\u{0}" + String(size) }

    /// Reads the files in a folder on a connected drive (names and sizes only).
    private static func walkLive(_ root: URL, mount: URL, into set: inout Set<String>) -> Bool {
        if Scanner.shared.isEjecting(mount) { return false }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else { return false }
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [],
                                                      errorHandler: { _, _ in true }) else { return false }
        var count = 0
        for case let u as URL in en {
            count += 1
            if count % 200 == 0 && Scanner.shared.isEjecting(mount) { return false }   // being ejected: let go
            let n = u.lastPathComponent
            if n.hasPrefix("._") || n == ".DS_Store" { continue }
            guard let v = try? u.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
            set.insert(fileKey(n, Int64(v.fileSize ?? 0)))
        }
        return true
    }

    /// Card-by-card status of a shoot. Connected destinations are read live (just the shoot folder);
    /// others from their last catalog.
    /// A card for the page: saved fingerprints are left out (only whether there are some).
    private static func lean(_ c: [String: Any]) -> [String: Any] {
        func strip(_ x: [String: Any]) -> [String: Any] {
            guard var d = x["deep"] as? [String: Any], d["hashes"] != nil else { return x }
            var y = x; d.removeValue(forKey: "hashes"); d["hashed"] = true; y["deep"] = d; return y
        }
        var out = strip(c)
        if let h = c["history"] as? [[String: Any]] { out["history"] = h.map(strip) }
        return out
    }

    static func status(_ db: DB, _ uuid: String) -> [String: Any] {
        guard var s = get(db, uuid) else { return ["error": "This shoot doesn't exist any more."] }
        if mergeRounds(db, &s) { put(db, s) }
        let online = Scanner.onlineMap()
        var dests: [Dest] = []
        var specs: [[String: Any]] = []
        if let m = s["main"] as? [String: Any] { specs.append(m) }
        specs += s["backups"] as? [[String: Any]] ?? []
        for spec in specs {
            if spec["local"] as? Bool == true {
                let p = spec["path"] as? String ?? ""
                var dest = Dest(key: spec["key"] as? String ?? "", name: localName(spec), path: (p as NSString).abbreviatingWithTildeInPath,
                                online: localRoot(spec) != nil, live: false, lastScan: nil)
                if let root = localRoot(spec) {
                    var set = Set<String>()
                    if walkLive(root, mount: URL(fileURLWithPath: "/"), into: &set) { dest.have = set } else { dest.error = "Folder not found yet" }
                    dest.live = true
                } else {
                    dest.error = "On \(spec["mac"] as? String ?? "another Mac")'s internal drive: checked on that Mac"
                }
                dests.append(dest)
                continue
            }
            let key = spec["key"] as? String ?? "", path = (spec["path"] as? String ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            let d = db.row("SELECT id, gen, last_scan, COALESCE(NULLIF(label,''), name) AS name FROM drives WHERE key=?", [key])
            var dest = Dest(key: key, name: d?["name"] as? String ?? "?", path: path, online: online[key] != nil,
                            live: false, lastScan: d?["last_scan"] as? Double)
            if let v = online[key] {
                let root = path.isEmpty ? v.url : v.url.appendingPathComponent(path, isDirectory: true)
                var set = Set<String>()
                if walkLive(root, mount: v.url, into: &set) { dest.have = set; dest.live = true }
                else { dest.error = "Folder “\(path)” not found yet" ; dest.live = true }
            } else if let id = d?["id"] as? Int, let gen = d?["gen"] as? Int {
                let sql: String; let args: [Any?]
                if path.isEmpty {
                    sql = "SELECT name, size FROM entries WHERE drive_id=? AND gen=? AND is_dir <> 1"; args = [id, gen]
                } else {
                    sql = "SELECT name, size FROM entries WHERE drive_id=? AND gen=? AND is_dir <> 1 AND (parent=? OR (parent >= ? AND parent < ?))"
                    args = [id, gen, path, path + "/", path + "0"]
                }
                for r in db.rows(sql, args) {
                    dest.have.insert(fileKey(r["name"] as? String ?? "", Int64(r["size"] as? Int ?? 0)))
                }
                if dest.have.isEmpty { dest.error = path.isEmpty ? "Not catalogued yet" : "Folder “\(path)” not in its catalog" }
            } else {
                dest.error = "Drive not catalogued yet"
            }
            dests.append(dest)
        }

        let queued = Scanner.shared.queueState().queued
        let deepLive = DeepCheck.shared.state()
        var cards: [[String: Any]] = []
        var safeCount = 0
        for c in s["cards"] as? [[String: Any]] ?? [] {
            let key = c["key"] as? String ?? ""
            var out = c
            out["online"] = online[key] != nil
            if let l = deepLive[key] { out["deep_live"] = l }
            guard let d = db.row("SELECT id, gen, status, status_detail, last_scan FROM drives WHERE key=?", [key]) else {
                out["state"] = "waiting"; cards.append(out); continue
            }
            out["id"] = d["id"]; out["last_scan"] = d["last_scan"] ?? NSNull()
            let scanning = (d["status"] as? String) == "scanning" || queued.contains(key)
            if scanning { out["state"] = "scanning"; out["detail"] = d["status_detail"] ?? ""; cards.append(out); continue }
            guard let id = d["id"] as? Int, let gen = d["gen"] as? Int, gen > 0 else {
                out["state"] = (d["status"] as? String) == "error" ? "error" : "waiting"
                out["detail"] = d["status_detail"] ?? ""; cards.append(out); continue
            }
            var ignored = 0, skipped = 0
            let skip = skipSet(c)
            var files: [(name: String, parent: String, size: Int64, key: String)] = []
            for r in db.rows("SELECT name, parent, size FROM entries WHERE drive_id=? AND gen=? AND is_dir <> 1", [id, gen]) {
                let n = r["name"] as? String ?? ""
                if !counts(n, parent: r["parent"] as? String ?? "", shoot: s) { ignored += 1; continue }
                let size = Int64(r["size"] as? Int ?? 0)
                if !skip.isEmpty && skip.contains(skipKey(r["parent"] as? String ?? "", n, size)) { skipped += 1; continue }
                files.append((n, r["parent"] as? String ?? "", size, fileKey(n, size)))
            }
            let total = files.reduce(Int64(0)) { $0 + $1.size }
            var per: [[String: Any]] = []
            var safe = !files.isEmpty || skipped > 0     // all set aside: nothing of this shoot left on it
            for dest in dests {
                let missing = files.filter { !dest.have.contains($0.key) }
                let missBytes = missing.reduce(Int64(0)) { $0 + $1.size }
                if !missing.isEmpty { safe = false }
                per.append(["have": files.count - missing.count, "missing": missing.count, "missing_bytes": missBytes,
                            "sample": missing.prefix(200).map { ["name": $0.name, "parent": $0.parent, "size": $0.size] as [String: Any] }])
            }
            if dests.isEmpty { safe = false }
            // A deep check result still applies while the card holds the same data.
            if let deep = c["deep"] as? [String: Any] {
                out["deep_valid"] = (deep["bytes"] as? NSNumber)?.int64Value == total && (deep["files"] as? NSNumber)?.intValue == files.count
                if out["deep_valid"] as? Bool == true, deep["state"] as? String == "problems" { safe = false }
            }
            if safe { safeCount += 1 }
            out["state"] = files.isEmpty && skipped == 0 ? "empty" : safe ? "safe" : "copying"
            out["files"] = files.count; out["bytes"] = total; out["dests"] = per; out["ignored"] = ignored; out["skipped"] = skipped
            cards.append(out)
        }
        return [
            "shoot": s.merging(["cards": (s["cards"] as? [[String: Any]] ?? []).map(lean)]) { _, n in n },
            "dests": dests.map { ["key": $0.key, "name": $0.name, "path": $0.path, "online": $0.online, "live": $0.live,
                                  "last_scan": $0.lastScan ?? 0, "error": $0.error, "files": $0.have.count] as [String: Any] },
            "cards": cards.map(lean), "safe": safeCount, "checked": Date().timeIntervalSince1970, "live": deepLive,
        ]
    }

    // MARK: - sharing between Macs

    static func exportJSON(_ db: DB) -> [String: Any] {
        var m: [String: Any] = [:]
        for s in all(db, includeDeleted: true) { if let u = s["uuid"] as? String { m[u] = s } }
        return ["format": 1, "shoots": m]
    }

    /// Merges shoots from another Mac: the newer version of each shoot wins. Returns true if anything changed.
    @discardableResult
    static func merge(_ db: DB, _ file: [String: Any]) -> Bool {
        var changed = false
        for (uuid, v) in file["shoots"] as? [String: Any] ?? [:] {
            guard let theirs = v as? [String: Any] else { continue }
            let mine = get(db, uuid)
            if (theirs["updated"] as? Double ?? 0) > (mine?["updated"] as? Double ?? 0) {
                put(db, theirs, keepStamp: true); changed = true
            }
        }
        return changed
    }
}

extension Scanner {
    /// Writes all shoots to `shoots.json` in the sync folder (merging what other Macs wrote first).
    func exportShoots() {
        syncQueue.async {
            guard let dir = SyncFolder.url else { return }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.writeShoots(dir)
        }
    }

    func writeShoots(_ dir: URL) {
        let f = dir.appendingPathComponent("shoots.json")
        if let data = try? Data(contentsOf: f), let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            Shoots.merge(syncDB, o)
        }
        if let data = try? JSONSerialization.data(withJSONObject: Shoots.exportJSON(syncDB), options: [.prettyPrinted]) {
            try? data.write(to: f, options: .atomic)
        }
    }

    func importShoots(_ dir: URL) {
        let f = dir.appendingPathComponent("shoots.json")
        guard let data = try? Data(contentsOf: f), let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        Shoots.merge(syncDB, o)
    }
}
