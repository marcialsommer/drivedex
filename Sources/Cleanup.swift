import Foundation
import SQLite3

/// Clean-up suggestions: things on a drive that may not need to be kept, found in the catalog only (nothing is
/// read from the drive, and DriveDex never deletes anything: the user decides in the Finder).
/// Kinds: `cache` (render/cache/proxy folders editing apps can make again), `preview` (camera preview files:
/// LRV/LRF/THM, Sony THMBNL and SUB), `rawjpeg` (JPEGs next to a RAW of the same name), `dupe` (the same file
/// in two places on the same drive), `old` (big folders on SSDs not changed for over a year).
extension DB {
    /// Folders editing apps fill with files they can make again (lowercased name → what it is).
    private static let cacheFolders: [String: String] = [
        "cacheclip": "DaVinci Resolve render cache",
        "proxymedia": "DaVinci Resolve proxies", "proxy media": "DaVinci Resolve proxies",
        "optimizedmedia": "DaVinci Resolve optimized media", "optimized media": "DaVinci Resolve optimized media",
        "media cache files": "Adobe media cache", "media cache": "Adobe media cache", "peak files": "Adobe audio peak files",
        "adobe premiere pro video previews": "Premiere Pro previews", "adobe premiere pro audio previews": "Premiere Pro previews",
        "adobe after effects disk cache": "After Effects disk cache",
        "render files": "Final Cut Pro render files", "transcoded media": "Final Cut Pro transcoded media",
        "proxies": "Proxies", "proxy": "Proxies",
    ]

    private static let rawExts: Set<String> = [
        "arw", "srf", "sr2", "cr2", "cr3", "crw", "nef", "nrw", "raf", "orf", "rw2", "rwl", "pef", "srw", "x3f", "3fr",
        "fff", "iiq", "erf", "mef", "mos", "dcr", "kdc", "dng", "gpr",
    ]

    private static func cacheKind(name: String, parentLast: String, isDir: Int) -> String? {
        let n = name.lowercased()
        if isDir == 1, let k = cacheFolders[n] { return k }
        if n.hasSuffix("previews.lrdata") { return "Lightroom previews" }
        if n.hasSuffix(".fcpcache") { return "Final Cut Pro cache" }
        if isDir == 1, n == "cache", parentLast == "captureone" { return "Capture One cache" }
        return nil
    }

    func cleanup(_ id: Int) -> [String: Any] {
        guard let d = row("SELECT gen, key, COALESCE(NULLIF(media_user,''), media, '') AS media FROM drives WHERE id=?", [id]),
              let gen = d["gen"] as? Int, gen > 0 else { return ["items": [Any]()] }
        let t0 = Date()
        let isSSD = (d["media"] as? String ?? "").lowercased() == "ssd"
        let excluded = excludedPaths(id)
        func isExcluded(_ p: String) -> Bool { excluded.contains { p == $0 || p.hasPrefix($0 + "/") } }

        var caches: [(path: String, kind: String, bytes: Int64)] = []
        var previews: [String: (bytes: Int64, files: Int)] = [:]
        var rawJpeg: [(path: String, bytes: Int64, files: Int)] = []
        var dupes: [String: [String]] = [:]                  // name+size → folders holding it
        var dupeSize: [String: Int64] = [:]
        var dirSize: [String: Int64] = [:]                   // folders at levels 1 and 2
        var newest: [String: Double] = [:]                   // newest file inside those folders
        var rows = 0

        // Per-folder state (rows come grouped by folder).
        var curParent: String? = nil
        var comps: [String] = []
        var last = ""
        var preview = false
        var raws = Set<String>()
        var jpegs: [(base: String, size: Int64)] = []
        func flushFolder() {
            guard let p = curParent, !jpegs.isEmpty, !raws.isEmpty else { return }
            let twins = jpegs.filter { raws.contains($0.base) }
            let bytes = twins.reduce(Int64(0)) { $0 + $1.size }
            if twins.count >= 5 && bytes >= 20_000_000 { rawJpeg.append((p, bytes, twins.count)) }
        }

        each("SELECT parent, name, is_dir, size, mtime, nkey FROM entries WHERE drive_id=? AND gen=? ORDER BY parent", [id, gen]) { s in
            rows += 1
            let parent = sqlite3_column_text(s, 0).map { String(cString: $0) } ?? ""
            if parent != curParent {
                flushFolder()
                curParent = parent; raws = []; jpegs = []
                comps = parent.isEmpty ? [] : parent.lowercased().split(separator: "/").map(String.init)
                last = comps.last ?? ""
                preview = last == "thmbnl"
                    || (comps.firstIndex { $0 == "m4root" || $0 == "xdroot" }.map { comps.dropFirst($0 + 1).first == "sub" } ?? false)
            }
            let name = sqlite3_column_text(s, 1).map { String(cString: $0) } ?? ""
            let isDir = Int(sqlite3_column_int(s, 2))
            let size = sqlite3_column_int64(s, 3)
            let mtime = sqlite3_column_double(s, 4)
            let path = parent.isEmpty ? name : parent + "/" + name

            if isDir == 1 && comps.count <= 1 { dirSize[path] = size }
            if let k = Self.cacheKind(name: name, parentLast: last, isDir: isDir), size >= 100_000_000 {
                caches.append((path, k, size))
            }
            guard isDir != 1 else { return }

            // newest change inside the level-1 and level-2 folders
            if comps.count >= 1 {
                let p1 = parent.split(separator: "/", maxSplits: 1).first.map(String.init) ?? parent
                if mtime > newest[p1] ?? 0 { newest[p1] = mtime }
                if comps.count >= 2 {
                    let parts = parent.split(separator: "/", maxSplits: 2)
                    let p2 = String(parts[0]) + "/" + String(parts[1])
                    if mtime > newest[p2] ?? 0 { newest[p2] = mtime }
                }
            }
            let ext = (name as NSString).pathExtension.lowercased()
            if preview || ext == "lrv" || ext == "lrf" || ext == "thm" {
                previews[parent, default: (0, 0)].bytes += size
                previews[parent, default: (0, 0)].files += 1
            } else if Self.rawExts.contains(ext) {
                raws.insert((name as NSString).deletingPathExtension.lowercased())
            } else if ext == "jpg" || ext == "jpeg" {
                jpegs.append(((name as NSString).deletingPathExtension.lowercased(), size))
            }
            if size >= 10_000_000 && !preview {
                let nk = sqlite3_column_text(s, 5).map { String(cString: $0) } ?? name
                let key = nk + "\u{0}" + String(size)
                dupes[key, default: []].append(parent)
                dupeSize[key] = size
            }
        }
        flushFolder()

        var items: [[String: Any]] = []
        func add(_ kind: String, _ path: String, _ bytes: Int64, _ files: Int, _ extra: [String: Any] = [:]) {
            if isExcluded(path) { return }
            var it: [String: Any] = ["kind": kind, "path": path, "bytes": bytes, "files": files]
            it.merge(extra) { a, _ in a }
            items.append(it)
        }

        // Caches: leave out ones inside another (a Proxy folder inside a cache folder, say).
        let cachePaths = Set(caches.map { $0.path })
        for c in caches.sorted(by: { $0.bytes > $1.bytes }).prefix(60) {
            let inside = cachePaths.contains { c.path.hasPrefix($0 + "/") }
            if !inside { add("cache", c.path, c.bytes, 0, ["what": c.kind]) }
        }
        // Camera previews, by folder (folders under 20 MB of previews left out).
        for (p, v) in previews.sorted(by: { $0.value.bytes > $1.value.bytes }).prefix(60) where v.bytes >= 20_000_000 {
            add("preview", p, v.bytes, v.files)
        }
        for r in rawJpeg.sorted(by: { $0.bytes > $1.bytes }).prefix(60) { add("rawjpeg", r.path, r.bytes, r.files) }

        // Duplicates: pair each extra copy with the first folder holding the file, then add up by pair of folders.
        var pairs: [String: (a: String, b: String, bytes: Int64, files: Int)] = [:]
        for (key, folders) in dupes where folders.count > 1 {
            let size = dupeSize[key] ?? 0
            let sorted = folders.sorted()
            for other in sorted.dropFirst() where other != sorted[0] {
                let pk = sorted[0] + "\u{0}" + other
                pairs[pk, default: (sorted[0], other, 0, 0)].bytes += size
                pairs[pk, default: (sorted[0], other, 0, 0)].files += 1
            }
        }
        for p in pairs.values.sorted(by: { $0.bytes > $1.bytes }).prefix(60) where p.bytes >= 200_000_000 {
            add("dupe", p.b, p.bytes, p.files, ["other": p.a])
        }

        // Old folders on SSDs: 20 GB or more, nothing changed for a year. A whole old top folder is shown instead
        // of its subfolders.
        if isSSD {
            let yearAgo = Date().timeIntervalSince1970 - 365 * 86400
            var oldTop = Set<String>()
            for (p, size) in dirSize.sorted(by: { $0.key < $1.key }) {
                guard size >= 20_000_000_000, let n = newest[p], n > 0, n < yearAgo else { continue }
                if let top = p.split(separator: "/").first.map(String.init), top != p, oldTop.contains(top) { continue }
                if !p.contains("/") { oldTop.insert(p) }
                add("old", p, size, 0, ["changed": n])
            }
        }
        return ["items": items, "rows": rows, "seconds": Date().timeIntervalSince(t0), "key": d["key"] as? String ?? ""]
    }
}
