import CoreServices
import Foundation

// MARK: - Configuration

public struct Config: Codable, Sendable {
    public var quarantineRoot: String
    /// UUID of the disk the quarantine must live on; protects against writing into an
    /// empty /Volumes/<name> folder on the system disk when the external drive is unplugged.
    public var volumeUUID: String?
    public var retentionDays: Int
    /// Items left as a link ("offloaded") are deleted only after this many days without being
    /// opened or changed through the link; every use restarts the clock.
    public var offloadIdleDays: Int
    public var policy: Policy
    /// When set, the archive lives inside this APFS sparse-bundle image (e.g. on an exFAT SSD),
    /// which is attached automatically; small files then cost 4 KB instead of a whole exFAT cluster.
    public var containerImage: String?
    /// Folder inside the image that holds the batches. The image's mount point is NOT stored:
    /// it is looked up each time (another disk may already use the same volume name).
    public var containerSubpath: String?
    /// Where the archive was before it moved into the image (kept until verified and removed).
    public var previousArchiveRoot: String?
    /// Archives used before the current one, which may still hold items (and links to them):
    /// their disks/images are attached and their link anchors kept current when available.
    public var otherArchives: [ArchiveRef] = []
    /// The archive's own ID (the file inside it), remembered so that the same archive reached under
    /// another path is recognised as the same one.
    public var archiveID: String?
    /// Superseded copies (e.g. the folder an archive was migrated out of): never to be used again.
    public var retiredRoots: [String] = []
    public var retiredArchiveIDs: [String] = []
    /// Which AI gives advice and through which logged-in accounts.
    public var ai: AISettings = AISettings()

    /// Identity used to tell archives apart in settings (not for links: those use the archive's own ID).
    public var locationKey: String {
        containerImage ?? URL(fileURLWithPath: quarantineRoot).standardizedFileURL.path
    }

    /// For images: the subpath, also for configs written before it existed ("/Volumes/X/Archive" → "Archive").
    public var resolvedSubpath: String {
        if let s = containerSubpath { return s }
        let comps = URL(fileURLWithPath: quarantineRoot).pathComponents
        return comps.count > 3 && comps[1] == "Volumes" ? comps[3...].joined(separator: "/") : "Archive"
    }

    public init(quarantineRoot: String, volumeUUID: String? = nil, retentionDays: Int = 90,
                offloadIdleDays: Int = 180, policy: Policy = Policy()) {
        self.quarantineRoot = quarantineRoot
        self.volumeUUID = volumeUUID
        self.retentionDays = retentionDays
        self.offloadIdleDays = offloadIdleDays
        self.policy = policy
    }

    /// Missing keys fall back to defaults, so configs written by older versions keep loading.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        quarantineRoot = try c.decode(String.self, forKey: .quarantineRoot)
        volumeUUID = try c.decodeIfPresent(String.self, forKey: .volumeUUID)
        retentionDays = try c.decodeIfPresent(Int.self, forKey: .retentionDays) ?? 90
        offloadIdleDays = try c.decodeIfPresent(Int.self, forKey: .offloadIdleDays) ?? 180
        containerImage = try c.decodeIfPresent(String.self, forKey: .containerImage)
        containerSubpath = try c.decodeIfPresent(String.self, forKey: .containerSubpath)
        previousArchiveRoot = try c.decodeIfPresent(String.self, forKey: .previousArchiveRoot)
        otherArchives = try c.decodeIfPresent([ArchiveRef].self, forKey: .otherArchives) ?? []
        archiveID = try c.decodeIfPresent(String.self, forKey: .archiveID)
        retiredRoots = try c.decodeIfPresent([String].self, forKey: .retiredRoots) ?? []
        retiredArchiveIDs = try c.decodeIfPresent([String].self, forKey: .retiredArchiveIDs) ?? []
        policy = try c.decodeIfPresent(Policy.self, forKey: .policy) ?? Policy()
        ai = (try? c.decodeIfPresent(AISettings.self, forKey: .ai)) ?? AISettings()
    }
}

/// Where an earlier archive lives (enough to attach it and keep its links working).
public struct ArchiveRef: Codable, Sendable, Equatable {
    public var quarantineRoot: String
    public var volumeUUID: String?
    public var containerImage: String?
    public var containerSubpath: String?
    public var archiveID: String?

    public init(_ c: Config) {
        archiveID = c.archiveID
        quarantineRoot = c.quarantineRoot
        volumeUUID = c.volumeUUID
        containerImage = c.containerImage
        containerSubpath = c.containerSubpath
    }

    public var config: Config {
        var c = Config(quarantineRoot: quarantineRoot, volumeUUID: volumeUUID)
        c.containerImage = containerImage
        c.containerSubpath = containerSubpath
        c.archiveID = archiveID
        return c
    }
}

public enum AppFiles {
    public static var supportDir: URL {
        if let h = ProcessInfo.processInfo.environment["AICLEANER_HOME"], !h.isEmpty {
            return URL(fileURLWithPath: (h as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AICleaner")
    }
    public static var configURL: URL { supportDir.appendingPathComponent("config.json") }
    public static var feedbackURL: URL { supportDir.appendingPathComponent("feedback.json") }

    public static func load<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONCoding.decoder.decode(T.self, from: data)
    }

    public static func save<T: Encodable>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Durable.write(JSONCoding.encoder.encode(value), to: url)
    }
}

enum JSONCoding {
    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}

// MARK: - Manifest

public enum ItemStatus: String, Codable, Sendable {
    /// Transfer started but not confirmed (only seen after a crash; `recover()` resolves it).
    case moving
    /// Cross-disk copy verified and recorded; the original may be partly deleted. Never discard the copy.
    case verified
    case quarantined, restored, purged, failed
}

public struct SavedXattr: Codable, Sendable {
    public let name: String
    public let base64: String
}

public struct ManifestItem: Codable, Sendable {
    public let id: Int
    public let originalPath: String
    /// Relative to the batch folder.
    public let storedRelPath: String
    public let name: String
    public let isDirectory: Bool
    public let size: Int64
    public let category: Category
    public let reasons: [String]
    public let lastActivity: Date
    public var contentHash: String?
    public let posixPermissions: Int?
    public let created: Date?
    public let modified: Date?
    public let tags: [String]
    public let xattrs: [SavedXattr]
    /// `._*` files that already existed in the source tree (everything else named `._*`
    /// after a restore from exFAT is an artefact and is removed).
    public let preexistingAppleDouble: [String]
    /// Permissions of every entry inside a folder (relative path → mode); exFAT keeps none of them.
    /// Old batches keep them here; new ones in `treeModesFile` (a folder with 300 000 files made the
    /// manifest 240 MB, and it is rewritten several times per object).
    public var treeModes: [String: Int]? = nil
    /// The same, in a file of its own: path relative to the batch folder ("modes/3.json").
    public var treeModesFile: String? = nil
    /// Recorded before the transfer starts; tells crash recovery whether a copy or a rename was used.
    public var crossDisk: Bool? = nil
    /// "Offloaded": a Finder alias pointing at the stored copy, so Spotlight finds it and a double-click
    /// opens it from the archive (mounting the image if needed). Now "<name> (архив)" next to the
    /// original; in archives made before links came in pairs it sits at `originalPath` itself.
    public var aliasPath: String? = nil
    /// "Offloaded": a symbolic link at `originalPath` (via the anchor) — works in Terminal and IDEs.
    public var symlinkPath: String? = nil
    /// Links must be left (set before the move, so a crash in between can be repaired later).
    public var linksWanted: Bool? = nil
    /// Data from inside a git working tree that git does not track: the tree's top folder.
    public var repoRoot: String? = nil
    /// Git ignored the item before it moved (then its symbolic link has to be hidden too).
    public var gitIgnoredBefore: Bool? = nil
    /// Lines we added to the repository's local exclude file (removed again on restore/purge).
    public var gitExcludeFile: String? = nil
    public var gitExcludeLines: [String]? = nil
    /// A whole git project: the stub folder left at `originalPath` (README/AGENTS.md/CLAUDE.md + marker).
    public var projectStub: String? = nil
    /// Its git state when it moved.
    public var gitSummary: String? = nil
    /// A linked worktree we locked in its main repository before moving (unlocked on restore).
    public var gitWorktreeLocked: Bool? = nil
    /// Linked worktrees inside the item (relative paths, "" = the item itself) we locked before moving.
    public var gitLockedWorktrees: [String]? = nil
    /// Set when the stored copy was opened or changed through the alias; such items are never purged.
    public var usedInQuarantine: Bool? = nil
    /// When the transfer finished (baseline for "opened or changed since").
    public var storedAt: Date? = nil
    public var status: ItemStatus
    public var restoredTo: String?
    public var note: String?
}

public struct Manifest: Codable, Sendable {
    public let batchId: String
    public let createdAt: Date
    public let purgeAfter: Date
    public let sourceRoot: String
    public var items: [ManifestItem]

    public var activeSize: Int64 { items.filter { $0.status == .quarantined }.reduce(0) { $0 + $1.size } }
}

// MARK: - Store

public struct QuarantineStore {
    public let config: Config
    public var log: (String) -> Void
    /// Live progress of a transfer (stages, threads, bytes) and the "stop after this object" switch.
    public var monitor: TransferMonitor?
    let fm = FileManager.default

    public init(config: Config, log: @escaping (String) -> Void = { _ in }) {
        self.config = config
        self.log = log
    }

    /// Free space that must remain on the quarantine disk after a transfer.
    nonisolated(unsafe) public static var spaceMargin: Int64 = 512 * 1_048_576

    public var root: URL {
        if let image = config.containerImage, let mp = ArchiveImage.mountPoint(of: URL(fileURLWithPath: image)) {
            return mp.appendingPathComponent(config.resolvedSubpath).standardizedFileURL
        }
        return URL(fileURLWithPath: (config.quarantineRoot as NSString).expandingTildeInPath).standardizedFileURL
    }

    // MARK: cloud folders (Google Drive, Dropbox, OneDrive, iCloud Drive…)

    /// Test hook: extra folders to treat as cloud storage.
    nonisolated(unsafe) public static var extraCloudRoots: [String] = []

    /// The provider's top folder if `url` lives in cloud storage, e.g.
    /// ~/Library/CloudStorage/GoogleDrive-name@example.com or ~/Library/Mobile Documents/com~apple~CloudDocs.
    public static func cloudProviderRoot(of url: URL) -> URL? {
        let p = url.standardizedFileURL.path
        for extra in extraCloudRoots where p == extra || p.hasPrefix(extra + "/") { return URL(fileURLWithPath: extra) }
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let cloudStorage = home + "/Library/CloudStorage/"
        if p.hasPrefix(cloudStorage) {
            let first = p.dropFirst(cloudStorage.count).split(separator: "/").first.map(String.init) ?? ""
            return first.isEmpty ? nil : URL(fileURLWithPath: cloudStorage + first)
        }
        let icloud = home + "/Library/Mobile Documents/com~apple~CloudDocs"
        if p == icloud || p.hasPrefix(icloud + "/") { return URL(fileURLWithPath: icloud) }
        // providers that sync an ordinary folder in the home folder (Google Drive "mirror" mode, older Dropbox/OneDrive)
        for m in mirrorRoots where p == m.path || p.hasPrefix(m.path + "/") { return m }
        return nil
    }

    public static func isCloud(_ url: URL) -> Bool { cloudProviderRoot(of: url) != nil }

    /// Synced folders right in the home folder, if present.
    public static var mirrorRoots: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return ["My Drive", "Google Drive", "Dropbox", "OneDrive"].map { home.appendingPathComponent($0) }
            .filter { var d: ObjCBool = false; return FileManager.default.fileExists(atPath: $0.path, isDirectory: &d) && d.boolValue }
    }

    /// Rename is only safe on a plain local disk; cloud folders always go through copy → verify,
    /// so nothing is "moved" into or out of a sync engine without a checked copy.
    static func canRename(_ a: URL, _ b: URL) -> Bool {
        sameVolume(a, b) && !isCloud(a) && !isCloud(b)
    }

    public static func volumeUUID(of url: URL) -> String? {
        var probe = url.standardizedFileURL
        while !FileManager.default.fileExists(atPath: probe.path), probe.path != "/" { probe.deleteLastPathComponent() }
        return try? probe.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    }

    /// Refuses paths under /Volumes/<name> unless <name> is really a mounted disk.
    static func assertMounted(_ url: URL) throws {
        let comps = url.standardizedFileURL.pathComponents
        guard comps.count >= 3, comps[1] == "Volumes" else { return }
        let mount = URL(fileURLWithPath: "/Volumes").appendingPathComponent(comps[2])
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: mount.path, isDirectory: &isDir), isDir.boolValue,
              let vol = try? mount.resourceValues(forKeys: [.volumeURLKey]).volume,
              vol.standardizedFileURL.path == mount.standardizedFileURL.path
        else { throw CleanerError.volumeNotMounted(mount.path) }
    }

    /// Checks that the quarantine disk is the configured, mounted one; creates the folder only then.
    @discardableResult
    public func prepareRoot(create: Bool = true) throws -> URL {
        var r = root
        if let image = config.containerImage {
            // The image sits on some disk: that disk must be there; then attach the image (if needed)
            // and use wherever macOS mounted it.
            let imageURL = URL(fileURLWithPath: image)
            try Self.assertMounted(imageURL)
            if let provider = Self.cloudProviderRoot(of: imageURL), !Self.occupied(provider) {
                throw CleanerError.volumeNotMounted(provider.path)
            }
            guard Self.occupied(imageURL) else { throw CleanerError.notFound(tr("образ архива \(image)", "archive disk image \(image)")) }
            let mp = try ArchiveImage.mountPoint(of: imageURL) ?? ArchiveImage.attach(imageURL)
            r = mp.appendingPathComponent(config.resolvedSubpath).standardizedFileURL
        }
        if let provider = Self.cloudProviderRoot(of: r), !Self.occupied(provider) {
            // signed out / provider removed: never create an empty look-alike folder
            throw CleanerError.volumeNotMounted(provider.path)
        }
        try Self.assertMounted(r)
        if let expected = config.volumeUUID {
            let found = Self.volumeUUID(of: r)
            guard found == expected else { throw CleanerError.wrongVolume(expected: expected, found: found) }
        }
        if create { try fm.createDirectory(at: r, withIntermediateDirectories: true) }
        // Symbolic links left in place of offloaded items go through the anchor: keep it on the
        // live root (the image may have been mounted under another name this time).
        if Self.occupied(r) {
            Self.ensureArchiveID(in: r)
            Self.setAnchor(linkAnchor, to: r)
            // links from the first version use one shared anchor; keep it on the active archive
            // (never taken over from another archive that is still there)
            if Self.occupied(Self.legacyLinkAnchor),
               AppFiles.load(Config.self, from: AppFiles.configURL)?.locationKey == config.locationKey {
                let cur = (try? fm.destinationOfSymbolicLink(atPath: Self.legacyLinkAnchor.path)).map { URL(fileURLWithPath: $0) }
                let foreign = cur.map { Self.occupied($0) && Self.archiveID(at: $0) != nil && Self.archiveID(at: $0) != Self.archiveID(at: r) } ?? false
                if !foreign { Self.setAnchor(Self.legacyLinkAnchor, to: r) }
            }
        }
        return r
    }

    func manifestURL(_ batchDir: URL) -> URL { batchDir.appendingPathComponent("manifest.json") }

    /// The file with per-file permissions of an item, only if the manifest's path stays inside `modes/`.
    static func modesURL(_ dir: URL, _ f: String?) -> URL? {
        guard let f, f.hasPrefix("modes/"), !f.contains(".."), !f.contains("//") else { return nil }
        let u = dir.appendingPathComponent(f).standardizedFileURL
        guard u.path.hasPrefix(dir.standardizedFileURL.path + "/modes/") else { return nil }
        return u
    }

    func saveManifest(_ m: Manifest, in batchDir: URL) throws {
        try autoreleasepool { try AppFiles.save(m, to: manifestURL(batchDir)) }
    }

    public func batches() throws -> [(dir: URL, manifest: Manifest)] {
        let r = try prepareRoot(create: false)
        guard fm.fileExists(atPath: r.path) else { return [] }
        return try fm.contentsOfDirectory(at: r, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            .compactMap { dir in AppFiles.load(Manifest.self, from: manifestURL(dir)).map { (dir, $0) } }
            .sorted { $0.manifest.createdAt < $1.manifest.createdAt }
    }

    static func sameVolume(_ a: URL, _ b: URL) -> Bool {
        func vid(_ u: URL) -> NSObject? {
            var p = u.standardizedFileURL
            while !FileManager.default.fileExists(atPath: p.path), p.path != "/" { p.deleteLastPathComponent() }
            return (try? p.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
        }
        guard let x = vid(a), let y = vid(b) else { return false }
        return x.isEqual(y)
    }

    /// exFAT/FAT forbid these characters; the manifest keeps the real name.
    static func storageName(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "\"*/:<>?\\|").union(.controlCharacters)
        var s = String(name.unicodeScalars.map { bad.contains($0) ? "_" : Character($0) })
        while s.hasSuffix(".") || s.hasSuffix(" ") { s.removeLast() }
        if s.utf16.count > 200 { s = String(s.prefix(180)) + "…" + (name as NSString).pathExtension }
        return s.isEmpty ? "item" : s
    }

    static func batchId(for date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return f.string(from: date)
    }

    // MARK: locking

    /// One state-changing aiclean at a time (two processes could otherwise undo each other's transfers).
    func withLock<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: AppFiles.supportDir, withIntermediateDirectories: true)
        let path = AppFiles.supportDir.appendingPathComponent("aiclean.lock").path
        let fd = open(path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { throw CleanerError.invalidState(tr("не удалось открыть файл блокировки \(path)", "could not open the lock file \(path)")) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw CleanerError.invalidState(tr("уже работает другой aiclean — дождитесь его завершения", "another aiclean is already running — wait for it to finish"))
        }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }

    // MARK: aliases (offloaded items)

    static func writeAlias(at aliasPath: URL, to target: URL) throws {
        // The alias is a file even when the original was a folder (a folder URL ends in "/").
        let aliasURL = URL(fileURLWithPath: aliasPath.path, isDirectory: false)
        guard !occupied(aliasURL) else { throw CleanerError.invalidState(tr("место уже занято: \(aliasURL.path)", "the place is already taken: \(aliasURL.path)")) }
        let data = try target.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
        try URL.writeBookmarkData(data, to: aliasURL)
    }

    /// True only for a Finder alias file at `url` that resolves to exactly `target` — i.e. our own link.
    static func isOurAlias(_ url: URL, pointingTo target: URL) -> Bool {
        guard (try? url.resourceValues(forKeys: [.isAliasFileKey]))?.isAliasFile == true,
              (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true,
              let resolved = try? URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting])
        else { return false }
        return resolved.resolvingSymlinksInPath().standardizedFileURL.path
            == target.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// The latest moment the stored copy was opened (Spotlight last-used date) or changed, but never
    /// earlier than `since` (when it entered the quarantine).
    static func lastTouched(_ stored: URL, since: Date) -> Date {
        var latest = since
        if let item = MDItemCreateWithURL(kCFAllocatorDefault, stored as CFURL),
           let used = MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date { latest = max(latest, used) }
        let base = stored.standardizedFileURL.path
        for rel in [""] + RawFS.walk(stored) where !(rel as NSString).lastPathComponent.hasPrefix("._") {
            let p = base + rel
            if let m = (try? FileManager.default.attributesOfItem(atPath: p))?[.modificationDate] as? Date { latest = max(latest, m) }
            if let item = MDItemCreateWithURL(kCFAllocatorDefault, URL(fileURLWithPath: p) as CFURL),
               let used = MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date { latest = max(latest, used) }
        }
        return latest
    }

    /// Ordinary item: due once the batch's quarantine period is over.
    /// Offloaded item (link left in place): additionally needs `offloadIdleDays` without any use.
    /// Whole project (stub left in place): kept at least `offloadIdleDays` after it moved.
    func purgeDate(_ e: ManifestItem, in m: Manifest, dir: URL) -> Date {
        if e.projectStub != nil {
            let since = e.storedAt ?? m.createdAt
            return max(m.purgeAfter, since.addingTimeInterval(Double(max(config.offloadIdleDays, config.retentionDays)) * 86_400))
        }
        guard e.aliasPath != nil || e.symlinkPath != nil else { return m.purgeAfter }
        let since = e.storedAt ?? m.createdAt
        let touched = Self.lastTouched(dir.appendingPathComponent(e.storedRelPath), since: since)
        return max(m.purgeAfter, touched.addingTimeInterval(Double(config.offloadIdleDays) * 86_400))
    }

    /// lstat-based: a dangling symlink also counts as "something is there".
    static func occupied(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0
    }

    /// File systems that cannot hold macOS extended attributes natively (they emulate them with `._` files).
    public static func lacksNativeXattrs(_ url: URL) -> Bool {
        var probe = url.standardizedFileURL
        while !occupied(probe), probe.path != "/" { probe.deleteLastPathComponent() }
        var sf = statfs()
        guard statfs(probe.path, &sf) == 0 else { return true }
        let type = withUnsafeBytes(of: sf.f_fstypename) { raw in
            String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
        }
        return ["exfat", "msdos", "smbfs", "ntfs", "webdav"].contains(type.lowercased())
    }

    // MARK: quarantine

    /// Moves the given items into a new dated batch. Each item is copied, verified byte-for-byte,
    /// checkpointed as `.verified`, and only then removed from its original place
    /// (a plain atomic rename when on the same disk).
    public func quarantine(_ list: [Assessment], sourceRoot: URL, now: Date = Date(),
                           leaveAlias: (Assessment) -> Bool = { _ in false }) throws -> (dir: URL, manifest: Manifest) {
        try withLock { try quarantineLocked(list, sourceRoot: sourceRoot, now: now, leaveAlias: leaveAlias) }
    }

    func quarantineLocked(_ list: [Assessment], sourceRoot: URL, now: Date,
                          leaveAlias: (Assessment) -> Bool) throws -> (dir: URL, manifest: Manifest) {
        let r = try prepareRoot()
        _ = try recoverLocked()
        let rootReal = r.resolvingSymlinksInPath().path
        // something inside a chosen folder (e.g. node_modules of a chosen project) travels with it
        let chosen = list.map { URL(fileURLWithPath: $0.item.path).standardizedFileURL.path }
        let list = list.filter { a in
            let p = URL(fileURLWithPath: a.item.path).standardizedFileURL.path
            let inside = chosen.contains { $0 != p && p.hasPrefix($0 + "/") }
            if inside { log(tr("входит в выбранную папку, уедет вместе с ней: \(a.item.displayName)", "inside a selected folder, moves with it: \(a.item.displayName)")) }
            return !inside
        }
        for a in list {
            let p = URL(fileURLWithPath: a.item.path).resolvingSymlinksInPath().path
            if a.verdict == .protected || a.item.protectedReason != nil {
                throw CleanerError.invalidState(tr("Защищённый объект нельзя отправить в архив: \(a.item.name)", "A protected item cannot be moved to the archive: \(a.item.name)"))
            }
            if p == rootReal || p.hasPrefix(rootReal + "/") || rootReal.hasPrefix(p + "/") {
                throw CleanerError.invalidState(tr("Объект пересекается с папкой архива: \(p)", "The item overlaps the archive folder: \(p)"))
            }
        }
        let crossDisk = !Self.canRename(sourceRoot, r)
        if crossDisk {
            let need = list.reduce(Int64(0)) { $0 + $1.item.size } + Self.spaceMargin
            var avail = Int64((try? r.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity ?? 0)
            if let image = config.containerImage {  // a sparse image can only grow as far as its host disk allows
                let host = URL(fileURLWithPath: image).deletingLastPathComponent()
                let hostFree = Int64((try? host.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity ?? 0)
                avail = min(avail, hostFree)
            }
            if avail < need { throw CleanerError.notEnoughSpace(needed: need, available: avail) }
        }

        // Exclusive mkdir: two runs can never share a batch folder.
        var id = Self.batchId(for: now)
        var n = 2
        while mkdir(r.appendingPathComponent(id).path, 0o755) != 0 {
            guard errno == EEXIST, n < 1000 else { throw CleanerError.invalidState(tr("не удалось создать папку партии \(id)", "could not create the batch folder \(id)")) }
            id = Self.batchId(for: now) + "-\(n)"
            n += 1
        }
        let batchDir = r.appendingPathComponent(id)
        try fm.createDirectory(at: batchDir.appendingPathComponent("items"), withIntermediateDirectories: true)
        var manifest = Manifest(
            batchId: id, createdAt: now,
            purgeAfter: now.addingTimeInterval(Double(config.retentionDays) * 86_400),
            sourceRoot: sourceRoot.path, items: [])
        try saveManifest(manifest, in: batchDir)
        let weakDest = Self.lacksNativeXattrs(batchDir)
        monitor?.begin(list.map { ($0.item.name, $0.item.size) })
        // One system-wide lsof (~0.1 s); reused only within a couple of seconds, so a project opened
        // meanwhile is still seen.
        var lsof: (at: Date, out: String?)?
        func openNow(_ u: URL) -> [String] {
            if lsof == nil || Date().timeIntervalSince(lsof!.at) > 2 {  // ~0.1 s: fresh for each project
                lsof = (Date(), FolderEvidence.lsofAll(timeout: 30))
            }
            guard let out = lsof?.out else { return [tr("(не удалось проверить за 30 с)", "(could not check within 30 s)")] }
            return FolderEvidence.holders(lsofOutput: out, inside: u).filter { !FolderEvidence.isBackgroundWatcher($0) }
        }

        for (idx, a) in list.enumerated() {
            if monitor?.stopRequested == true {
                log(tr("остановлено по кнопке: не начаты \(list.count - idx) объектов", "stopped with the button: \(list.count - idx) items not started"))
                for j in idx..<list.count { monitor?.finish(j, .skipped(tr("не начато — перенос остановлен", "not started — the move was stopped"))) }
                break
            }
            monitor?.start(idx)
            let src = URL(fileURLWithPath: a.item.path)
            guard Self.occupied(src) else {
                log(tr("пропущено (исчезло): \(a.item.name)", "skipped (gone): \(a.item.name)"))
                monitor?.finish(idx, .skipped(tr("исчезло после сканирования", "gone since the scan")))
                continue
            }
            let rel = "items/\(idx + 1)/\(Self.storageName(a.item.name))"
            let dest = batchDir.appendingPathComponent(rel)

            let meta = Metadata.capture(src)
            let appleDouble = Metadata.appleDoubleFiles(in: src)
            var entry = ManifestItem(
                id: idx + 1, originalPath: src.path, storedRelPath: rel, name: a.item.name,
                isDirectory: a.item.isDirectory, size: a.item.size, category: a.category,
                reasons: a.reasons + (a.aiReason.map { [tr("ИИ: \($0)", "AI: \($0)")] } ?? []), lastActivity: a.item.lastActivity,
                contentHash: nil, posixPermissions: meta.permissions, created: meta.created,
                modified: meta.modified, tags: meta.tags, xattrs: meta.xattrs,
                preexistingAppleDouble: appleDouble,
                treeModes: nil, status: .moving)
            if let modes = Metadata.treeModes(src), !modes.isEmpty {
                let rel = "modes/\(idx + 1).json"
                do {
                    try AppFiles.save(modes, to: batchDir.appendingPathComponent(rel))
                    entry.treeModesFile = rel
                } catch { entry.treeModes = modes }  // could not write it apart: keep it in the manifest
            }
            defer {
                if let e = manifest.items.last(where: { $0.id == idx + 1 }) {
                    monitor?.finish(idx, e.status == .quarantined ? .done : e.status == .failed ? .skipped(e.note ?? tr("оставлено на месте", "left in place")) : .failed(e.note ?? "\(e.status)"))
                } else { monitor?.finish(idx, .skipped(tr("оставлено на месте", "left in place"))) }
            }

            // Data inside a repository: git must track nothing there — checked now, right before moving.
            if let repo = a.item.repoRoot {
                let repoURL = URL(fileURLWithPath: repo)
                let rel = a.item.repoRel ?? ""
                var st = stat()
                let safe = !rel.isEmpty && lstat(src.path, &st) == 0 && (st.st_mode & S_IFMT) != S_IFLNK
                    && GitData.workTreeRoot(of: repoURL)?.resolvingSymlinksInPath().path == repoURL.resolvingSymlinksInPath().path
                    && GitData.tracksNothing(at: rel, in: repoURL)
                    && !QuarantineStore.occupied(src.appendingPathComponent(".git"))
                guard safe else {
                    entry.status = .failed
                    entry.note = tr("git отслеживает файлы внутри (или репозиторий изменился) — оставлено на месте", "git tracks files inside (or the repository changed) — left in place")
                    manifest.items.append(entry)
                    try saveManifest(manifest, in: batchDir)
                    log(tr("пропущено: \(a.item.displayName) — \(entry.note!)", "skipped: \(a.item.displayName) — \(entry.note!)"))
                    continue
                }
                entry.repoRoot = repo
            }
            // A whole project: nobody may be using it right now, nothing may start from it.
            if a.item.gitProject {
                _ = GitProject.git(["fsmonitor--daemon", "stop"], in: src, timeout: 10)  // best effort
                var why: String?
                let (treeCheck, toLock) = GitProject.checkTree(src)
                if case .blocked(let b) = treeCheck { why = b }
                else if let open = Optional(openNow(src)), !open.isEmpty {
                    why = tr("открыт прямо сейчас: ", "open right now: ") + open.prefix(4).joined(separator: ", ")
                } else if let refs = Optional(FolderEvidence.references(to: src)), !refs.isEmpty {
                    why = tr("на проект ссылается автозапуск или профиль оболочки: ", "a login item or shell profile points to the project: ") + refs.joined(separator: ", ")
                }
                if let why {
                    entry.status = .failed
                    entry.note = why + tr(" — оставлено на месте", " — left in place")
                    manifest.items.append(entry)
                    try saveManifest(manifest, in: batchDir)
                    log(tr("пропущено: \(a.item.name) — \(entry.note!)", "skipped: \(a.item.name) — \(entry.note!)"))
                    continue
                }
                if case .ok(let summary) = treeCheck { entry.gitSummary = summary }
                var locked: [String] = []
                var lockFailed: String?
                for w in toLock {
                    if GitProject.lockWorktree(URL(fileURLWithPath: w), reason: "в архиве AICleaner (партия \(manifest.batchId)) / in the AICleaner archive (batch \(manifest.batchId))") {
                        locked.append(w == src.standardizedFileURL.path ? "" : String(w.dropFirst(src.standardizedFileURL.path.count + 1)))
                    } else { lockFailed = w; break }
                }
                if let lockFailed {
                    for r in locked { GitProject.unlockWorktree(r.isEmpty ? src : src.appendingPathComponent(r)) }
                    entry.status = .failed
                    entry.note = tr("не удалось заблокировать git worktree \(aiPath(lockFailed)) в основном репозитории — оставлено на месте", "could not lock the worktree \(aiPath(lockFailed)) in its main repository — left in place")
                    manifest.items.append(entry)
                    try saveManifest(manifest, in: batchDir)
                    log(tr("пропущено: \(a.item.name) — \(entry.note!)", "skipped: \(a.item.name) — \(entry.note!)"))
                    continue
                }
                if !locked.isEmpty { entry.gitLockedWorktrees = locked; entry.gitWorktreeLocked = locked.contains("") ? true : nil }
            }
            let wantsLinks = !a.item.gitProject && (leaveAlias(a) || a.item.repoRoot != nil)
            if wantsLinks { entry.linksWanted = true }
            let wasIgnored = a.item.repoRoot.map { GitData.isIgnored(a.item.repoRel ?? "", in: URL(fileURLWithPath: $0)) } ?? false
            if a.item.repoRoot != nil { entry.gitIgnoredBefore = wasIgnored }

            if crossDisk && weakDest && !appleDouble.isEmpty {
                // exFAT would overwrite real "._name" files with its own sidecars, unverifiably.
                entry.status = .failed
                entry.note = tr("внутри есть файлы «._…», которые exFAT испортит — оставлено на месте", "it holds “._…” files that exFAT would damage — left in place")
                manifest.items.append(entry)
                try saveManifest(manifest, in: batchDir)
                log(tr("пропущено: \(a.item.name) — \(entry.note!)", "skipped: \(a.item.name) — \(entry.note!)"))
                continue
            }
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            entry.crossDisk = !Self.canRename(src, dest.deletingLastPathComponent())
            manifest.items.append(entry)
            try saveManifest(manifest, in: batchDir)
            let slot = manifest.items.count - 1

            do {
                try transfer(from: src, to: dest, entry: &entry) { verified in
                    manifest.items[slot] = verified
                    try saveManifest(manifest, in: batchDir)
                }
                entry.status = .quarantined
                entry.storedAt = Date()
                log(tr("в архив: \(a.item.name) (\(formatBytes(a.item.size)))", "archived: \(a.item.name) (\(formatBytes(a.item.size)))"))
            } catch {
                entry.status = .failed
                entry.note = "\(error)"
                log(tr("ошибка, оригинал на месте: \(a.item.name) — \(error)", "error, the original is in place: \(a.item.name) — \(error)"))
                for r in entry.gitLockedWorktrees ?? [] { GitProject.unlockWorktree(r.isEmpty ? src : src.appendingPathComponent(r)) }
                entry.gitLockedWorktrees = nil
                entry.gitWorktreeLocked = nil
            }
            manifest.items[slot] = entry
            try saveManifest(manifest, in: batchDir)

            if entry.status == .quarantined && (a.item.gitProject || wantsLinks) { monitor?.setStage(.links) }
            if entry.status == .quarantined && a.item.gitProject {
                let marker = ProjectStub.Marker(batchId: manifest.batchId, itemId: entry.id, originalPath: src.path,
                                                storedPath: dest.path, archivedAt: entry.storedAt ?? now, machine: Cleaner.machineName)
                do {
                    try ProjectStub.write(marker, name: a.item.name, git: entry.gitSummary,
                                          purgeAfter: purgeDate(entry, in: manifest, dir: batchDir), image: config.containerImage)
                    entry.projectStub = src.path
                    log(tr("  на месте оставлена заглушка с README/AGENTS.md/CLAUDE.md: \(a.item.name)", "  a stub with README/AGENTS.md/CLAUDE.md was left in place: \(a.item.name)"))
                } catch {
                    entry.note = ([entry.note].compactMap { $0 } + [tr("заглушку оставить не удалось: \(error)", "could not leave a stub: \(error)")]).joined(separator: "; ")
                }
                manifest.items[slot] = entry
                try saveManifest(manifest, in: batchDir)
            }
            // The alias is created only after `.quarantined` is durable, so crash recovery can never
            // mistake it for "the original is still there".
            if entry.status == .quarantined && wantsLinks {
                let links = leaveLinks(original: src, batchId: manifest.batchId, rel: entry.storedRelPath, stored: dest)
                entry.symlinkPath = links.symlink
                entry.aliasPath = links.alias
                hideLinksFromGit(&entry, wasIgnored: wasIgnored)
                if links.symlink != nil || links.alias != nil { log(tr("  ссылки оставлены на месте: \(a.item.name)", "  links left in place: \(a.item.name)")) }
                if !links.problems.isEmpty {
                    entry.note = ([entry.note].compactMap { $0 } + links.problems).joined(separator: "; ")
                }
                manifest.items[slot] = entry
                try saveManifest(manifest, in: batchDir)
            }
        }
        writeProjectRegistry()
        return (batchDir, manifest)
    }

    /// `archived-projects.md`: every project now in the archive, where it was, where it is, how to get it back.
    /// Rebuilt from the manifests, so it is always what the archive really holds. Best effort.
    func writeProjectRegistry() {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "d MMM yyyy"
        let fe = DateFormatter()
        fe.locale = Locale(identifier: "en_US_POSIX")
        fe.dateFormat = "d MMM yyyy"
        var rows: [String] = []
        for (dir, m) in (try? batches()) ?? [] {
            for e in m.items where e.status == .quarantined && e.projectStub != nil {
                rows.append("""
                ## \(e.name)
                - Было: `\(e.originalPath)` (там заглушка)
                - В архиве: `\(dir.appendingPathComponent(e.storedRelPath).path)`
                - Перенесён \(f.string(from: e.storedAt ?? m.createdAt)); git: \(e.gitSummary ?? "—")
                - Вернуть: `\(ProjectStub.restoreCommand(batchId: m.batchId, itemId: e.id))`

                - Was: `\(e.originalPath)` (a stub is there now)
                - In the archive: `\(dir.appendingPathComponent(e.storedRelPath).path)`
                - Moved \(fe.string(from: e.storedAt ?? m.createdAt)); git: \(e.gitSummary ?? "—")
                - Restore: `\(ProjectStub.restoreCommand(batchId: m.batchId, itemId: e.id))`
                """)
            }
        }
        let body = """
        # Проекты в архиве AICleaner (\(Cleaner.machineName))

        Если проект не найден на своём месте — он, скорее всего, здесь. На прежнем месте лежит заглушка
        с README/AGENTS.md/CLAUDE.md. Возвращать — только по просьбе владельца, командой «Вернуть».
        Архив: `\(config.containerImage ?? config.quarantineRoot)`

        # Projects in the AICleaner archive (\(Cleaner.machineName))

        If a project is not where it used to be, it is most likely here. A stub with README/AGENTS.md/CLAUDE.md
        sits at the old place. Restore only when the owner asks, with the "Restore" command.
        Archive: `\(config.containerImage ?? config.quarantineRoot)`

        """ + (rows.isEmpty ? "Сейчас в архиве нет проектов.\nThere are no projects in the archive now.\n" : rows.joined(separator: "\n\n") + "\n")
        try? FileManager.default.createDirectory(at: AppFiles.supportDir, withIntermediateDirectories: true)
        try? Data(body.utf8).write(to: ProjectStub.registryURL, options: .atomic)
    }

    /// Same disk: atomic rename. Different disk: copy → hash both → checkpoint `.verified` → delete source.
    /// On any failure before the checkpoint, the partial copy is removed and the source is untouched.
    func transfer(from src: URL, to dest: URL, entry: inout ManifestItem,
                  checkpoint: (ManifestItem) throws -> Void) throws {
        var e = entry
        defer { entry = e }
        try autoreleasepool { try transferBody(from: src, to: dest, entry: &e, checkpoint: checkpoint) }
    }

    private func transferBody(from src: URL, to dest: URL, entry: inout ManifestItem,
                              checkpoint: (ManifestItem) throws -> Void) throws {
        if Self.canRename(src, dest.deletingLastPathComponent()) {
            try fm.moveItem(at: src, to: dest)
            return
        }
        monitor?.setStage(.copy)
        do {
            let left = try ParallelCopy.copy(src, to: dest, monitor: monitor)
            if !left.isEmpty { log(tr("  не копировались (сокеты и каналы, данных в них нет): \(left.prefix(5).joined(separator: ", "))\(left.count > 5 ? " и ещё \(left.count - 5)" : "")", "  not copied (sockets and pipes, they hold no data): \(left.prefix(5).joined(separator: ", "))\(left.count > 5 ? " and \(left.count - 5) more" : "")")) }
            monitor?.setStage(.flush)
            Durable.flushTree(dest)  // on the medium before we trust it
            monitor?.setStage(.verify)
            // The copy (archive disk) and the original (Mac) are read at the same time; the original
            // is read only after the copy is complete, so edits made meanwhile are caught.
            let w = AdaptiveGate.maxWorkers(for: dest) > 6 ? 6 : 3
            var copied: Swift.Result<String, Error> = .failure(CleanerError.invalidState(tr("сверка не выполнена", "verification did not run")))
            var original = copied
            let mon = monitor
            DispatchQueue.concurrentPerform(iterations: 2) { k in
                let r = Swift.Result { try Hashing.treeHash(k == 0 ? dest : src, monitor: mon,
                                                           task: k == 0 ? tr("сверка копии", "verifying the copy") : tr("сверка оригинала", "verifying the original"), workers: w) }
                if k == 0 { copied = r } else { original = r }
            }
            guard try copied.get() == original.get() else { throw CleanerError.verificationFailed(src.path) }
            entry.contentHash = try original.get()
            entry.status = .verified
            try checkpoint(entry)  // if this cannot be saved, the source is not deleted
        } catch {
            try? fm.removeItem(at: dest)
            entry.status = .moving
            throw error
        }
        monitor?.setStage(.remove)
        do {
            try fm.removeItem(at: src)
        } catch {
            // The verified copy is complete; keep it and report the leftover original.
            entry.note = tr("копия проверена, но оригинал удалён не полностью: \(error)", "the copy is verified, but the original was not fully deleted: \(error)")
        }
    }

    /// Resolves entries left unfinished by a crash, power loss or unplugged disk.
    /// A verified copy is never deleted; an unverified one only while the original is still there.
    @discardableResult
    public func recover() throws -> [String] { try withLock { try recoverLocked() } }

    func recoverLocked() throws -> [String] {
        var notes: [String] = []
        for (dir, var m) in try batches() {
            var changed = false
            for i in m.items.indices where m.items[i].status == .moving || m.items[i].status == .verified {
                var e = m.items[i]
                let src = URL(fileURLWithPath: e.originalPath)
                let dest = dir.appendingPathComponent(e.storedRelPath)
                let srcThere = Self.occupied(src)
                let destThere = Self.occupied(dest)
                if e.status == .verified {
                    if destThere, let h = e.contentHash, (try? Hashing.treeHash(dest)) == h {
                        e.status = .quarantined
                        e.note = srcThere
                            ? tr("копия проверена; на старом месте остался объект с тем же именем — проверьте его сами", "the copy is verified; an item with the same name is still at the old place — check it yourself")
                            : tr("перенос завершён до сбоя", "the move finished before the failure")
                    } else {
                        e.status = .failed
                        e.note = destThere ? tr("копия не совпадает с записанной суммой — ничего не удалено, проверьте вручную", "the copy does not match the recorded checksum — nothing was deleted, check by hand")
                                           : tr("после сбоя копия не найдена", "the copy was not found after the failure")
                    }
                } else if srcThere && destThere {
                    if e.crossDisk == true {
                        // Cross-disk: the source is deleted only after `.verified` is saved, so this copy
                        // is unverified and the original is intact.
                        try? fm.removeItem(at: dest)
                        e.status = .failed
                        e.note = tr("перенос прерван, оригинал на месте", "the move was interrupted, the original is in place")
                    } else if e.crossDisk == false {
                        // Same disk: rename is atomic, so `dest` IS the original; something new appeared at the old path.
                        e.status = .quarantined
                        e.note = tr("перенос завершён; на старом месте появился новый объект с тем же именем", "the move finished; a new item with the same name appeared at the old place")
                    } else {
                        e.status = .failed
                        e.note = tr("перенос прерван, есть и оригинал, и копия — ничего не удалено, проверьте вручную", "the move was interrupted, both the original and the copy exist — nothing was deleted, check by hand")
                    }
                } else if srcThere {
                    e.status = .failed
                    e.note = tr("перенос прерван, оригинал на месте", "the move was interrupted, the original is in place")
                } else if destThere {
                    e.status = .quarantined  // same-disk rename completed (or original removed by someone else)
                    e.note = e.crossDisk == true
                        ? tr("оригинала нет, копия не была проверена — при возврате проверьте её", "the original is gone and the copy was not verified — check it when you restore")
                        : tr("перенос завершён до сбоя", "the move finished before the failure")
                } else {
                    e.status = .failed
                    e.note = tr("после сбоя не найден ни оригинал, ни копия", "neither the original nor the copy was found after the failure")
                }
                m.items[i] = e
                notes.append("\(m.batchId)#\(e.id): \(e.note!)")
                changed = true
            }
            if changed { try saveManifest(m, in: dir) }
        }
        return notes
    }

    // MARK: restore

    public func restore(batchId: String, itemIds: [Int]? = nil, feedback: inout Feedback) throws -> [ManifestItem] {
        var fb = feedback
        let done = try withLock { try restoreLocked(batchId: batchId, itemIds: itemIds, feedback: &fb) }
        feedback = fb
        return done
    }

    func restoreLocked(batchId: String, itemIds: [Int]?, feedback: inout Feedback) throws -> [ManifestItem] {
        try prepareRoot(create: false)
        _ = try recoverLocked()
        guard let (dir, found) = try batches().first(where: { $0.manifest.batchId == batchId }) else {
            throw CleanerError.notFound(tr("партия \(batchId)", "batch \(batchId)"))
        }
        var m = found
        if let ids = itemIds {
            let known = Set(m.items.map(\.id))
            let unknown = ids.filter { !known.contains($0) }
            if !unknown.isEmpty { throw CleanerError.notFound(tr("номера \(unknown) в партии \(batchId)", "numbers \(unknown) in batch \(batchId)")) }
        }
        var done: [ManifestItem] = []
        for i in m.items.indices where m.items[i].status == .quarantined && (itemIds?.contains(m.items[i].id) ?? true) {
            var e = m.items[i]
            let stored = dir.appendingPathComponent(e.storedRelPath)
            guard Self.occupied(stored) else {
                e.note = tr("файл пропал из архива", "the file is missing from the archive")
                log(tr("не найден в архиве: \(e.name)", "not found in the archive: \(e.name)"))
                m.items[i] = e
                continue
            }
            let original = URL(fileURLWithPath: e.originalPath)
            try Self.assertMounted(original)
            try fm.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: true)
            let target: URL
            // Our own link at the original path (symlink, or a legacy alias) is replaced by the real
            // item — never anything else.
            let ourSymlink = isOurSymlink(original, batchId: m.batchId, rel: e.storedRelPath, stored: stored)
            let symlinkDest = ourSymlink ? try? fm.destinationOfSymbolicLink(atPath: original.path) : nil
            let ourAlias = !ourSymlink && Self.isOurAlias(original, pointingTo: stored)
            // a project's stub steps aside (and comes back if the restore fails)
            let ourStub = !ourSymlink && !ourAlias && e.projectStub != nil
                && ProjectStub.isOurs(original, batchId: m.batchId, itemId: e.id)
            let stubAside = original.deletingLastPathComponent().appendingPathComponent(".aiclean-stub-\(UUID().uuidString)")
            func dropAlias() throws {
                if ourStub && Self.occupied(original) { try fm.moveItem(at: original, to: stubAside); return }
                if (ourSymlink || ourAlias) && Self.occupied(original) { try fm.removeItem(at: original) }
            }
            func putAliasBack() {
                if ourStub, Self.occupied(stubAside), !Self.occupied(original) { try? fm.moveItem(at: stubAside, to: original); return }
                guard !Self.occupied(original) else { return }
                if let symlinkDest { try? fm.createSymbolicLink(atPath: original.path, withDestinationPath: symlinkDest) }
                else if ourAlias { try? Self.writeAlias(at: original, to: stored) }
            }
            // Items opened through the links may have been edited on purpose: verify the copy against
            // the stored item as it is now, not against the hash taken when it was quarantined.
            // Checked before the move: afterwards the alias no longer resolves to the stored path.
            let siblingAliasIsOurs = e.aliasPath.map { $0 != original.path && Self.isOurAlias(URL(fileURLWithPath: $0), pointingTo: stored) } ?? false
            let offloaded = ourSymlink || ourAlias || e.aliasPath != nil || e.symlinkPath != nil

            if Self.canRename(stored, original.deletingLastPathComponent()) {
                try dropAlias()
                do {
                    target = try placeWithoutOverwrite(original) { candidate in try fm.moveItem(at: stored, to: candidate) }
                } catch {
                    putAliasBack()
                    throw error
                }
            } else {
                // Copy next to the destination under a temporary name, verify, then rename into a free name.
                let tmp = original.deletingLastPathComponent().appendingPathComponent(".aiclean-restore-\(UUID().uuidString)")
                do {
                    try ParallelCopy.copy(stored, to: tmp, monitor: monitor)
                    let back = try Hashing.treeHash(tmp, workers: 4)
                    let expected = try (offloaded ? nil : e.contentHash) ?? Hashing.treeHash(stored)
                    guard back == expected else { throw CleanerError.verificationFailed(stored.path) }
                    Metadata.removeAppleDoubleArtefacts(in: tmp, keep: Set(e.preexistingAppleDouble))
                    Durable.flushTree(tmp)
                    try dropAlias()
                    target = try placeWithoutOverwrite(original) { candidate in
                        guard renamex_np(tmp.path, candidate.path, UInt32(RENAME_EXCL)) == 0 else {
                            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                        }
                    }
                } catch {
                    try? fm.removeItem(at: tmp)  // only ever our own temporary copy
                    putAliasBack()
                    throw error
                }
                try fm.removeItem(at: stored)
                try? fm.removeItem(at: stored.deletingLastPathComponent())  // items/<id>/ incl. ._ sidecar
            }
            if let locked = e.gitLockedWorktrees {
                for r in locked { GitProject.unlockWorktree(r.isEmpty ? target : target.appendingPathComponent(r)) }
            } else if e.gitWorktreeLocked == true { GitProject.unlockWorktree(target) }
            if ourStub, Self.occupied(stubAside) {
                // only ever our own stub files
                if let marker = ProjectStub.marker(at: stubAside), marker.batchId == m.batchId, marker.itemId == e.id {
                    try? fm.removeItem(at: stubAside)
                }
            }
            if e.projectStub != nil && target.path != original.path {
                log(tr("на прежнем месте оказались чужие файлы — проект возвращён рядом: \(target.path)", "other files took the old place — the project was restored next to it: \(target.path)"))
            }
            // Offloaded items may have been edited through the link: keep those edit dates.
            var withModes = e
            var modesLost = false
            if withModes.treeModes == nil, e.treeModesFile != nil {
                if let u = Self.modesURL(dir, e.treeModesFile), let modes = AppFiles.load([String: Int].self, from: u) {
                    withModes.treeModes = modes
                } else { modesLost = true }
            }
            Metadata.apply(withModes, to: target, keepDates: offloaded)
            if modesLost {
                log(tr("права доступа внутри «\(e.name)» не восстановлены: нет файла \(e.treeModesFile ?? "")", "permissions inside “\(e.name)” were not restored: the file \(e.treeModesFile ?? "") is missing"))
                e.note = ([e.note].compactMap { $0 } + [tr("права доступа внутри папки не восстановлены", "permissions inside the folder were not restored")]).joined(separator: "; ")
            } else if let u = Self.modesURL(dir, e.treeModesFile) { try? fm.removeItem(at: u) }
            // The Finder alias next to it is no longer needed (only if it is still ours).
            if siblingAliasIsOurs, let a = e.aliasPath { try? fm.removeItem(atPath: a) }
            releaseExcludes(e, batchId: m.batchId)
            e.status = .restored
            e.restoredTo = target.path
            m.items[i] = e
            try saveManifest(m, in: dir)
            feedback.recordRestore(name: e.name, category: e.category)
            log(tr("возвращено: \(target.path)", "restored: \(target.path)"))
            done.append(e)
        }
        try saveManifest(m, in: dir)
        if done.contains(where: { $0.projectStub != nil }) { writeProjectRegistry() }
        return done
    }

    /// Tries the original name, then "name (восстановлено N)"; `place` must fail rather than overwrite.
    func placeWithoutOverwrite(_ url: URL, _ place: (URL) throws -> Void) throws -> URL {
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        for n in 0..<1000 {
            let name = n == 0 ? url.lastPathComponent
                : "\(stem) (\(tr("восстановлено", "restored"))\(n > 1 ? " \(n)" : ""))" + (ext.isEmpty ? "" : ".\(ext)")
            let candidate = url.deletingLastPathComponent().appendingPathComponent(name)
            if Self.occupied(candidate) { continue }
            do {
                try place(candidate)
                return candidate
            } catch {
                if Self.occupied(candidate) { continue }  // someone took the name meanwhile
                throw error
            }
        }
        throw CleanerError.invalidState(tr("не нашлось свободного имени для \(url.path)", "no free name found for \(url.path)"))
    }

    // MARK: purge & search

    /// Items whose batch passed its quarantine period (after resolving interrupted transfers).
    public func duePurge(now: Date = Date()) throws -> [(batchId: String, item: ManifestItem)] {
        try withLock {
            try prepareRoot(create: false)
            _ = try recoverLocked()
            var due: [(batchId: String, item: ManifestItem)] = []
            for (dir, var m) in try batches() where m.purgeAfter <= now {
                var changed = false
                for i in m.items.indices where m.items[i].status == .quarantined {
                    let when = purgeDate(m.items[i], in: m, dir: dir)
                    if m.items[i].aliasPath != nil || m.items[i].symlinkPath != nil {
                        let since = m.items[i].storedAt ?? m.createdAt
                        let used = when > m.purgeAfter
                            && when.addingTimeInterval(-Double(config.offloadIdleDays) * 86_400) > since.addingTimeInterval(60)
                        if used && m.items[i].usedInQuarantine != true {
                            m.items[i].usedInQuarantine = true
                            changed = true
                        }
                        if used {
                            let f = DateFormatter()
                            f.locale = Locale(identifier: tr("ru_RU", "en_US"))
                            f.dateFormat = "d MMMM yyyy"
                            let note = tr("открывался из архива — удалится не раньше \(f.string(from: when)), если не понадобится", "opened from the archive — will be deleted no earlier than \(f.string(from: when)) if not needed")
                            if m.items[i].note != note { m.items[i].note = note; changed = true }
                        }
                    }
                    if when <= now { due.append((m.batchId, m.items[i])) }
                }
                if changed { try saveManifest(m, in: dir) }
            }
            return due
        }
    }

    /// Permanently deletes exactly the given items, re-checking each is still quarantined and expired.
    public func purge(_ chosen: [(batchId: String, item: ManifestItem)], now: Date = Date()) throws -> [(batchId: String, item: ManifestItem)] {
        try withLock {
            var gone: [(String, ManifestItem)] = []
            let wanted = Dictionary(grouping: chosen, by: { $0.batchId }).mapValues { Set($0.map { $0.item.id }) }
            for (dir, var m) in try batches() where m.purgeAfter <= now {
                guard let ids = wanted[m.batchId] else { continue }
                for i in m.items.indices where m.items[i].status == .quarantined && ids.contains(m.items[i].id) {
                    let stored = dir.appendingPathComponent(m.items[i].storedRelPath)
                    if purgeDate(m.items[i], in: m, dir: dir) > now { continue }  // re-check at delete time: used meanwhile?
                    // Our links go together with the item; anything else at those paths is left alone.
                    let e = m.items[i]
                    let removeSymlink = e.symlinkPath.map { isOurSymlink(URL(fileURLWithPath: $0), batchId: m.batchId, rel: e.storedRelPath, stored: stored) } ?? false
                    let removeAlias = e.aliasPath.map { Self.isOurAlias(URL(fileURLWithPath: $0), pointingTo: stored) } ?? false
                    let itemDir = stored.deletingLastPathComponent()
                    guard itemDir.deletingLastPathComponent().lastPathComponent == "items",
                          itemDir.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL
                    else { throw CleanerError.invalidState(tr("подозрительный путь в манифесте: \(itemDir.path)", "suspicious path in the manifest: \(itemDir.path)")) }
                    try fm.removeItem(at: itemDir)
                    if let u = Self.modesURL(dir, e.treeModesFile) { try? fm.removeItem(at: u) }
                    if removeSymlink, let s = e.symlinkPath { try? fm.removeItem(atPath: s) }
                    if removeAlias, let a = e.aliasPath { try? fm.removeItem(atPath: a) }
                    if let stub = e.projectStub, ProjectStub.isOurs(URL(fileURLWithPath: stub), batchId: m.batchId, itemId: e.id) {
                        ProjectStub.markPurged(URL(fileURLWithPath: stub), name: e.name, on: now)
                    }
                    releaseExcludes(e, batchId: m.batchId)
                    m.items[i].status = .purged
                    try saveManifest(m, in: dir)
                    log(tr("удалено навсегда: \(m.items[i].name)", "deleted permanently: \(m.items[i].name)"))
                    gone.append((m.batchId, m.items[i]))
                }
            }
            if gone.contains(where: { $0.1.projectStub != nil }) { writeProjectRegistry() }
            return gone
        }
    }

    /// Convenience: dry run (apply=false) lists what is due; apply=true deletes exactly that list.
    public func purge(now: Date = Date(), apply: Bool) throws -> [(batchId: String, item: ManifestItem)] {
        let due = try duePurge(now: now)
        return apply ? try purge(due, now: now) : due
    }

    /// Cloud archives: once an item is uploaded, drop its local copy so the Mac really gets the space
    /// back (the provider keeps it online; opening or restoring downloads it again). Best effort.
    @discardableResult
    public func evictUploadedCloudItems() -> Int {
        guard Self.isCloud(root), let list = try? batches() else { return 0 }
        var n = 0
        for (dir, m) in list {
            for e in m.items where e.status == .quarantined {
                let u = dir.appendingPathComponent(e.storedRelPath)
                guard let v = try? u.resourceValues(forKeys: [.ubiquitousItemIsUploadedKey, .ubiquitousItemDownloadingStatusKey]),
                      v.ubiquitousItemIsUploaded == true, v.ubiquitousItemDownloadingStatus == .current else { continue }
                if (try? fm.evictUbiquitousItem(at: u)) != nil { n += 1 }
            }
        }
        return n
    }

    public func search(_ query: String) throws -> [(batchId: String, item: ManifestItem)] {
        let q = query.lowercased()
        return try batches().flatMap { b in
            b.manifest.items.filter { $0.status == .quarantined && ($0.name.lowercased().contains(q) || $0.originalPath.lowercased().contains(q)) }
                .map { (b.manifest.batchId, $0) }
        }
    }
}

// MARK: - Metadata that exFAT cannot keep

enum Metadata {
    struct Captured {
        var permissions: Int?
        var created: Date?
        var modified: Date?
        var tags: [String] = []
        var xattrs: [SavedXattr] = []
    }

    static func capture(_ url: URL) -> Captured {
        var c = Captured()
        if let a = try? FileManager.default.attributesOfItem(atPath: url.path) {
            c.permissions = (a[.posixPermissions] as? NSNumber)?.intValue
            c.created = a[.creationDate] as? Date
            c.modified = a[.modificationDate] as? Date
        }
        c.tags = (try? url.resourceValues(forKeys: [.tagNamesKey]))?.tagNames ?? []
        c.xattrs = readXattrs(url.path)
        return c
    }

    static func readXattrs(_ path: String) -> [SavedXattr] {
        let size = listxattr(path, nil, 0, XATTR_NOFOLLOW)
        guard size > 0 else { return [] }
        var buf = [CChar](repeating: 0, count: size)
        guard listxattr(path, &buf, size, XATTR_NOFOLLOW) == size else { return [] }
        let names = buf.split(separator: 0).map { String(cString: Array($0) + [0]) }
        return names.compactMap { name in
            let len = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
            guard len >= 0, len <= 1_048_576 else { return nil }
            var data = Data(count: len)
            let got = data.withUnsafeMutableBytes { getxattr(path, name, $0.baseAddress, len, 0, XATTR_NOFOLLOW) }
            guard got == len else { return nil }
            return SavedXattr(name: name, base64: data.base64EncodedString())
        }
    }

    /// Re-applies permissions, dates and extended attributes (Finder tags, "downloaded from",
    /// Gatekeeper's com.apple.quarantine) to the top-level restored item.
    static func apply(_ e: ManifestItem, to url: URL, keepDates: Bool = false) {
        for x in e.xattrs {
            guard let data = Data(base64Encoded: x.base64) else { continue }
            _ = data.withUnsafeBytes { setxattr(url.path, x.name, $0.baseAddress, data.count, 0, XATTR_NOFOLLOW) }
        }
        // deepest first, so a read-only folder does not block fixing its children
        let rootReal = url.resolvingSymlinksInPath().path
        for (rel, mode) in (e.treeModes ?? [:]).sorted(by: { $0.key.count > $1.key.count }) {
            let path = url.path + rel
            var st = stat()
            // never through a symlink: not the entry itself, not an intermediate folder
            guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) != S_IFLNK,
                  URL(fileURLWithPath: path).resolvingSymlinksInPath().path.hasPrefix(rootReal + "/")
            else { continue }
            _ = fchmodat(AT_FDCWD, path, mode_t(mode & 0o7777), AT_SYMLINK_NOFOLLOW)
        }
        var attrs: [FileAttributeKey: Any] = [:]
        if let p = e.posixPermissions { attrs[.posixPermissions] = p }
        if !keepDates {
            if let c = e.created { attrs[.creationDate] = c }
            if let m = e.modified { attrs[.modificationDate] = m }
        }
        try? FileManager.default.setAttributes(attrs, ofItemAtPath: url.path)
    }

    static func treeModes(_ url: URL) -> [String: Int]? {
        guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { return nil }
        let base = url.standardizedFileURL.path
        var out: [String: Int] = [:]
        let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil, options: [])
        while let u = e?.nextObject() as? URL {
            guard !Hashing.isNoise(u.lastPathComponent),
                  let a = try? FileManager.default.attributesOfItem(atPath: u.path),
                  a[.type] as? FileAttributeType != .typeSymbolicLink,
                  let mode = a[.posixPermissions] as? NSNumber
            else { continue }
            out[String(u.standardizedFileURL.path.dropFirst(base.count))] = mode.intValue
        }
        return out
    }

    static func appleDoubleFiles(in url: URL) -> [String] {
        guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { return [] }
        return RawFS.walk(url).filter { ($0 as NSString).lastPathComponent.hasPrefix("._") }
    }

    static func removeAppleDoubleArtefacts(in url: URL, keep: Set<String>) {
        guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { return }
        for rel in RawFS.walk(url) where (rel as NSString).lastPathComponent.hasPrefix("._") && !keep.contains(rel) {
            try? FileManager.default.removeItem(atPath: url.path + rel)
        }
    }
}
