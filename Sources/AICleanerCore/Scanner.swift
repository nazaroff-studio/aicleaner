import CoreServices
import Foundation

/// One top-level entry of a scanned folder (a file, or a folder treated as one unit).
public struct FileItem: Codable, Sendable {
    public let path: String
    public let name: String
    public let isDirectory: Bool
    public let isPackage: Bool
    public let size: Int64
    public let fileCount: Int
    public let created: Date?
    public let modified: Date?
    public let accessed: Date?
    public let added: Date?
    /// Spotlight kMDItemLastUsedDate — set when the user opens the file via Finder/Dock/LaunchServices.
    public let lastUsed: Date?
    public let useCount: Int?
    /// Conservative "last time anyone cared about this": max of the trusted dates.
    public let lastActivity: Date
    /// Non-nil means the item must never be quarantined; the string says why.
    public let protectedReason: String?
    /// True when part of the activity evidence is missing (huge folder without Spotlight
    /// lookups, unreadable entries, no added-date support). Such items are never promoted by the AI.
    public var activityIncomplete: Bool = false
    /// Bytes this item really occupies on the Mac (0 for cloud-only files).
    public var localSize: Int64 = 0
    /// Lives in a cloud-synced folder (Google Drive, Dropbox, OneDrive, iCloud Drive…).
    public var inCloud: Bool = false
    /// Set for data inside a git working tree that git does not track: the working tree's top
    /// folder and the path relative to it. Such items always leave a link in place.
    public var repoRoot: String? = nil
    public var repoRel: String? = nil
    /// A whole git project (working tree with its .git): may go to the archive as one unit, leaving a stub.
    public var gitProject: Bool = false
    /// Its git state: branch, uncommitted changes, unpushed commits, remote.
    public var gitSummary: String? = nil

    /// The same item, marked protected with this reason.
    public func protected(_ why: String) -> FileItem {
        FileItem(path: path, name: name, isDirectory: isDirectory, isPackage: isPackage, size: size, fileCount: fileCount,
                 created: created, modified: modified, accessed: accessed, added: added, lastUsed: lastUsed,
                 useCount: useCount, lastActivity: lastActivity, protectedReason: why, activityIncomplete: activityIncomplete,
                 localSize: localSize, inCloud: inCloud, repoRoot: repoRoot, repoRel: repoRel,
                 gitProject: false, gitSummary: gitSummary)
    }

    /// "repo/path" for data inside a repository, else the name.
    public var displayName: String {
        guard let r = repoRoot, let rel = repoRel else { return name }
        return URL(fileURLWithPath: r).lastPathComponent + "/" + rel
    }

    public var ext: String { (name as NSString).pathExtension.lowercased() }
}

public enum CleanerError: Error, CustomStringConvertible {
    case forbiddenRoot(String)
    case notADirectory(String)
    case volumeNotMounted(String)
    case wrongVolume(expected: String, found: String?)
    case notEnoughSpace(needed: Int64, available: Int64)
    case verificationFailed(String)
    case notFound(String)
    case invalidState(String)
    case ai(String)

    public var description: String {
        switch self {
        case .forbiddenRoot(let p): return tr("Сканировать эту папку запрещено: \(p)", "Scanning this folder is not allowed: \(p)")
        case .notADirectory(let p): return tr("Не папка: \(p)", "Not a folder: \(p)")
        case .volumeNotMounted(let p): return tr("Диск архива не подключён: \(p)", "The archive disk is not connected: \(p)")
        case .wrongVolume(let e, let f): return tr("Подключён другой диск (ожидался \(e), найден \(f ?? "нет"))", "A different disk is connected (expected \(e), found \(f ?? "none"))")
        case .notEnoughSpace(let n, let a):
            return tr("Не хватает места: нужно \(formatBytes(n)), свободно \(formatBytes(a))", "Not enough space: \(formatBytes(n)) needed, \(formatBytes(a)) free")
        case .verificationFailed(let p): return tr("Копия не совпала с оригиналом, оригинал не тронут: \(p)", "The copy did not match the original; the original was not touched: \(p)")
        case .notFound(let s): return tr("Не найдено: \(s)", "Not found: \(s)")
        case .invalidState(let s): return s
        case .ai(let s): return tr("ИИ-советник: \(s)", "AI advisor: \(s)")
        }
    }
}

public enum Safety {
    /// Folders that are never valid scan roots (system, app data, whole home, etc.).
    public static func checkRoot(_ url: URL) throws {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
            throw CleanerError.notADirectory(path)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
        let temp = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath().path

        let inTemp = path.hasPrefix(temp + "/")  // test fixtures live here
        // Cloud-synced folders (they sit under ~/Library) may be cleaned; the rest of ~/Library may not.
        let inCloud = QuarantineStore.isCloud(URL(fileURLWithPath: path))
        let exact: Set<String> = ["/", "/Users", "/Volumes", home, home + "/Documents", home + "/Desktop"]
        let prefixes = ["/System", "/Library", "/Applications", "/usr", "/bin", "/sbin", "/private",
                        "/opt", "/cores", "/dev", home + "/Library", home + "/.Trash", home + "/Applications"]
        if !inTemp, !inCloud, exact.contains(path) || prefixes.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) {
            throw CleanerError.forbiddenRoot(path)
        }
        if URL(fileURLWithPath: path).pathComponents.contains(where: { isProtectedBundleName($0) }) {
            throw CleanerError.forbiddenRoot(path)
        }
        var probe = URL(fileURLWithPath: path)
        let insideGitDir = URL(fileURLWithPath: path).pathComponents.contains(".git")
        while true {
            if isRepository(probe) {
                // A real git working tree may be cleaned: whatever git tracks stays protected and only
                // data outside git is offered (see Scanner.repoScan). Anything else stays refused.
                let gitTree = !insideGitDir && occupied(probe.appendingPathComponent(".git"))
                    && GitData.workTreeRoot(of: URL(fileURLWithPath: path))?.resolvingSymlinksInPath().path
                        == probe.resolvingSymlinksInPath().path
                if !gitTree { throw CleanerError.forbiddenRoot(tr("\(path) (внутри репозитория \(probe.path))", "\(path) (inside the repository \(probe.path))")) }
            }
            if probe.path == "/" || probe.path == home || probe.path == temp { break }
            probe.deleteLastPathComponent()
        }
    }

    static func occupied(_ u: URL) -> Bool { var st = stat(); return lstat(u.path, &st) == 0 }

    /// The scan root lies in a git working tree (checked without running git first).
    static func inGitWorkTree(_ url: URL) -> URL? {
        var probe = url.standardizedFileURL
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        while probe.path != "/" && probe.path != home {
            if occupied(probe.appendingPathComponent(".git")) { return GitData.workTreeRoot(of: url) }
            probe.deleteLastPathComponent()
        }
        return nil
    }

    static let libraryBundleExts: Set<String> = [
        "photoslibrary", "musiclibrary", "tvlibrary", "photolibrary", "aplibrary", "migratedphotolibrary",
        "fcpbundle", "logicx", "band", "imovielibrary", "lrcat", "lrdata", "xcodeproj", "xcworkspace",
        "sparsebundle", "vmwarevm", "pvm", "utm",
    ]

    static func isProtectedBundleName(_ name: String) -> Bool {
        libraryBundleExts.contains((name as NSString).pathExtension.lowercased())
    }

    static let vcsMarkers: Set<String> = [".git", ".hg", ".svn", "_darcs", ".bzr", ".fslckout"]

    /// A working copy (has a VCS marker inside) or a bare git repository (HEAD + objects/ + refs/).
    static func isRepository(_ dir: URL) -> Bool {
        let fm = FileManager.default
        if vcsMarkers.contains(where: { fm.fileExists(atPath: dir.appendingPathComponent($0).path) }) { return true }
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: dir.appendingPathComponent("HEAD").path)
            && fm.fileExists(atPath: dir.appendingPathComponent("objects").path, isDirectory: &isDir) && isDir.boolValue
            && fm.fileExists(atPath: dir.appendingPathComponent("refs").path, isDirectory: &isDir) && isDir.boolValue
    }

    /// Cloud-native documents are tiny pointer files on the Mac; the content lives only in the
    /// provider. Removing the pointer from a synced folder sends the real document to the cloud trash.
    public static let cloudStubExts: Set<String> = [
        "gdoc", "gsheet", "gslides", "gdraw", "gform", "gmap", "gsite", "gjam", "gtable", "gscript", "gnote",
        "paper", "papert", "web", "url", "webloc",
    ]

    /// Items written to more recently than this are protected.
    nonisolated(unsafe) public static var recentlyWritten: TimeInterval = 3 * 3600
    static let partialExts: Set<String> = ["crdownload", "part", "download", "partial", "opdownload"]
}

/// SF_DATALESS: file content lives in the cloud (iCloud/File Provider); touching it triggers a download.
private let SF_DATALESS_FLAG: UInt32 = 0x4000_0000

public struct Scanner {
    /// atime is bumped by Finder previews/QuickLook/indexing, so it is off by default.
    public var useAccessDate = false
    /// Above this many files, folders skip per-file Spotlight lookups (dates only).
    public var spotlightFileLimit = 2000

    public init(useAccessDate: Bool = false) { self.useAccessDate = useAccessDate }

    static let keys: [URLResourceKey] = [
        .isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .isAliasFileKey, .fileSizeKey, .totalFileAllocatedSizeKey, .creationDateKey,
        .contentModificationDateKey, .contentAccessDateKey, .addedToDirectoryDateKey,
        .ubiquitousItemDownloadingStatusKey, .isUbiquitousItemKey,
    ]

    /// Scans the direct children of `root`. Hidden entries are ignored entirely.
    public func scan(root: URL, excluding excluded: [URL] = []) throws -> [FileItem] {
        try Safety.checkRoot(root)
        let excludedPaths = excluded.map { $0.standardizedFileURL.resolvingSymlinksInPath().path }
        if let top = Safety.inGitWorkTree(root) {
            return try repoScan(root: root, top: top, excluding: excludedPaths)
        }
        let children = try FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: Self.keys, options: [.skipsHiddenFiles])
        let wanted = children.filter { child in
            let p = child.standardizedFileURL.resolvingSymlinksInPath().path
            // never offer the quarantine itself (or anything containing it)
            return !excludedPaths.contains(where: { p == $0 || $0.hasPrefix(p + "/") || p.hasPrefix($0 + "/") })
        }
        let top = Self.parallelMap(wanted) { child in autoreleasepool { item(at: child) } }.compactMap { $0 }
        return top.flatMap { (it: FileItem) -> [FileItem] in
            // a protected repository: its own code stays, but big data git does not track is offered
            guard it.isDirectory, it.protectedReason != nil || it.gitProject,
                  Self.isWorkTreeTop(URL(fileURLWithPath: it.path)) else { return [it] }
            return [it] + repoData(in: URL(fileURLWithPath: it.path), excluding: excludedPaths)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// `transform` over all elements on all cores, results in input order.
    static func parallelMap<T, R>(_ items: [T], _ transform: (T) -> R) -> [R] {
        var out = [R?](repeating: nil, count: items.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: items.count) { i in
            let r = transform(items[i])
            lock.lock(); out[i] = r; lock.unlock()
        }
        return out.map { $0! }
    }

    /// The folder itself holds the repository (.git folder, or a .git file for worktrees).
    static func isWorkTreeTop(_ dir: URL) -> Bool {
        QuarantineStore.occupied(dir.appendingPathComponent(".git"))
    }

    /// Big folders/files inside `repo` that git does not track (ignored or untracked).
    func repoData(in repo: URL, excluding excludedPaths: [String]) -> [FileItem] {
        guard let top = GitData.workTreeRoot(of: repo),
              top.resolvingSymlinksInPath().path == repo.resolvingSymlinksInPath().path else { return [] }
        return Self.parallelMap(GitData.untrackedTops(in: repo)) { dataItem(repo, $0, excludedPaths) }.compactMap { $0 }
    }

    /// The scan root is (inside) a git working tree. Each entry of the root, hidden ones included:
    /// anything holding a tracked file is protected (and the data git does not track inside it is
    /// offered separately); entries git does not track at all are offered as data. Never .git.
    func repoScan(root: URL, top: URL, excluding excludedPaths: [String]) throws -> [FileItem] {
        let base = top.standardizedFileURL.resolvingSymlinksInPath().path
        func rel(_ u: URL) -> String? {
            let p = u.standardizedFileURL.resolvingSymlinksInPath().path
            return p.hasPrefix(base + "/") ? String(p.dropFirst(base.count + 1)) : nil
        }
        let tracked = GitData.trackedIndex(in: top)
        let untracked = GitData.untrackedTops(in: top)
        let children = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: Self.keys, options: [])
        // each entry is measured on its own core; every piece of untracked data inside it too
        var jobs: [(URL, String, Bool)] = []   // (url, rel, is a tracked entry itself)
        for child in children {
            let name = child.lastPathComponent
            guard name != ".git", name != ".DS_Store", let r = rel(child) else { continue }
            let p = child.standardizedFileURL.resolvingSymlinksInPath().path
            if excludedPaths.contains(where: { p == $0 || $0.hasPrefix(p + "/") || p.hasPrefix($0 + "/") }) { continue }
            if tracked.contains(r) {
                jobs.append((child, r, true))
                for u in untracked where u.hasPrefix(r + "/") { jobs.append((top.appendingPathComponent(u), u, false)) }
            } else {
                jobs.append((child, r, false))
            }
        }
        let out: [FileItem] = Self.parallelMap(jobs) { job -> FileItem? in
            let (url, r, isTracked) = job
            guard isTracked else { return dataItem(top, r, excludedPaths) }
            guard var it = autoreleasepool(invoking: { item(at: url) }) else { return nil }
            if it.protectedReason == nil { it = it.protected(tr("есть файлы в git — код не трогаю; данные вне git внутри показаны отдельно", "has files in git — code is left alone; data outside git inside is shown separately")) }
            return it
        }.compactMap { $0 }
        return out.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// One piece of data inside a working tree that git does not track (folder or big file).
    func dataItem(_ repo: URL, _ rel: String, _ excludedPaths: [String]) -> FileItem? {
            guard !rel.contains("\n"), !rel.contains("\r") else { return nil }
            let u = repo.appendingPathComponent(rel)
            var st = stat()
            guard lstat(u.path, &st) == 0 else { return nil }
            let mode = st.st_mode & S_IFMT
            guard mode == S_IFDIR || mode == S_IFREG else { return nil }       // never links (ours included)
            if mode == S_IFREG && Int64(st.st_size) < GitData.minSize { return nil }
            let p = u.standardizedFileURL.resolvingSymlinksInPath().path
            if excludedPaths.contains(where: { p == $0 || $0.hasPrefix(p + "/") || p.hasPrefix($0 + "/") }) { return nil }
            guard var it = autoreleasepool(invoking: { item(at: u) }), it.size >= GitData.minSize else { return nil }
            it.repoRoot = repo.path
            it.repoRel = rel
            return it
    }

    func item(at url: URL) -> FileItem? {
        guard let v = try? url.resourceValues(forKeys: Set(Self.keys)) else { return nil }
        let name = url.lastPathComponent
        var protectedReason: String?
        if v.isSymbolicLink == true { protectedReason = tr("символическая ссылка", "symbolic link") }
        else if v.isAliasFile == true { protectedReason = tr("ссылка (псевдоним) — например, на файл в архиве", "link (Finder alias) — for example, to a file in the archive") }
        let cloud = QuarantineStore.isCloud(url)
        if isDataless(url) || isCloudOnly(v) {
            protectedReason = cloud ? tr("только в облаке — места на Mac не занимает", "only in the cloud — takes no space on the Mac") : tr("лежит в iCloud, не скачан на Mac", "in iCloud, not downloaded to the Mac")
        }
        if Safety.isProtectedBundleName(name) { protectedReason = tr("медиатека/проект программы", "an app library or project") }
        if cloud {
            if Safety.cloudStubExts.contains((name as NSString).pathExtension.lowercased()) {
                protectedReason = tr("документ живёт только в облаке (Google Docs и т.п.) — архивация удалила бы его из облака", "the document lives only in the cloud (Google Docs and similar) — archiving would delete it from the cloud")
            } else if (try? url.resourceValues(forKeys: [.ubiquitousItemIsSharedKey]))?.ubiquitousItemIsShared == true {
                protectedReason = tr("общий доступ в облаке — архивация убрала бы его у всех участников", "shared in the cloud — archiving would remove it for everyone")
            }
        }

        var size = Int64(v.fileSize ?? 0)
        var local = Int64(v.totalFileAllocatedSize ?? 0)
        var count = 1
        var modified = v.contentModificationDate
        var accessed = v.contentAccessDate
        var (lastUsed, useCount) = Self.spotlight(url)
        let isDir = v.isDirectory == true && v.isSymbolicLink != true
        var changed = Self.ctime(url)
        var incomplete = v.addedToDirectoryDate == nil

        var gitProject = false
        var gitSummary: String?
        if isDir && protectedReason == nil, let stub = ProjectStub.marker(at: url) {
            protectedReason = tr("заглушка: проект в архиве (партия \(stub.batchId), №\(stub.itemId))", "stub: the project is in the archive (batch \(stub.batchId), #\(stub.itemId))")
        }
        if isDir && protectedReason == nil && Safety.isRepository(url) {
            switch GitProject.check(url) {
            case .ok(let summary): gitProject = true; gitSummary = summary
            case .blocked(let why): protectedReason = why
            }
        }
        if isDir && protectedReason == nil {
            let agg = aggregate(dir: url, wholeProject: gitProject)
            size = agg.size
            local = agg.local
            count = agg.count
            modified = maxDate(modified, agg.modified)
            accessed = maxDate(accessed, agg.accessed)
            lastUsed = maxDate(lastUsed, agg.lastUsed)
            if let c = agg.useCount { useCount = (useCount ?? 0) + c }
            changed = maxDate(changed, agg.changed)
            protectedReason = agg.protectedReason
            if agg.incomplete { incomplete = true }
            // repositories inside: the folder may still go whole (they travel intact), unless git
            // elsewhere points into it
            let nested = agg.repos.filter { !$0.hasPrefix(url.path + "/.git") }
            if protectedReason == nil && !nested.isEmpty {
                switch GitProject.checkContainer(url, repos: nested).0 {
                case .blocked(let why): protectedReason = why
                case .ok(let s):
                    gitProject = true
                    gitSummary = gitSummary.map { $0 + " · " + s } ?? s
                }
            }
        }
        if Safety.partialExts.contains((name as NSString).pathExtension.lowercased()),
           let m = modified, Date().timeIntervalSince(m) < 86_400 {
            protectedReason = tr("ещё загружается", "still downloading")
        }
        // Anything written to in the last hours may still be downloading or open in a program
        // (a browser writes a big download under its final name): never offered, whatever the name.
        if protectedReason == nil, Safety.recentlyWritten > 0, let m = maxDate(modified, changed), Date().timeIntervalSince(m) < Safety.recentlyWritten {
            protectedReason = tr("менялся меньше \(Int(Safety.recentlyWritten / 3600)) ч назад — возможно, ещё скачивается или открыт", "changed less than \(Int(Safety.recentlyWritten / 3600)) h ago — may still be downloading or open")
        }

        // ctime moves on copy/move/rename/xattr change, so a freshly copied old file still looks fresh.
        var trusted: [Date?] = [modified, lastUsed, v.addedToDirectoryDate, v.creationDate, changed]
        if useAccessDate { trusted.append(accessed) }
        let lastActivity = trusted.compactMap { $0 }.filter { $0 <= Date().addingTimeInterval(86_400) }.max()
            ?? Date()  // unknown dates => treat as just used (safe side)

        return FileItem(
            path: url.path, name: name, isDirectory: isDir, isPackage: v.isPackage == true,
            size: size, fileCount: count, created: v.creationDate, modified: modified, accessed: accessed,
            added: v.addedToDirectoryDate, lastUsed: lastUsed, useCount: useCount,
            lastActivity: lastActivity, protectedReason: protectedReason, activityIncomplete: incomplete,
            localSize: local, inCloud: cloud, gitProject: gitProject, gitSummary: gitSummary)
    }

    struct Aggregate {
        var size: Int64 = 0, count = 0, local: Int64 = 0
        var modified: Date?, accessed: Date?, lastUsed: Date?, useCount: Int?, changed: Date?
        var protectedReason: String?
        var incomplete = false
        /// Repositories found inside (they decide whether the folder may go whole).
        var repos: [String] = []
    }

    /// `wholeProject`: a git project moving as one unit — repositories inside it (its own .git,
    /// nested clones, Claude/Codex worktrees under it) travel along intact, so they do not protect it.
    func aggregate(dir: URL, wholeProject: Bool = false) -> Aggregate {
        // One fts walk with plain stat (no Foundation property lookups per file) and one Spotlight
        // query for the whole folder: the same facts as before, many times faster on big trees.
        var a = Aggregate()
        let rootIsCloud = QuarantineStore.isCloud(dir)
        let cPath = strdup(dir.path)
        defer { free(cPath) }
        var argv: [UnsafeMutablePointer<CChar>?] = [cPath, nil]
        guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else {
            a.incomplete = true
            return a
        }
        defer { fts_close(fts) }
        func date(_ t: timespec) -> Date { Date(timeIntervalSince1970: TimeInterval(t.tv_sec) + TimeInterval(t.tv_nsec) / 1e9) }
        var unreadable = false
        while let ent = fts_read(fts) {
            let info = Int32(ent.pointee.fts_info)
            if ent.pointee.fts_level == 0 {   // the folder itself: only its post-order visit or errors
                if info == FTS_DNR || info == FTS_ERR { unreadable = true }
                continue
            }
            let entPath = String(cString: ent.pointee.fts_path)
            let name = (entPath as NSString).lastPathComponent
            switch info {
            case FTS_DP:
                continue
            case FTS_DNR, FTS_ERR, FTS_NS:
                unreadable = true
                continue
            default: break
            }
            if Safety.vcsMarkers.contains(name) {
                let r = (entPath as NSString).deletingLastPathComponent
                if r != dir.path && !a.repos.contains(r) { a.repos.append(r) }
            } else if name == "HEAD" && info != FTS_D,
                      Safety.isRepository(URL(fileURLWithPath: entPath).deletingLastPathComponent()) {
                let r = (entPath as NSString).deletingLastPathComponent
                // a bare repository (not the .git folder of a working tree, counted above)
                if (r as NSString).lastPathComponent != ".git" && !a.repos.contains(r) { a.repos.append(r) }
            }
            if Safety.isProtectedBundleName(name) { a.protectedReason = tr("внутри медиатека/проект программы", "contains an app library or project") }
            if info == FTS_D || info == FTS_DC || info == FTS_SL || info == FTS_SLNONE { continue }  // links never followed
            guard let sp = ent.pointee.fts_statp else { continue }
            let st = sp.pointee
            if rootIsCloud && Safety.cloudStubExts.contains((name as NSString).pathExtension.lowercased()) {
                a.protectedReason = tr("внутри документы, которые живут только в облаке (Google Docs и т.п.)", "contains documents that live only in the cloud (Google Docs and similar)")
            }
            if st.st_flags & SF_DATALESS_FLAG != 0 && !rootIsCloud { a.protectedReason = tr("часть файлов в iCloud, не скачана", "some files are in iCloud, not downloaded") }
            a.count += 1
            a.size += Int64(st.st_size)
            a.local += Int64(st.st_blocks) * 512
            a.modified = maxDate(a.modified, date(st.st_mtimespec))
            a.accessed = maxDate(a.accessed, date(st.st_atimespec))
            a.changed = maxDate(a.changed, date(st.st_ctimespec))
        }
        if unreadable { a.incomplete = true }
        if a.count > 0 {
            if let (d, c) = Self.spotlightInside(dir) {
                a.lastUsed = d
                a.useCount = c
            } else {
                a.incomplete = true   // Spotlight could not answer: opening dates unknown
            }
        }
        return a
    }

    /// Latest "opened" date and total open count of anything inside `dir`: one Spotlight query.
    /// nil if the query could not run.
    static func spotlightInside(_ dir: URL) -> (Date?, Int?)? {
        guard let q = MDQueryCreate(kCFAllocatorDefault, "kMDItemLastUsedDate == *" as CFString,
                                    [kMDItemLastUsedDate as String, "kMDItemUseCount"] as CFArray, nil) else { return nil }
        MDQuerySetSearchScope(q, [dir.path] as CFArray, 0)
        guard MDQueryExecute(q, CFOptionFlags(kMDQuerySynchronous.rawValue)) else { return nil }
        MDQueryStop(q)
        var latest: Date?
        var count: Int?
        for i in 0..<MDQueryGetResultCount(q) {
            if let p = MDQueryGetAttributeValueOfResultAtIndex(q, kMDItemLastUsedDate, i),
               let d = Unmanaged<AnyObject>.fromOpaque(p).takeUnretainedValue() as? Date {
                latest = maxDate(latest, d)
            }
            if let p = MDQueryGetAttributeValueOfResultAtIndex(q, "kMDItemUseCount" as CFString, i),
               let n = Unmanaged<AnyObject>.fromOpaque(p).takeUnretainedValue() as? NSNumber {
                count = (count ?? 0) + n.intValue
            }
        }
        return (latest, count)
    }

    static func spotlight(_ url: URL) -> (Date?, Int?) {
        guard let item = MDItemCreateWithURL(kCFAllocatorDefault, url as CFURL) else { return (nil, nil) }
        let date = MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date
        let count = (MDItemCopyAttribute(item, "kMDItemUseCount" as CFString) as? NSNumber)?.intValue
        return (date, count)
    }

    /// Inode change time (st_ctime), not settable by apps.
    static func ctime(_ url: URL) -> Date? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(st.st_ctimespec.tv_sec))
    }

    func isDataless(_ url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        return st.st_flags & SF_DATALESS_FLAG != 0
    }

    func isCloudOnly(_ v: URLResourceValues) -> Bool {
        guard v.isUbiquitousItem == true, let s = v.ubiquitousItemDownloadingStatus else { return false }
        return s != .current
    }
}

func maxDate(_ a: Date?, _ b: Date?) -> Date? {
    switch (a, b) {
    case let (x?, y?): return max(x, y)
    default: return a ?? b
    }
}

public func formatBytes(_ n: Int64) -> String {
    guard n != 0 else { return "—" }
    // ByteCountFormatter takes the system locale: "4,3 GB" in an English interface on a Russian Mac.
    // Units in the app's language, the decimal separator to match.
    let s = ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    return L10n.isRussian ? s.replacingOccurrences(of: ".", with: ",") : s.replacingOccurrences(of: ",", with: ".")
}
