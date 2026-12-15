# DriveDex — notes for Claude

DriveDex is a free macOS app (Swift, no dependencies) that catalogs every drive / NAS share the user connects
(names, sizes, dates only — never file contents), lets them browse and search offline drives, checks whether
main drives are fully backed up, and syncs the catalog between their Macs. The owner is a Mac user (not a
developer, German keyboard) with several external drives, SSDs and two NAS backups that they swap between home
and office. Explain things in plain language, not developer terms.

## Repo & releases

- Repo: `marcialsommer/drivedex` (public). It was renamed from `drivedexloo`; GitHub redirects the old name.
  **Never create a repo called `drivedexloo`** — that would break the redirect older installs rely on.
- Share link for people: https://github.com/marcialsommer/drivedex/releases/latest
- **Every push to `main` builds and publishes a release** (`.github/workflows/build.yml` → `build.sh`) on a
  `macos-15-intel` runner (arm64 runners kept failing to start). The `latest` release is deleted and recreated
  with `DriveDex.dmg`, `DriveDex.zip` (used by the in-app updater) and `docs/DriveDex-Guide.pdf`.
- For docs-only changes add `[skip ci]` to the commit message so no build runs.
- **Bump `VERSION` in `build.sh` for every app change** (e.g. 2.1.5 → 2.1.6). `CFBundleVersion` is the
  GitHub run number. The release title must stay `DriveDex <version> (build <N>)` — the updater parses
  `build (\d+)` from it and compares with the installed build.
- No local Mac is available in cloud sessions: you can't compile here. Push, then check the build:
  - Runs: `curl -s https://api.github.com/repos/marcialsommer/drivedex/actions/runs?per_page=3`
  - Errors: `build.sh` re-emits swiftc errors as annotations, readable without auth via
    `.../commits/<sha>/check-runs` → `output.annotations_url`. (Job logs need auth.)
  - "The job was not acquired by Runner" = GitHub capacity problem, not our code; push an empty commit to retry.
- **Before telling the user a version is live, verify** the release is not a draft and that
  `https://github.com/marcialsommer/drivedex/releases/latest/download/DriveDex.dmg` returns 200.
  (A release was once silently created as a draft; the workflow now forces `--draft=false`.)
- Commits: author `Marcial Sommer <351895253+marcialsommer@users.noreply.github.com>` or the default Claude
  identity. **Never use the owner's personal email** in commits (history was rewritten once to remove it).

## Code map

| File | What |
|---|---|
| `Sources/main.swift` | AppDelegate: window (WKWebView), menus (Settings ⌘, · Find ⌘F · Help ⌘?), menu-bar status icon + health menu, page `confirm()` dialogs, notifications |
| `Sources/Scanner.swift` | Volume detection (DiskArbitration, IOKit SSD/HDD), mount/unmount observers, scanning (one at a time on a serial queue; `queueState()`), new-drive approval, reminders |
| `Sources/Catalog.swift` | SQLite wrapper + schema/migrations (`addColumn`), search, backup coverage (`recomputeCoverage`, sets, folder locations, exclusions, strict mode, history), space info, health, sync import/export |
| `Sources/Sync.swift` | Sharing via a folder (iCloud Drive default): per drive `<id>.entries.db`, `<id>.meta.json`, `<id>.history.json`, plus `prefs.json`. Runs on its own `syncQueue` with its own `syncDB` connection (v2.20.1: on the scan queue, a long NAS scan held sync up for hours, so order changes and new drives didn't reach the other Mac) |
| `Sources/Updater.swift` | In-app updates from the GitHub `latest` release (download zip, swap app, relaunch) |
| `Sources/Bridge.swift` | Actions the web UI calls (`window.webkit.messageHandlers.api.postMessage({action,args})`) |
| `Resources/index.html` | The entire UI (vanilla JS/CSS) |
| `tools/` | Dev helpers (see below) |

Key facts:
- Bundle id `app.drivedex.DriveDex`; catalog at `~/Library/Application Support/DriveDex/catalog.db`. Don't
  change either (users would lose their catalog/permissions). Add DB columns only via `addColumn` migrations.
- Backup matching = same normalized name (`nkey`: Unicode NFC + SMB stand-in characters undone) and same size,
  anywhere in the backup location; strict mode also requires mtime within 2.5 s. Locations in the same `grp`
  form a backup set (one backup). Each backup drive gives one location per main drive (whole drive or a folder). A backup can also be
  *partial* (`backups.source_path`): only that folder of the main drive is compared (`sourceScopeSQL`), with its own
  `cov_total_bytes`; set via folder right-click "This folder is backed up on…" (from the original) or "…is a copy of the one on…"
  (from the copy: `setCopyOf`, finds the same-named folder on the main drive), synced as `scopes` in meta.
- Backup percentages are **by data** (bytes: `cov_bytes`, `cov_one_bytes`, `cov_two_bytes`, per set `total_bytes` −
  `missing_bytes`), never 100% while a file is missing; file counts are shown alongside.
- Every scan (local, failed, or imported from another Mac) is written to `scan_log`; shown on the Info tab.
- Live scan progress: `drives.scan_started` / `scan_files` feed the activity bar (`drawActivity()` in index.html)
  and the menu-bar menu. Settings is a toggle (`toggleSettings()` returns to the previous view).
- Column view has an info panel (`drawInfoPane`, backend `folderInfo`: recursive file/folder counts, size,
  backup state) and a bottom path bar; the top breadcrumb is hidden in column mode.
- File views: Icons / List / Columns (`viewMode`, `drawIcons`, `drawList`, `drawColumns`). Folder backup dots come
  from `folderCoverage` (cached in `fcov`); ⇄ marks folders with links (`folderLinks(d,path)`).
- Back/Forward: `noteNav()` records places (mode, drive, path, tab) after each render; `goNav(±1)`; Go menu in main.swift.
- Undo: link changes go through `undoable(ids, fn, msg)` → `linksSnapshot` before, `linksRestore` on Undo (toast
  button, ⌘Z via Edit → Undo when no text field is focused). `removeLink` deletes one link. Use `undoable` for any
  new action that changes roles or backup links.
- Shoot mode (`Sources/Shoots.swift`, the "Shoots" tab of the sidebar: `shootsSide()`; tabs switch by `state.mode`): a shoot = name + main {key,path} + backups [{key,path}]
  + cards [{key,label,vol}], stored as JSON in table `shoots`, synced as `shoots.json` (newest per uuid wins).
  While a shoot is active on this Mac (`Settings activeShoot`), `Scanner.scan` calls `Shoots.claimCard` first: new local
  drives become cards only if the shoot has `autoAdd` and `Shoots.looksLikeCard` (camera folders); otherwise the normal
  new-drive prompt offers "Add to <shoot>" (bridge `approveCard`). (v2.6.2: the owner was surprised that every SD
  card was added silently while a test shoot was active.) Cards are always re-read.
  Memory cards (`VolumeInfo.isCard`: card-reader protocol/model words, camera maker/model words for cameras plugged in
  directly (≤1 TB), or camera folders on ≤1 TB drives; overridden by
  `Settings.notCardKeys`) are never catalogued as normal drives: `Scanner.scan` keeps them pending ("Add to shoot" /
  "Start a shoot…" / "Not now" = bridge `dismissDrive`, never the name-based ignore list) and sets `drives.is_card`
  (synced in meta; 1 = hidden from sidebar/overview, -1 = the user chose "Add to my drives" = bridge `notACard`; Settings →
  Memory cards lists hidden ones + `forgetCards`). Nothing may enter the drive list without the user asking.
  Card files counted: only `Shoots.mediaExts` (photos/RAW, video, audio) when `mediaOnly` (default true; the owner
  never copies THM/SCR/IDX/DB/XML/LRV/LRF); `Shoots.counts` is used by both the status and the deep check. Files in camera preview folders
  (`Shoots.inPreviewFolder`: THMBNL/Thumbnail(s)/Proxy, Sony M4ROOT|XDROOT/SUB) never count. `Shoots.status` compares card files (name+size) with
  each destination folder: live walk if connected, else catalog. Cards are hidden from the sidebar (`d.card`).
  DriveDex never copies files; the owner may later want copying/offload built in.
  Destinations are picked with `drivePicker` (searchable, connected first) or bridge `chooseFolder` (NSOpenPanel; maps
  the folder to a catalogued volume key + relative path, or to an internal-drive spec {local, mac, path} checked only
  on that Mac via `Shoots.localRoot`).
- Set-aside files (v2.18, owner: a card still held clips from another shoot): "Choose files…" per card (bridge
  `cardFiles`, grouped by recording day in `pickHTML`/`wirePick`) → `shootCard` op `skip` stores `cards[i]["skip"]`
  (keys `parent/name\0size`, `Shoots.skipKey`). Skipped files are left out of `status`, `cardStats`/round snapshots and
  the deep check; all set aside = safe. Cleared by `startRound`. Format warns that set-aside files are erased too.
- Deep check (`Sources/DeepCheck.swift`, `Sources/XXH64.swift`): per card, reads every card file and each
  candidate copy (same name+size) in each connected destination with `F_NOCACHE`, compares XXH64; one check at a
  time on its own queue; result saved as `cards[i]["deep"]` (state verified/partial/problems/stopped, per-dest
  counts, up to 300 problems); valid while card bytes+files are unchanged (`deep_valid`). Live progress via bridge
  `deepState`. Stops on eject. `Tests/main.swift` checks XXH64 against official vectors in build.sh (build fails
  if wrong). Next idea: read Hedge/Silverstack MHL files to count their copies as verified.
  v2.19: card file + all candidate copies are fingerprinted concurrently (time = slowest drive). Shoot `deepLater`
  (default true): only the main folder (index 0) is read; state `partial` with `later` [dest indexes] + `hashes`
  {rel\0size: hex}; `Shoots.deepMainOK` (verified, or partial with main all ok) allows formatting without "quick".
  `DeepCheck.startLater` (bridge `deepLater`, live key `later:<key>`) checks pending backups against the hashes for the
  current round or a card-log round (`deepOf`/`setDeep` by round key; `roundSnapshot` keeps the full deep while pending);
  hashes dropped when done. `Shoots.status` strips hashes (`lean`) and returns `live`. UI: "Backups to check later" card.
- Card formatting / renaming (`Sources/CardTools.swift`, bridge `formatCard` / `renameCard`): the ONLY code that writes
  to a disk besides `renameVolume` and the opt-in write speed test. `CardTools.target` requires: card of the shoot, not a destination, connected, removable/ejectable whole
  disk ≤ 2.2 TB with no other mounted volume. Format also re-checks `Shoots.status` (state safe; deep problems block;
  no deep check needs `quick`), then `diskutil eraseDisk ExFAT|MS-DOS FAT32 <name> MBRFormat /dev/diskN` (FAT32 ≤32 GB),
  records `cards[i]["formatted"]`, optional eject. Names ≤ 11 chars. Empty cards trigger no notice. The owner
  formats DJI action-cam cards here (fixed names like "CHRIS SD1"), Sony/drone cards in camera.
- Needs attention: items with a `key` (numbers included: none/miss/rem/err/nobk) can be marked done (`doneAtt`, bridge
  `doneAttention`/`setDoneAttention`, synced in prefs.json); "Show done" toggle; keys no longer present are pruned.
  Menu-bar icon is always plain and its menu has no backup warnings (owner's wish, v2.8.2). The icon is set once, with no tooltip
  (v2.19.2: re-setting it + tooltip every 30 s made a stray "DriveDex" tooltip appear in other apps' windows).
- One row per physical card (v2.9): formatting gives a card a new volume UUID/key. `CardTools.format` finds the new key
  after erasing and calls `Shoots.startRound` (old round → `cards[i]["history"]`, row gets new key + `ready`). Cards
  formatted elsewhere continue a row by fixed name (`continuedRow`: non-generic name = row's `nextName`, old key not
  connected) in `addCard`/`claimCard`. `mergeRounds` (run in `status`) folds older duplicate rows. UI: "round N",
  "Formatted as … · ready", collapsible Card log. "Export log…" (`exportShootLog` → bridge `exportLog`: CSV with BOM,
  separator from the Mac's locale, NSSavePanel starting in the main folder).
- Speed test (v2.15, Info tab; `Sources/SpeedTest.swift`, bridge `speedTest`/`speedState`): read = largest catalogued
  files, F_NOCACHE, ≤15 s / 6 GB; write (opt-in, confirm) = hidden `.DriveDex-speedtest-*.tmp` at the drive root, ≤2 GB /
  15 s, F_FULLFSYNC, always deleted; needs 7 GB free; stops on eject. Results in `drives.speed_json` (last 20, synced). (A "connected via" note was tried and removed at the owner's request.)
- Free up space (v2.17; `Sources/Cleanup.swift` `DB.cleanup(id)`, bridge `cleanup` per drive, `cleanupKept`/`setCleanupKept`):
  one pass over the drive's entries ordered by parent (`DB.each`, streaming) finds kinds cache (known editor cache/proxy
  folders >=100 MB, nested ones dropped), preview (LRV/LRF/THM, THMBNL, Sony SUB; per folder >=20 MB), rawjpeg (>=5 JPEGs with a
  same-named RAW in the folder), dupe (files >=10 MB with the same nkey+size in two folders of the same drive, summed per
  folder pair, >=200 MB), old (SSD only: level-1/2 folders >=20 GB, newest file >1 year). Excluded folders skipped. UI
  `openCleanup(drive)` (mode `cleanup`, in Back/Forward), links on the Overview and the Info tab; results cached per drive
  by last_scan. "Keep" hides an item (key `driveKey|kind|path`, synced in prefs.json). DriveDex never deletes: Show in Finder.
- Connected drives (v2.20; owner: the always-connected NAS never showed up because it was in "Never scan these drives"):
  sidebar **+** → `openConnected()` (mode `connected`, polls every 5 s). Bridge `connectedAll` = `Scanner.connectedOverview()`:
  every mounted /Volumes volume via `Scanner.inspect` (eligible minus the ignore list / skip-disk-images filters) with status
  catalogued / scanning / queued / ignored / diskimage / card / waiting / new. `catalogVolume` {path, asDrive} takes it off
  ignoreVolumes (synced), optionally marks a card as a drive, dismisses the pending notice and scans approved. `connectShare`
  {id | url} opens an smb/afp/nfs/cifs URL with NSWorkspace (macOS mounts it, asks for the password); drives' `source` holds the share URL.
- Drive-list folders (v2.21; owner: group drives by project / area of life): `Settings.driveFolders` [{id,name}] in order
  (synced in prefs.json; bridge `driveFolders`/`setDriveFolders`, which also clears drives of deleted folders) + `drives.folder`
  (synced in meta; bridge `setDriveFolder` {ids, folder}). A family moves with its main drive: `famHead(d)`/`folderOf(d)` in
  index.html put a backup in its main's folder. Sidebar: `#newfold` button, folder headings `[data-dfh]` (click = close, per
  Mac in `dd_ffolded`; red dot when closed and a main inside isn't fully backed up; drag headings to reorder), drop targets
  `[data-dropfo]`, right-click "Move to folder…" (`moveMenu`). Overview groups rows (`homeRows`) unless sorted by a column.
  `prompt()` works via `runJavaScriptTextInputPanel` in main.swift.
- Renames (v2.14): drives are keyed by volume UUID, so a Finder rename keeps everything. `didRenameVolumeNotification`
  → forced rescan; `upsertDrive` sets `renamed_from` when the volume name changes and a DriveDex `label` differs → notice
  "Use new name / Keep" (bridge `resolveRename`). Renaming in DriveDex on a connected drive offers bridge `renameVolume`
  (`diskutil rename`, then label cleared).
- Decluttered (v2.13, owner wants low clutter): sidebar rows show no location line (in the tooltip) and main drives
  show a status line only when not fully backed up; no emoji in the drive header; Settings grouped with short hints.
- Drive page tabs (v2.12): Files · Backups (same name on backup drives) · Info (facts: sizes, scan history, space) ·
  Settings (type, location note, Scanning, Forget). Search hint follows the drive menu (`searchHint()`): "Search all drives…" / "Search <drive>…" / "Search in “folder”…".
- Per-drive scan schedule (v2.11, Settings tab → Scanning; `drives.scan_schedule` '' / connect / hourly / daily / weekly /
  monthly / changes / manual, `remind_scan_days`; both synced in meta; bridge `setSchedule`). `Scanner.scan` gets a
  `ScanReason` (mount / timer / changes / manual) and `maxAge(schedule:reason:)` decides. "changes" uses FSEvents
  watchers (`refreshWatchers`, debounce 2 min, at most every 10 min; stopped in `letGo`/unmount). Scan reminders:
  `checkReminders` + Needs attention item `scanrem:`.
- Sidebar: tabs, the Drives header (compact/rescan) and `#navfixed` (Overview) stay put; only `#drives` scrolls.
- "Export overview for Claude…" (Settings; `Sources/Overview.swift` `overviewMarkdown`, bridge `exportOverview`): Markdown
  with drives, backups, folder tree (depth 2–4, small folders folded), content by file type, large files on 2+ drives
  (names only if ticked). Built from the catalog only. Next step the owner wants later: a read-only MCP server for the
  Claude desktop app (list drives, browse folders, search, backups).
- Overview table is sortable (`hsort`, `homeSorted()`, saved in localStorage; default = sidebar order).
- Scans can be stopped/dequeued (`Scanner.stop/stopAll`, `ScanError.stopped`): previous catalog kept,
  logged as 'stopped', and automatic rescans skip that drive for 12 h. Home = `goHome()` (Overview item / title).
- Ejecting: `Scanner.watchEjects` registers a DiskArbitration unmount-approval callback; it marks the mount as
  `ejecting` (never objects) and waits up to 3 s for a running scan to let go. Anything that reads a drive (scan walk,
  `packageSize`, `Shoots.walkLive`) must check `isEjecting` regularly. The owner once got "couldn't be ejected because
  DriveDex is using it".
  Eject buttons (⏏ in the sidebar, drive header, right-click) call bridge `eject`: `letGo` first, then
  `NSWorkspace.unmountAndEjectDevice`. The owner wants DriveDex never to hold a drive.
- Ad-hoc signed (no Apple Developer ID): first install needs "Open Anyway"; in-app updates don't.
- Swift is compiled in Swift 5 mode by a newer compiler: main-actor rules are enforced for explicitly
  `@MainActor` types (use `MainActor.assumeIsolated` where needed).

## Testing without a Mac

- `node tools/ui-preview.js <outdir>` — runs `Resources/index.html` in Chromium with a fake backend (example
  drives covering most states) and saves screenshots; prints page errors. Extend its fake `postMessage`
  handler when adding new bridge actions.
- Validate tricky SQL with Python's sqlite3 against small sample tables before pushing.
- The Swift side can only be checked by the CI build; test the real behaviour with the user.

## Docs (keep in sync!)

When a change affects what users see, update in the same commit/build and tell the user:
- `README.md` (GitHub landing page; screenshots in `docs/images/`, taken with example drives).
- `docs/DriveDex-Guide.pdf` (attached to every release, opened by Help → DriveDex User Guide). Regenerate:
  ```
  node tools/guide-shots.js /tmp/guide-work
  python3 tools/make-guide.py /tmp/guide-work docs/DriveDex-Guide.pdf Resources/icon.png docs/images/gatekeeper.jpg
  ```
  The text lives in `tools/make-guide.py` (reportlab; symbols like ⌘ ⊘ need the DejaVu font; emoji such as
  📍 ⏰ ⌛ don't render — leave them out of the PDF text). Bump the version on its cover/footer.

## Things the user asked for / prefers

- Everything the user sets up must sync between their Macs (roles, backups, sets, folder locations,
  exclusions, reminders, types, order, notes, history, ignored drives, strict mode).
- Drive types are only HDD / SSD / NAS; roles only Main files / Backup / Not marked. Roles are a dropdown and
  every role change goes through `changeRole()` in index.html, which asks before removing backup links
  (the user once lost a setup by mis-clicking). Keep destructive changes behind a confirmation.
  Context-menu items ignore clicks within 350 ms of opening (a right-click release once triggered a
  rescan); toasts stay ≥5 s and while hovered.
- Feedback arrives as GitHub issues (Settings → Feedback); issues are public.
- The owner shares the app with others: keep the README and guide current and friendly.

## Ideas not done yet

- Apple Developer ID signing + notarization (removes "Open Anyway"; needs the owner's paid account + secrets).
- Optional parallel scanning of different physical drives (currently strictly one at a time, by design).
- A real end-to-end test of the updater swap and of 3+-drive backup sets on the owner's Macs.
