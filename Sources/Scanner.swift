import AppKit
import CoreServices
import DiskArbitration
import Foundation
import IOKit
import UserNotifications

struct VolumeInfo {
    var url: URL
    var key: String
    var name: String
    var kind: String      // "drive", "internal", "network"
    var fs: String
    var source: String
    var total: Int?
    var free: Int?
    var isDiskImage: Bool
    var media: String = ""   // "hdd", "ssd", "nas" or "" when unknown
    var isCard = false       // a memory card (card reader, or camera folders on a small drive): never a normal drive
}

private let skipNames: Set<String> = [
    ".Spotlight-V100", ".fseventsd", ".Trashes", ".TemporaryItems", ".DocumentRevisions-V100",
    ".DS_Store", ".apdisk", ".VolumeIcon.icns", ".com.apple.timemachine.donotpresent",
    "#recycle", "@eaDir", "#snapshot", "@Recycle", "@Recently-Snapshot", ".@__thumb",
    "$RECYCLE.BIN", "System Volume Information", "Thumbs.db", "desktop.ini",
]
private let packageExts: Set<String> = [
    "app", "bundle", "framework", "plugin", "kext", "fcpbundle", "fcpxbundle", "photoslibrary",
    "imovielibrary", "tvlibrary", "musiclibrary", "aplibrary", "logicx", "band", "rtfd", "pages",
    "numbers", "key", "sparsebundle", "cocatalog", "lrdata", "dvdmedia", "xcodeproj", "xcworkspace",
]
private let entryKeys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey]
private let entryKeySet = Set(entryKeys)

/// Why a scan was started (decides whether a drive's own schedule lets it run).
enum ScanReason { case mount, timer, changes, manual }

enum ScanError: Error {
    case disconnected
    case stopped
    case ejected
    case cannotRead(Error)

    var message: String {
        switch self {
        case .disconnected: return "The drive was disconnected during the scan."
        case .stopped: return "Scan stopped."
        case .ejected: return "Stopped because the drive was ejected."
        case .cannotRead(let e):
            let ns = e as NSError
            let denied = (ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoPermissionError)
                || (ns.domain == NSPOSIXErrorDomain && (ns.code == Int(EPERM) || ns.code == Int(EACCES)))
            return denied ? "macOS blocked access to this drive. Use “Open Privacy Settings” and allow DriveDex."
                          : ns.localizedDescription
        }
    }
}

private final class ScanJob {
    let id: Int, gen: Int, mount: URL, includeHidden: Bool, key: String
    var files = 0, dirs = 0, errors = 0
    var batch: [Entry] = []
    var lastProgress = Date()
    init(id: Int, gen: Int, mount: URL, includeHidden: Bool, key: String) {
        self.id = id; self.gen = gen; self.mount = mount; self.includeHidden = includeHidden; self.key = key
    }
}

final class Scanner {
    static let shared = Scanner()

    let queue = DispatchQueue(label: "drivedex.scan", qos: .utility)
    lazy var db = DB()                   // only touched on `queue`
    /// Sharing between Macs runs on its own lane so a long scan (a NAS can take hours) never holds it up.
    let syncQueue = DispatchQueue(label: "drivedex.sync", qos: .utility)
    lazy var syncDB = DB()               // only touched on `syncQueue`
    let syncLock = NSLock()
    var syncPending = false              // a timer sync is already waiting on `syncQueue`
    var syncTimer: Timer?
    private let lock = NSLock()
    private var pending = Set<String>()
    private var cancelled = Set<String>()
    private var pendingNew: [String: VolumeInfo] = [:]
    private var current: String?                         // key of the drive being scanned right now
    private var stopKeys = Set<String>()                 // scans the user asked to stop / dequeue
    private var stoppedAt: [String: Double] = [:]        // when the user last stopped a drive's scan   // new drives waiting for the user's OK
    private var timer: Timer?
    private var ejecting = Set<String>()                 // mount paths the user is ejecting: let go of them at once
    private var currentMount: String?                    // mount path of the drive being scanned
    private var daSession: DASession?

    // MARK: - volumes

    static func volumeInfo(_ url: URL) -> VolumeInfo? {
        let keys: Set<URLResourceKey> = [
            .volumeNameKey, .volumeUUIDStringKey, .volumeIsLocalKey, .volumeIsInternalKey,
            .volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeLocalizedFormatDescriptionKey,
            .volumeIsRootFileSystemKey, .volumeURLForRemountingKey,
        ]
        guard let v = try? url.resourceValues(forKeys: keys) else { return nil }
        if v.volumeIsRootFileSystem == true { return nil }
        let name = v.volumeName ?? url.lastPathComponent
        var info = VolumeInfo(url: url, key: "", name: name, kind: v.volumeIsInternal == true ? "internal" : "drive",
                              fs: v.volumeLocalizedFormatDescription ?? "", source: "",
                              total: v.volumeTotalCapacity, free: v.volumeAvailableCapacity, isDiskImage: false)
        if v.volumeIsLocal == false {
            var share = url.path
            if let remount = v.volumeURLForRemounting, var c = URLComponents(url: remount, resolvingAgainstBaseURL: false) {
                c.user = nil
                c.password = nil
                share = c.string ?? remount.absoluteString
            }
            info.kind = "network"
            info.media = "nas"
            info.source = share
            info.key = "net:" + share.lowercased()
            return info
        }
        if let session = DASessionCreate(kCFAllocatorDefault),
           let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL),
           let desc = DADiskCopyDescription(disk) as NSDictionary? {
            let proto = (desc[kDADiskDescriptionDeviceProtocolKey as String] as? String ?? "").trimmingCharacters(in: .whitespaces)
            let model = (desc[kDADiskDescriptionDeviceModelKey as String] as? String ?? "").trimmingCharacters(in: .whitespaces)
            let media = desc[kDADiskDescriptionMediaNameKey as String] as? String ?? ""
            info.isDiskImage = proto == "Disk Image" || proto == "Virtual Interface" || model.contains("Disk Image")
            info.media = Scanner.mediumType(disk)
            info.source = [model.trimmingCharacters(in: .whitespaces), proto].filter { !$0.isEmpty }.joined(separator: " · ")
            if info.source.isEmpty { info.source = media }
            // Card readers: the Mac's SD slot ("Secure Digital"), USB SD / CF / CFexpress / XQD readers.
            let hay = [proto, model, media].joined(separator: " ").lowercased()
            let readerWords = ["secure digital", "sd card", "sdxc", "sdhc", "card reader", "cardreader", "cfexpress", "compactflash",
                               "compact flash", "cf card", "xqd", "microsd", "memory card", "sd reader", "multi-card", "multicard"]
            info.isCard = readerWords.contains { hay.contains($0) }
            // A camera plugged in directly (USB storage mode) reports its maker / model, e.g. "DJI Osmo Action".
            let vendor = (desc[kDADiskDescriptionDeviceVendorKey as String] as? String ?? "").trimmingCharacters(in: .whitespaces)
            let cam = (vendor + " " + model).lowercased()
            let cameraWords = ["dji", "osmo", "gopro", "insta360", "camera", "digital still", " dsc", "canon", "nikon", "fujifilm",
                               "lumix", "panasonic", "olympus", "om system", "ricoh", "pentax", "leica", "hasselblad", "sony", "blackmagic"]
            if !info.isCard, (info.total ?? 0) > 0, (info.total ?? 0) <= 1_100_000_000_000,
               cameraWords.contains(where: { (" " + cam).contains($0) }) {
                info.isCard = true
                if !vendor.isEmpty && !info.source.lowercased().contains(vendor.lowercased()) { info.source = vendor + " " + info.source }
            }
        }
        if let uuid = v.volumeUUIDString { info.key = "uuid:" + uuid } else { info.key = "name:" + name }
        return info
    }

    /// Asks the I/O Registry whether the disk behind a volume is solid state or rotational.
    /// Many USB enclosures don't report this; then "" is returned.
    static func mediumType(_ disk: DADisk) -> String {
        let media = DADiskCopyIOMedia(disk)
        guard media != 0 else { return "" }
        defer { IOObjectRelease(media) }
        let options = IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        guard let value = IORegistryEntrySearchCFProperty(media, kIOServicePlane, "Device Characteristics" as CFString,
                                                          kCFAllocatorDefault, options),
              let dict = value as? [String: Any], let type = dict["Medium Type"] as? String else { return "" }
        switch type {
        case "Solid State": return "ssd"
        case "Rotational": return "hdd"
        default: return ""
        }
    }

    /// Volumes under /Volumes that DriveDex should catalog.
    static func eligible(_ url: URL) -> VolumeInfo? {
        let ignore = Settings.ignoreVolumes
        if ignore.contains(url.lastPathComponent) { return nil }
        guard let v = inspect(url) else { return nil }
        if v.isDiskImage && Settings.skipDiskImages { return nil }
        if ignore.contains(v.name) { return nil }
        return v
    }

    /// A volume under /Volumes with its card / disk-image flags, before the "never scan" list and Settings are applied.
    static func inspect(_ url: URL) -> VolumeInfo? {
        let path = url.standardizedFileURL.path
        guard path.hasPrefix("/Volumes/") else { return nil }
        if url.lastPathComponent.hasPrefix(".") { return nil }
        guard var v = volumeInfo(url) else { return nil }
        // App installers (.dmg with an "Applications" shortcut) are never worth cataloguing.
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.appendingPathComponent("Applications").path)) == "/Applications" {
            v.isDiskImage = true
        }
        // Camera folders (DCIM, PRIVATE, …) on a drive of up to 1 TB: a memory card in a reader DriveDex didn't recognise.
        if !v.isCard, v.kind == "drive", !v.isDiskImage, (v.total ?? 0) > 0, (v.total ?? 0) <= 1_100_000_000_000, Shoots.looksLikeCard(v) {
            v.isCard = true
        }
        if Settings.notCardKeys.contains(v.key) { v.isCard = false }   // the user said it's not a memory card
        return v
    }

    static func connectedVolumes() -> [VolumeInfo] {
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        return urls.compactMap { eligible($0) }
    }

    static func onlineMap() -> [String: VolumeInfo] {
        var m: [String: VolumeInfo] = [:]
        for v in connectedVolumes() { m[v.key] = v }
        return m
    }

    // MARK: - lifecycle

    func start() {
        watchEjects()
        queue.async {
            self.db.recoverInterruptedScans()
            for id in self.db.mainsNeedingCoverage() { self.recompute(id) }
        }
        startSync()
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: nil) { [weak self] n in
            guard let url = n.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            // Give the drive a moment to settle before reading it.
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
                if let v = Scanner.eligible(url) { self?.enqueue(v, force: false, reason: .mount) }
                self?.refreshWatchers()
            }
        }
        // Renamed in the Finder: rescan right away (a running scan loses its path when the name changes).
        nc.addObserver(forName: NSWorkspace.didRenameVolumeNotification, object: nil, queue: nil) { [weak self] n in
            guard let url = n.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if let v = Scanner.eligible(url) { self?.enqueue(v, force: true, reason: .manual) }
            }
        }
        nc.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: nil) { [weak self] n in
            guard let self = self, let url = n.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            let path = url.standardizedFileURL.path
            self.lock.lock()
            self.cancelled.insert(path)
            self.pendingNew = self.pendingNew.filter { $0.value.url.standardizedFileURL.path != path }
            self.lock.unlock()
            self.stopWatching(path)
        }
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            self?.scanAllConnected(force: false, reason: .timer)
            self?.checkReminders()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) { [weak self] in self?.checkReminders() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.scanAllConnected(force: false, reason: .mount)     // at launch: like connecting every drive
            self?.refreshWatchers()
        }
    }

    func scanAllConnected(force: Bool, reason: ScanReason = .manual) {
        DispatchQueue.global(qos: .utility).async {
            for v in Scanner.connectedVolumes() { self.enqueue(v, force: force, reason: force ? .manual : reason) }
        }
    }

    /// New drives that are connected but not catalogued yet because DriveDex is waiting for the user's OK.
    func pendingDrives() -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return pendingNew.values.sorted { $0.name < $1.name }.map {
            ["key": $0.key, "name": $0.name, "kind": $0.kind, "total": $0.total ?? 0, "used": ($0.total ?? 0) - ($0.free ?? 0), "card": $0.isCard, "source": $0.source]
        }
    }

    /// Every drive / share mounted on this Mac, also the ones DriveDex leaves out, and why ("Connected drives" page).
    func connectedOverview() -> [[String: Any]] {
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        let ignore = Settings.ignoreVolumes
        let q = queueState()
        lock.lock(); let waiting = Set(pendingNew.keys); lock.unlock()
        var out: [[String: Any]] = []
        for url in urls {
            guard let v = Scanner.inspect(url) else { continue }
            if v.kind == "internal" { continue }
            let row = db.row("SELECT id, is_card FROM drives WHERE key=?", [v.key])
            let isCardRow = (row?["is_card"] as? Int) ?? 0
            var status = "new"
            if ignore.contains(url.lastPathComponent) || ignore.contains(v.name) { status = "ignored" }
            else if v.isDiskImage && Settings.skipDiskImages { status = "diskimage" }
            else if v.isCard && isCardRow != -1 { status = "card" }
            else if row != nil { status = q.queued.contains(v.key) ? "queued" : (q.busy && isScanning(v.key) ? "scanning" : "catalogued") }
            else if waiting.contains(v.key) { status = "waiting" }
            var d: [String: Any] = ["key": v.key, "name": v.name, "kind": v.kind, "media": v.media, "source": v.source,
                                    "path": url.standardizedFileURL.path, "total": v.total ?? 0,
                                    "used": (v.total ?? 0) - (v.free ?? 0), "status": status]
            if let id = row?["id"] as? Int, isCardRow != 1 { d["id"] = id }
            out.append(d)
        }
        return out.sorted { ($0["name"] as? String ?? "").localizedStandardCompare($1["name"] as? String ?? "") == .orderedAscending }
    }

    private func isScanning(_ key: String) -> Bool { lock.lock(); defer { lock.unlock() }; return current == key }

    /// The user asked for this mounted volume to be catalogued: off the "never scan" list, then scanned now.
    func catalogVolume(_ path: String, asDrive: Bool) -> String? {
        guard var v = Scanner.inspect(URL(fileURLWithPath: path)) else { return "That drive isn't connected any more." }
        var names = Settings.ignoreVolumes
        let before = names.count
        names.removeAll { $0 == v.name || $0 == v.url.lastPathComponent }
        if names.count != before { Settings.d.set(names, forKey: "ignoreVolumes"); exportPrefs() }
        if asDrive && v.isCard {                       // a memory card the user wants as a normal drive
            var nc = Settings.notCardKeys
            if !nc.contains(v.key) { nc.append(v.key); Settings.d.set(nc, forKey: "notCardKeys") }
            db.run("UPDATE drives SET is_card=-1 WHERE key=?", [v.key])
            if let id = db.row("SELECT id FROM drives WHERE key=?", [v.key])?["id"] as? Int { db.touchMeta([id]); exportMeta([id]) }
            v.isCard = false
        }
        dismiss(v.key)
        enqueue(v, force: true, approved: true)
        return nil
    }

    func approve(_ key: String) {
        lock.lock(); let v = pendingNew.removeValue(forKey: key); lock.unlock()
        if let v = v { enqueue(v, force: true, approved: true) }
    }

    /// Closes a new-drive notice for now (no "never scan" entry: memory cards often share names like NO NAME).
    func dismiss(_ key: String) {
        lock.lock(); pendingNew.removeValue(forKey: key); lock.unlock()
    }

    func ignore(_ key: String) {
        lock.lock(); let v = pendingNew.removeValue(forKey: key); lock.unlock()
        guard let v = v else { return }
        var names = Settings.ignoreVolumes
        if !names.contains(v.name) {
            names.append(v.name)
            Settings.d.set(names, forKey: "ignoreVolumes")
            exportPrefs()
        }
    }

    /// Drives waiting for their turn (scans run one at a time) and whether a scan is running.
    func queueState() -> (busy: Bool, queued: Set<String>) {
        lock.lock(); defer { lock.unlock() }
        var q = pending
        if let c = current { q.remove(c) }
        return (current != nil, q)
    }

    func enqueue(_ v: VolumeInfo, force: Bool, approved: Bool = false, reason: ScanReason = .manual) {
        lock.lock()
        if pending.contains(v.key) { lock.unlock(); return }
        pending.insert(v.key)
        lock.unlock()
        queue.async {
            self.lock.lock()
            if self.stopKeys.remove(v.key) != nil {        // taken out of the queue before it started
                self.pending.remove(v.key); self.lock.unlock(); return
            }
            self.current = v.key; self.lock.unlock()
            defer { self.lock.lock(); self.pending.remove(v.key); self.current = nil; self.stopKeys.remove(v.key); self.lock.unlock() }
            self.scan(v, force: force, approved: approved, reason: reason)
        }
    }

    // MARK: - per-drive schedule

    /// Seconds a drive's catalog may get old before an automatic rescan, for its schedule and the reason; nil = don't scan now.
    private func maxAge(schedule: String, reason: ScanReason, network: Bool) -> Double? {
        switch schedule {
        case "manual": return nil                                     // only the Rescan button
        case "connect": return reason == .mount ? 300 : nil           // every time it's connected
        case "changes": return reason == .changes ? 600 : reason == .mount ? 300 : nil
        case "hourly": return 3600
        case "daily": return 86400
        case "weekly": return 7 * 86400
        case "monthly": return 30 * 86400
        default: return (network ? Settings.periodicRescanHours : Settings.rescanAfterHours) * 3600   // as in Settings
        }
    }

    // "When files change on it": macOS file-system events for the drive's mount point.
    private var watchers: [String: FSEventStreamRef] = [:]
    private var lastChange: [String: Double] = [:]
    private let watchQueue = DispatchQueue(label: "drivedex.fsevents")

    /// Starts / stops change watchers to match the connected drives whose schedule is "changes".
    func refreshWatchers() {
        queue.async {
            let want = Set(Scanner.connectedVolumes().filter { v in
                (self.db.row("SELECT scan_schedule FROM drives WHERE key=?", [v.key])?["scan_schedule"] as? String) == "changes"
            }.map { $0.url.standardizedFileURL.path })
            self.watchQueue.async {
                for (path, s) in self.watchers where !want.contains(path) {
                    FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s); self.watchers[path] = nil
                }
                for path in want where self.watchers[path] == nil {
                    var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
                    let cb: FSEventStreamCallback = { stream, info, n, paths, _, _ in
                        guard let info = info else { return }
                        let me = Unmanaged<Scanner>.fromOpaque(info).takeUnretainedValue()
                        let list = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
                        let watched = (FSEventStreamCopyPathsBeingWatched(stream) as? [String])?.first ?? ""
                        // Ignore macOS's own housekeeping (Spotlight index, trash, event store).
                        let real = list.contains { p in
                            ![".Spotlight-V100", ".fseventsd", ".Trashes", ".TemporaryItems", ".DocumentRevisions-V100", ".DS_Store"].contains { p.contains("/" + $0) }
                        }
                        if real && n > 0 { me.filesChanged(watched) }
                    }
                    guard let s = FSEventStreamCreate(kCFAllocatorDefault, cb, &ctx, [path] as CFArray,
                                                      FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 30,
                                                      FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes)) else { continue }
                    FSEventStreamSetDispatchQueue(s, self.watchQueue)
                    FSEventStreamStart(s)
                    self.watchers[path] = s
                }
            }
        }
    }

    func stopWatching(_ path: String) {
        watchQueue.async {
            guard let s = self.watchers[path] else { return }
            FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s); self.watchers[path] = nil
        }
    }

    /// Files changed on a watched drive: rescan once things have been quiet for 2 minutes.
    private func filesChanged(_ mount: String) {
        let now = Date().timeIntervalSince1970
        lastChange[mount] = now
        watchQueue.asyncAfter(deadline: .now() + 120) { [weak self] in
            guard let self = self, (self.lastChange[mount] ?? 0) <= now else { return }   // more changes came in: wait for those
            if let v = Scanner.eligible(URL(fileURLWithPath: mount)) { self.enqueue(v, force: false, reason: .changes) }
        }
    }

    /// Stop the running scan of this drive, or take it out of the queue. Its previous catalog is kept,
    /// and automatic rescans leave it alone for 12 hours (a manual Rescan still works).
    func stop(_ key: String) {
        lock.lock()
        if pending.contains(key) { stopKeys.insert(key) }
        stoppedAt[key] = Date().timeIntervalSince1970
        lock.unlock()
    }

    func stopAll() {
        lock.lock(); let keys = pending; lock.unlock()
        for k in keys { stop(k) }
    }

    private func isStopped(_ key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return stopKeys.contains(key)
    }

    /// Recompute backup coverage for these main drives (in the background).
    func recomputeCoverage(_ ids: [Int]) {
        guard !ids.isEmpty else { return }
        queue.async { for id in Set(ids) { self.recompute(id) } }
    }

    /// Notify (at most about once a day per backup) when a backup is older than its main drive's reminder interval.
    func checkReminders() {
        queue.async {
            var last = Settings.d.dictionary(forKey: "remindedAt") as? [String: Double] ?? [:]
            let now = Date().timeIntervalSince1970
            for r in self.db.dueReminders() where now - (last[r.key] ?? 0) > 20 * 3600 {
                self.notify("Backup reminder: “\(r.backup)” (backup of \(r.main)) was last updated \(r.days) days ago. Time to connect or swap it.", force: true)
                last[r.key] = now
            }
            // Per drive: "Remind me if it hasn't been updated for …" (Info tab)
            for r in self.db.rows("SELECT id, COALESCE(NULLIF(label,''), name) AS n, remind_scan_days AS rd, last_scan AS ls FROM drives WHERE remind_scan_days > 0") {
                guard let rd = r["rd"] as? Int, let id = r["id"] as? Int else { continue }
                let age = now - (r["ls"] as? Double ?? 0)
                let k = "scan-\(id)"
                if age > Double(rd) * 86400 && now - (last[k] ?? 0) > 20 * 3600 {
                    self.notify("“\(r["n"] as? String ?? "A drive")” hasn't been updated for \(Int(age / 86400)) days. Connect it so DriveDex can catalog it.", force: true)
                    last[k] = now
                }
            }
            Settings.d.set(last, forKey: "remindedAt")
        }
    }

    /// When the user ejects a drive, macOS asks every program first. If DriveDex is scanning that drive,
    /// stop the scan right away (keeping the previous catalog) so the eject isn't blocked.
    private func watchEjects() {
        guard let s = DASessionCreate(kCFAllocatorDefault) else { return }
        DASessionSetDispatchQueue(s, DispatchQueue(label: "drivedex.eject"))
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        DARegisterDiskUnmountApprovalCallback(s, nil, { disk, ctx in
            guard let ctx = ctx,
                  let desc = DADiskCopyDescription(disk) as NSDictionary?,
                  let url = desc[kDADiskDescriptionVolumePathKey as String] as? URL else { return nil }
            Unmanaged<Scanner>.fromOpaque(ctx).takeUnretainedValue().letGo(url.standardizedFileURL.path)
            return nil   // never object to an eject
        }, ctx)
        daSession = s
    }

    func letGo(_ path: String) {
        lock.lock(); ejecting.insert(path); lock.unlock()
        stopWatching(path)
        // Wait (briefly) until a running scan of this drive has stopped reading it.
        for _ in 0..<30 {
            lock.lock(); let busy = currentMount == path; lock.unlock()
            if !busy { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 20) { [weak self] in
            self?.lock.lock(); self?.ejecting.remove(path); self?.lock.unlock()
        }
    }

    func isEjecting(_ mount: URL) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return ejecting.contains(mount.standardizedFileURL.path)
    }

    private func isCancelled(_ mount: URL) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled.contains(mount.standardizedFileURL.path)
    }

    // MARK: - scanning

    private func scan(_ v: VolumeInfo, force: Bool, approved: Bool, reason: ScanReason = .manual) {
        let card = Shoots.claimCard(v, db: db)          // a memory card of the active shoot?
        let addedOnPurpose = (db.row("SELECT is_card FROM drives WHERE key=?", [v.key])?["is_card"] as? Int) == -1
        if card == nil && v.isCard && !addedOnPurpose {
            // An empty card (e.g. just formatted) has nothing to check: no notice.
            let visible = (try? FileManager.default.contentsOfDirectory(atPath: v.url.path))?.filter { !$0.hasPrefix(".") } ?? ["?"]
            if visible.isEmpty { return }
            // Memory cards never become normal drives: they wait for "Add to <shoot>" (or Ignore).
            db.run("UPDATE drives SET is_card=1 WHERE key=?", [v.key])          // hide one catalogued earlier
            lock.lock()
            let isNew = pendingNew[v.key] == nil
            pendingNew[v.key] = v
            lock.unlock()
            if isNew && !Shoots.activeID.isEmpty {
                notify("Memory card “\(v.name)” connected. Open DriveDex to add it to the shoot.", force: true)
            }
            return
        }
        if card == nil && !approved && Settings.askNew && db.row("SELECT id FROM drives WHERE key=?", [v.key]) == nil {
            lock.lock()
            let isNew = pendingNew[v.key] == nil
            pendingNew[v.key] = v
            lock.unlock()
            if isNew { notify("New drive “\(v.name)” connected. Open DriveDex to add it to your catalog.", force: true) }
            return
        }
        let id = db.upsertDrive(v)
        if card != nil { db.run("UPDATE drives SET is_card=1 WHERE id=?", [id]) }
        guard let d = db.row("SELECT * FROM drives WHERE id=?", [id]) else { return }
        let lastScan = d["last_scan"] as? Double ?? 0
        let age = Date().timeIntervalSince1970 - lastScan
        if !force {
            if card != nil {
                if age < 90 { return }                                     // cards: always re-read
            } else if lastScan > 0 {
                // The drive's own schedule (Info tab), or the Settings default.
                guard let limit = maxAge(schedule: d["scan_schedule"] as? String ?? "", reason: reason, network: v.kind == "network"),
                      age >= limit else {
                    if reason == .changes, let limit = maxAge(schedule: "changes", reason: .changes, network: false), age < limit {
                        // Changed again shortly after a scan: try once more when the 10 minutes are up.
                        DispatchQueue.global().asyncAfter(deadline: .now() + (limit - age) + 5) { [weak self] in
                            if let nv = Scanner.eligible(v.url) { self?.enqueue(nv, force: false, reason: .changes) }
                        }
                    }
                    return
                }
            }
        }
        lock.lock(); let stopped = stoppedAt[v.key] ?? 0; lock.unlock()
        if !force && Date().timeIntervalSince1970 - stopped < 12 * 3600 { return }   // the user stopped it recently

        let oldGen = d["gen"] as? Int ?? 0
        let gen = oldGen + 1
        let labelText = d["label"] as? String ?? ""
        let label = labelText.isEmpty ? v.name : labelText
        lock.lock(); cancelled.remove(v.url.standardizedFileURL.path); lock.unlock()
        if isEjecting(v.url) { return }
        lock.lock(); currentMount = v.url.standardizedFileURL.path; lock.unlock()
        defer { lock.lock(); currentMount = nil; lock.unlock() }

        let job = ScanJob(id: id, gen: gen, mount: v.url, includeHidden: Settings.includeHidden, key: v.key)
        db.setStatus(id, "scanning", "starting")
        db.run("UPDATE drives SET scan_started=?, scan_files=0 WHERE id=?", [Date().timeIntervalSince1970, id])
        let t0 = Date()
        do {
            let (total, _) = try walk(job, "", v.url, depth: 0)
            flush(job)
            if isCancelled(v.url) || !FileManager.default.fileExists(atPath: v.url.path) { throw ScanError.disconnected }
            let secs = Date().timeIntervalSince(t0)
            let detail = job.errors > 0 ? "\(job.errors) folders couldn't be read" : ""
            db.finishScan(id: id, gen: gen, files: job.files, dirs: job.dirs, bytes: total, seconds: secs, detail: detail)
            db.logScan(id, result: "ok", files: job.files, dirs: job.dirs, bytes: Int(total), seconds: secs, detail: detail,
                       machine: SyncFolder.machine)
            let summary = "\(label): \(job.files.formatted()) files, \(job.dirs.formatted()) folders, " +
                ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
            if let shoot = card {
                notify("Card \(summary) (\(shoot)). Open DriveDex to see when it's safe to format.", force: true)
            } else {
                notify(oldGen == 0 ? "Catalogued new drive \(summary)" : "Updated \(summary)")
            }
            var mains = db.mainsBackedUpBy(id)
            if db.row("SELECT role FROM drives WHERE id=?", [id])?["role"] as? String == "main" { mains.append(id) }
            for m in Set(mains) { recompute(m) }
            exportToSync([id])
        } catch ScanError.ejected {
            job.batch.removeAll()
            db.deleteGen(id, gen)
            db.setStatus(id, "ok", "Last scan stopped: the drive was ejected")
            db.logScan(id, result: "stopped", files: job.files, dirs: job.dirs, bytes: 0,
                       seconds: Date().timeIntervalSince(t0), detail: "Stopped because the drive was ejected. The previous catalog was kept.",
                       machine: SyncFolder.machine)
        } catch ScanError.stopped {
            job.batch.removeAll()
            db.deleteGen(id, gen)
            db.setStatus(id, "ok", "Last scan was stopped")
            db.logScan(id, result: "stopped", files: job.files, dirs: job.dirs, bytes: 0,
                       seconds: Date().timeIntervalSince(t0), detail: "Stopped. The previous catalog was kept.", machine: SyncFolder.machine)
        } catch {
            job.batch.removeAll()
            db.deleteGen(id, gen)
            let msg = (error as? ScanError)?.message ?? error.localizedDescription
            db.setStatus(id, "error", msg)
            db.logScan(id, result: "error", files: job.files, dirs: job.dirs, bytes: 0,
                       seconds: Date().timeIntervalSince(t0), detail: msg, machine: SyncFolder.machine)
            notify("Couldn't scan \(label): \(msg)")
        }
    }

    private func flush(_ job: ScanJob) {
        db.insert(job.batch)
        job.batch.removeAll(keepingCapacity: true)
        if Date().timeIntervalSince(job.lastProgress) > 2 {
            job.lastProgress = Date()
            db.setStatus(job.id, "scanning", "\(job.files.formatted()) files, \(job.dirs.formatted()) folders so far")
            db.run("UPDATE drives SET scan_files=? WHERE id=?", [job.files, job.id])
        }
    }

    /// Returns (total size, number of direct children).
    private func walk(_ job: ScanJob, _ rel: String, _ url: URL, depth: Int) throws -> (Int64, Int) {
        if isEjecting(job.mount) { throw ScanError.ejected }
        if isCancelled(job.mount) { throw ScanError.disconnected }
        if isStopped(job.key) { throw ScanError.stopped }
        let items: [URL]
        do {
            items = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: entryKeys, options: [])
        } catch {
            if rel.isEmpty { throw ScanError.cannotRead(error) }
            job.errors += 1
            return (0, 0)
        }
        var total: Int64 = 0
        var children = 0
        for (n, item) in items.enumerated() {
            if n % 200 == 199 && isEjecting(job.mount) { throw ScanError.ejected }
            let name = item.lastPathComponent
            if skipNames.contains(name) || name.hasPrefix("._") || (!job.includeHidden && name.hasPrefix(".")) { continue }
            guard let v = try? item.resourceValues(forKeys: entryKeySet) else { job.errors += 1; continue }
            if v.isSymbolicLink == true { continue }
            children += 1
            var size: Int64 = 0, kind = 0, count = 0
            if v.isDirectory == true {
                if v.isPackage == true || packageExts.contains(item.pathExtension.lowercased()) {
                    size = packageSize(item, mount: job.mount); kind = 2; job.files += 1
                } else {
                    kind = 1; job.dirs += 1
                    if depth < 200 {
                        (size, count) = try walk(job, rel.isEmpty ? name : rel + "/" + name, item, depth: depth + 1)
                    }
                }
            } else {
                size = Int64(v.fileSize ?? 0); job.files += 1
            }
            total += size
            job.batch.append(Entry(driveID: job.id, gen: job.gen, parent: rel, name: name, kind: kind, size: size,
                                   mtime: v.contentModificationDate?.timeIntervalSince1970 ?? 0, items: count,
                                   matchKey: matchKey(name)))
            if job.batch.count >= 5000 { flush(job) }
        }
        return (total, children)
    }

    private func packageSize(_ url: URL, mount: URL) -> Int64 {
        var t: Int64 = 0
        guard let en = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey], options: [],
                                                      errorHandler: { _, _ in true }) else { return 0 }
        var n = 0
        for case let u as URL in en {
            n += 1
            if n % 200 == 0 && isEjecting(mount) { break }   // the user is ejecting: let go now
            // Skip helper files that differ between a Mac disk and a NAS copy of the same bundle.
            let n = u.lastPathComponent
            if n.hasPrefix("._") || skipNames.contains(n) { continue }
            t += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return t
    }

    private func notify(_ text: String, force: Bool = false) {
        guard Settings.notify || force else { return }
        let c = UNMutableNotificationContent()
        c.title = "DriveDex"
        c.body = text
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }
}
