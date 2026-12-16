import CryptoKit
import Foundation
import IOKit

/// The shared pipeline used by both the CLI and the desktop app.
public enum Cleaner {
    public struct ScanResult: Sendable {
        public var assessments: [Assessment]
        /// Set when AI advice was requested but failed; the assessments are then rules-only.
        public var aiError: String?
    }

    public static var defaultRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
    }

    /// Scan → exact duplicates → rules → optional AI refinement.
    public static func scan(root: URL, config: Config, now: Date = Date(), advisor: Advisor? = nil) async throws -> ScanResult {
        let store = QuarantineStore(config: config)
        let items = try Scanner().scan(root: root, excluding: [store.root])
        let feedback = AppFiles.load(Feedback.self, from: AppFiles.feedbackURL) ?? Feedback()
        let dups = Scorer.findDuplicates(items)
        var result = Scorer(policy: config.policy, feedback: feedback, now: now).assess(items, duplicateOf: dups)
        var aiError: String?
        if let advisor {
            let (inputs, ids) = AdvisorMerge.inputs(for: result, now: now, profiles: true)
            if !inputs.isEmpty {
                do { AdvisorMerge.apply(try await advisor.advise(inputs), to: &result, ids: ids) }
                catch { aiError = "\(error)" }
            }
        }
        return ScanResult(assessments: result, aiError: aiError)
    }

    /// Can these folders (or files) go? Each is judged on its own, wherever it lives: the same
    /// protections and rules as a scan, then the AI with a look inside folders. Read-only.
    public static func judge(paths: [URL], config: Config, now: Date = Date(), advisor: Advisor?) async throws -> ScanResult {
        let store = QuarantineStore(config: config)
        let archive = store.root.standardizedFileURL.resolvingSymlinksInPath().path
        var items: [FileItem] = []
        for u in paths {
            let p = u.standardizedFileURL.resolvingSymlinksInPath().path
            guard FileManager.default.fileExists(atPath: p) else { throw CleanerError.notFound(u.path) }
            guard var it = autoreleasepool(invoking: { Scanner().item(at: u.standardizedFileURL) }) else { throw CleanerError.notFound(u.path) }
            if p == archive || p.hasPrefix(archive + "/") || archive.hasPrefix(p + "/") {
                it = it.protected(tr("это архив программы (или папка, где он лежит)", "this is the app's archive (or the folder that holds it)"))
            } else if it.protectedReason == nil, let reason = Self.systemProtection(p) {
                it = it.protected(reason)
            } else if it.protectedReason == nil, let top = Safety.inGitWorkTree(u), top.path != u.standardizedFileURL.path {
                // inside a working tree: only what git does not track at all may go
                let base = top.standardizedFileURL.resolvingSymlinksInPath().path
                let rel = String(p.dropFirst(base.count + 1))
                if GitData.tracksNothing(at: rel, in: top) {
                    it.repoRoot = top.path
                    it.repoRel = rel
                } else {
                    it = it.protected(tr("внутри есть файлы, которые отслеживает git — код не трогаю", "it holds files tracked by git — code is left alone"))
                }
            }
            items.append(it)
        }
        var result = Scorer(policy: config.policy, feedback: AppFiles.load(Feedback.self, from: AppFiles.feedbackURL) ?? Feedback(), now: now)
            .assess(items, duplicateOf: [:])
        var aiError: String?
        if let advisor {
            let (inputs, ids) = AdvisorMerge.inputs(for: result, now: now, profiles: true)
            if !inputs.isEmpty {
                do { AdvisorMerge.apply(try await advisor.advise(inputs), to: &result, ids: ids) }
                catch { aiError = "\(error)" }
            }
        }
        return ScanResult(assessments: result, aiError: aiError)
    }

    /// Places a judged path must never come from: the system, the home folder itself and its
    /// top-level folders, app data that apps manage themselves.
    static func systemProtection(_ p: String) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.resolvingSymlinksInPath().path
        let system = ["/System", "/Library", "/Applications", "/usr", "/bin", "/sbin", "/private", "/opt", "/etc", "/var", "/cores"]
        if p == "/" || system.contains(where: { p == $0 || p.hasPrefix($0 + "/") }) { return tr("системная папка", "system folder") }
        if p == home || URL(fileURLWithPath: p).deletingLastPathComponent().path == home && !p.hasPrefix(home + "/.") && ["Desktop", "Documents", "Downloads", "Library", "Movies", "Music", "Pictures", "Public", "Applications"].contains((p as NSString).lastPathComponent) {
            return tr("домашняя папка или её стандартная папка", "home folder or one of its standard folders")
        }
        if p.hasPrefix(home + "/.") {
            return tr("скрытая папка в домашней: настройки, ключи и аккаунты программ (~/.ssh, ~/.codex…)", "hidden folder in your home: app settings, keys and accounts (~/.ssh, ~/.codex…)")
        }
        let toolMade = [home + "/Library/Caches", home + "/Library/Developer/Xcode/DerivedData"]
        if p.hasPrefix(home + "/Library/") && !toolMade.contains(where: { p == $0 || p.hasPrefix($0 + "/") }) {
            return tr("данные программ в ~/Library (кроме кэшей) — ими управляют сами программы", "app data in ~/Library (except caches) — the apps manage it themselves")
        }
        return nil
    }

    public enum StorageKind: String, Sendable {
        /// a folder on an APFS/HFS disk (internal or external)
        case plain
        /// an APFS sparse-bundle image on a disk whose format wastes space or loses macOS metadata
        /// (exFAT, FAT, NTFS, network shares)
        case image
        /// a folder synced by a cloud provider (Google Drive, Dropbox, OneDrive, iCloud Drive…)
        case cloud
    }

    /// The image name used before archives were kept per machine (one Mac per disk).
    public static let legacyImageFileName = "AICleaner Archive.sparsebundle"
    /// Every Mac keeps its own archive on a shared disk: "<имя Mac> — AICleaner Archive".
    public static let machineArchiveSuffix = " — AICleaner Archive"

    /// This Mac's name as set in System Settings → General → About ("MacBook Pro (2)"), safe as a file name.
    public static var machineName: String {
        let raw = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        let safe = raw.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return safe.isEmpty ? "Mac" : safe
    }

    /// This Mac's stable ID: the first 8 hex digits of SHA-256 of its hardware UUID (IOPlatformUUID).
    /// Survives renaming the Mac; two Macs with the same name still differ. The hardware UUID itself
    /// never reaches the shared disk. Fallback (no IOKit answer): a random ID kept in the app's folder.
    public static let machineID: String = {
        var uuid: String?
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        if svc != 0 {
            uuid = IORegistryEntryCreateCFProperty(svc, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String
            IOObjectRelease(svc)
        }
        if uuid == nil {
            let f = AppFiles.supportDir.appendingPathComponent("machine-id")
            if let saved = try? String(contentsOf: f, encoding: .utf8), !saved.isEmpty { uuid = saved }
            else {
                uuid = UUID().uuidString
                try? FileManager.default.createDirectory(at: AppFiles.supportDir, withIntermediateDirectories: true)
                try? Data(uuid!.utf8).write(to: f)
            }
        }
        return SHA256.hash(data: Data(("aicleaner-machine:" + uuid!).utf8)).prefix(4)
            .map { String(format: "%02X", $0) }.joined()
    }()

    /// "MacBook Pro (2) · 3F9A12BC — AICleaner Archive": the Mac's name first (for people), its ID (for the program).
    public static func machineArchiveName(_ machine: String = machineName, id: String = machineID) -> String {
        "\(machine) · \(id)\(machineArchiveSuffix)"
    }
    public static func imageFileName(_ machine: String = machineName, id: String = machineID) -> String {
        machineArchiveName(machine, id: id) + ".sparsebundle"
    }

    public struct ArchiveOwner: Equatable, Sendable {
        public let name: String
        public let id: String?
        /// "MacBook Pro (2) · 3F9A12BC"
        public var label: String { id.map { "\(name) · \($0)" } ?? name }
        public func isThis(id myID: String = machineID, name myName: String = machineName) -> Bool {
            id.map { $0 == myID } ?? (name == myName)  // without an ID only the name can tell
        }
    }

    /// Whose per-machine archive folder/image this is ("MacBook Pro (2) · 3F9A12BC — AICleaner Archive").
    public static func archiveOwner(_ name: String) -> ArchiveOwner? {
        let base = name.hasSuffix(".sparsebundle") ? String(name.dropLast(".sparsebundle".count)) : name
        guard base.hasSuffix(machineArchiveSuffix) else { return nil }
        let owner = String(base.dropLast(machineArchiveSuffix.count))
        guard !owner.isEmpty else { return nil }
        if let r = owner.range(of: #" · ([0-9A-F]{8})$"#, options: .regularExpression) {
            let id = String(owner[r].dropFirst(3))
            let n = String(owner[..<r.lowerBound])
            return ArchiveOwner(name: n.isEmpty ? "Mac" : n, id: id)
        }
        return ArchiveOwner(name: owner, id: nil)
    }

    /// Per-machine archives in this disk folder: file name → owner.
    public static func machineArchives(in folder: URL) -> [String: ArchiveOwner] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        var out: [String: ArchiveOwner] = [:]
        for n in names { if let o = archiveOwner(n) { out[n] = o } }
        return out
    }

    /// A disk or folder other Macs may use too: external/network disks and cloud folders.
    public static func isShared(_ folder: URL) -> Bool {
        let p = folder.standardizedFileURL.path
        return p.hasPrefix("/Volumes/") || QuarantineStore.isCloud(folder)
    }

    /// How an archive in `folder` should be stored. Works for any disk and any volume name.
    public static func recommendedStorage(for folder: URL) -> StorageKind {
        if QuarantineStore.isCloud(folder) { return .cloud }
        return QuarantineStore.lacksNativeXattrs(folder) ? .image : .plain
    }

    /// Batches already present directly in `folder` (an existing plain archive).
    public static func existingBatchCount(in folder: URL) -> Int {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return dirs.filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("manifest.json").path) }.count
    }

    public struct SetupPlan: Sendable {
        public let kind: StorageKind
        /// For plain/cloud: the archive folder itself. For images: the folder that holds the image.
        public let folder: URL
        /// for `.image`: where the image file is / will be
        public let image: URL?
        public let reusesExistingImage: Bool
        /// a plain archive already exists here; it is kept as is (a migration can follow)
        public let existingPlainBatches: Int
        /// The archive is this Mac's own folder/image on a disk other Macs may share.
        public let machineScoped: Bool
        /// The chosen folder is another Mac's archive: setup refuses it.
        public let foreignOwner: String?
        /// Name of the image's volume when it is created.
        public let volumeName: String
    }

    /// What `setup` will do for this folder — shown to the user before anything is created.
    /// On a shared disk (external, network, cloud) every Mac gets its own "<имя Mac> — AICleaner Archive";
    /// an archive that already exists in the chosen place (this Mac's from before) keeps its layout.
    public static func plan(for folder: URL, current: Config? = nil, machine: String = machineName,
                            id: String = machineID, shared: Bool? = nil) -> SetupPlan {
        let f = folder.standardizedFileURL
        var host = f
        var foreign: ArchiveOwner?
        var named = false
        if let o = archiveOwner(f.lastPathComponent) {
            host = f.deletingLastPathComponent()
            named = true
            if !o.isThis(id: id, name: machine) { foreign = o }
        }
        var kind = recommendedStorage(for: FileManager.default.fileExists(atPath: f.path) ? f : host)
        let legacyImage = host.appendingPathComponent(legacyImageFileName)
        let ourLegacyImage = !named && current?.containerImage.map {
            URL(fileURLWithPath: $0).standardizedFileURL.path == legacyImage.path } == true
        let legacyPlain = !named && existingBatchCount(in: f) > 0
        let scoped = named || ((shared ?? isShared(host)) && !legacyPlain && !(kind == .image && ourLegacyImage))
        // this Mac's archive already on the disk (perhaps under its old name) is found by ID
        let wantImage = kind == .image
        let mine = machineArchives(in: host)
            .filter { $0.value.id == id && $0.key.hasSuffix(".sparsebundle") == wantImage }
            .keys.sorted().first
        let pickedImage = named && f.pathExtension == "sparsebundle"
        let baseName = named ? (pickedImage ? f.deletingPathExtension().lastPathComponent : f.lastPathComponent)
                             : (mine.map { $0.hasSuffix(".sparsebundle") ? String($0.dropLast(".sparsebundle".count)) : $0 }
                                ?? machineArchiveName(machine, id: id))
        let archiveFolder = scoped ? host.appendingPathComponent(baseName) : f
        let existing = pickedImage ? 0 : existingBatchCount(in: archiveFolder)
        if pickedImage { kind = .image }
        if kind == .image && existing > 0 { kind = .plain }  // never orphan an archive that is already here
        let image: URL? = kind != .image ? nil
            : scoped ? host.appendingPathComponent(baseName + ".sparsebundle") : legacyImage
        return SetupPlan(kind: kind, folder: kind == .image ? host : archiveFolder, image: image,
                         reusesExistingImage: image.map { FileManager.default.fileExists(atPath: $0.path) } ?? false,
                         existingPlainBatches: existing, machineScoped: scoped,
                         foreignOwner: foreign?.label,
                         volumeName: scoped ? baseName : ArchiveImage.volumeName)
    }

    /// Points the archive at `folder` (any disk, any name): creates or reuses an image where the
    /// disk format needs it, pins the disk by UUID, saves the config.
    @discardableResult
    public static func setup(quarantine folder: URL, retentionDays: Int, keeping old: Config? = nil) throws -> Config {
        guard retentionDays >= 7 else { throw CleanerError.invalidState(tr("Срок хранения в архиве — не меньше 7 дней", "Archive retention must be at least 7 days")) }
        let p = plan(for: folder, current: old)
        if let other = p.foreignOwner {
            throw CleanerError.invalidState(tr("Это архив другого компьютера («\(other)»). У каждого Mac на общем диске свой архив — выберите сам диск или папку на нём, и программа создаст «\(machineArchiveName())».", "This is another computer's archive (“\(other)”). Each Mac on a shared disk has its own archive — choose the disk itself or a folder on it, and the app will create “\(machineArchiveName())”."))
        }
        // A superseded copy (the folder an archive was migrated out of) is a stale duplicate:
        // switching to it would orphan everything archived, restored or deleted since.
        let chosen = p.folder.resolvingSymlinksInPath().path
        let retired = Set(((old?.retiredRoots ?? []) + [old?.previousArchiveRoot].compactMap { $0 })
            .map { URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path })
        let chosenID = QuarantineStore.archiveID(at: p.folder)
        if retired.contains(chosen) || chosenID.map({ (old?.retiredArchiveIDs ?? []).contains($0) }) == true
            || QuarantineStore.isRetiredCopy(p.folder) {
            throw CleanerError.invalidState(tr("В этой папке — старая копия архива, который уже перенесён в другое место. Работайте с текущим архивом; старую копию можно удалить в Настройках после сверки.", "This folder holds an old copy of an archive that has already moved elsewhere. Use the current archive; the old copy can be deleted in Settings after verification."))
        }
        if let old, old.containerImage != nil {
            let live = Set(((try? QuarantineStore(config: old).batches()) ?? []).map(\.manifest.batchId))
            let here = Set(((try? FileManager.default.contentsOfDirectory(at: p.folder, includingPropertiesForKeys: nil)) ?? [])
                .compactMap { AppFiles.load(Manifest.self, from: $0.appendingPathComponent("manifest.json"))?.batchId })
            if !live.isDisjoint(with: here) {
                throw CleanerError.invalidState(tr("В этой папке — копия партий текущего архива (\(old.containerImage!)). Работайте с образом.", "This folder holds a copy of the current archive's batches (\(old.containerImage!)). Use the disk image."))
            }
        }
        // the place the user chose (a per-machine folder inside it is fine wherever the choice is)
        try checkCloudPlacement(p.machineScoped && p.kind != .image ? p.folder.deletingLastPathComponent() : p.folder)
        // links of the archive being left are moved onto its own anchor first (best effort)
        if let old { _ = try? QuarantineStore(config: old).upgradeLinks() }
        var config = Config(quarantineRoot: p.folder.path, retentionDays: retentionDays,
                            offloadIdleDays: old?.offloadIdleDays ?? 180, policy: old?.policy ?? Policy())
        if p.kind == .image, let image = p.image {
            if !p.reusesExistingImage { try ArchiveImage.create(at: image, volumeName: p.volumeName) }
            let mp = try ArchiveImage.mountPoint(of: image) ?? ArchiveImage.attach(image)
            config.containerImage = image.path
            config.containerSubpath = "Archive"
            config.quarantineRoot = mp.appendingPathComponent("Archive").path   // informational only
            config.volumeUUID = QuarantineStore.volumeUUID(of: mp)
            if image.path == old?.containerImage { config.previousArchiveRoot = old?.previousArchiveRoot }  // same image again
            try QuarantineStore(config: config).prepareRoot()
        } else {
            try QuarantineStore(config: config).prepareRoot()
            config.volumeUUID = QuarantineStore.volumeUUID(of: p.folder)
        }
        config.archiveID = QuarantineStore.archiveID(at: QuarantineStore(config: config).root)
        // remember what came before: its links keep working while its disk is there
        if let old {
            config.retiredRoots = old.retiredRoots
            config.retiredArchiveIDs = old.retiredArchiveIDs
            if config.previousArchiveRoot == nil, let prev = old.previousArchiveRoot, !config.retiredRoots.contains(prev) {
                config.retiredRoots.append(prev)
            }
            func same(_ a: Config, _ b: Config) -> Bool {
                if let x = a.archiveID, let y = b.archiveID { return x == y }
                return a.locationKey == b.locationKey
            }
            var others = old.otherArchives.map(\.config)
            others.append(old)
            var kept: [Config] = []
            for o in others where !same(o, config) && !kept.contains(where: { same($0, o) }) { kept.append(o) }
            config.otherArchives = kept.map(ArchiveRef.init)
        }
        try AppFiles.save(config, to: AppFiles.configURL)
        return config
    }

    /// Re-reads each chosen item right before moving it. Anything that became protected, disappeared,
    /// or was used/changed since the scan the user looked at is dropped (returned as `skipped`).
    public static func revalidate(_ chosen: [Assessment], root: URL) throws -> (fresh: [Assessment], skipped: [String]) {
        let now = try Scanner().scan(root: root)
        let byPath = Dictionary(now.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        var fresh: [Assessment] = []
        var skipped: [String] = []
        for a in chosen {
            guard let cur = byPath[a.item.path] else { skipped.append(tr("\(a.item.name): больше не найден", "\(a.item.name): no longer found")); continue }
            if let why = cur.protectedReason { skipped.append(tr("\(a.item.name): теперь защищён (\(why))", "\(a.item.name): now protected (\(why))")); continue }
            if cur.lastActivity.timeIntervalSince(a.item.lastActivity) > 1 || cur.size != a.item.size {
                skipped.append(tr("\(a.item.name): изменился или открывался после сканирования", "\(a.item.name): changed or opened after the scan"))
                continue
            }
            fresh.append(a)
        }
        return (fresh, skipped)
    }

    /// What is ticked right after a scan. Obvious junk always; with links on, also "review" items
    /// past their threshold (they leave a searchable link and are deleted only after months without
    /// use) — including the kept copy of duplicates, which stays reachable through its link.
    /// Often-opened, previously restored, apps and incompletely known items are never pre-ticked.
    public static func defaultSelection(_ list: [Assessment], withLinks: Bool) -> Set<String> {
        Set(list.filter { a in
            a.verdict == .quarantine
                || (withLinks && a.verdict == .review && a.idleDays >= a.idleThreshold && (a.aiMayPromote || a.isDuplicateKeeper && keeperOnlyBlock(a)))
        }.map { $0.item.path })
    }

    /// The keeper was held back only because it is the kept copy (no other protective signal).
    static func keeperOnlyBlock(_ a: Assessment) -> Bool {
        !a.item.activityIncomplete && (a.item.useCount ?? 0) < 10 && a.category != .app
            && !a.reasons.contains { $0.hasPrefix("похожие файлы вы уже возвращали") || $0.hasPrefix("you restored similar files") }
    }

    // MARK: cloud: free up space on the Mac

    /// Items in a cloud folder whose local copy can be dropped (they stay in the cloud).
    public static func canFreeUp(_ a: Assessment) -> Bool {
        a.item.inCloud && a.verdict != .protected && a.item.localSize > 0
    }

    public struct FreeUpResult: Sendable {
        public var done: [String] = []
        public var freed: Int64 = 0
        public var failed: [String] = []
    }

    /// Removes the downloaded copies; the provider keeps the files online and downloads them again
    /// when opened. Nothing is deleted from the cloud. Per item, failures are reported, not thrown.
    public static func freeUpCloudSpace(_ list: [Assessment]) -> FreeUpResult {
        var r = FreeUpResult()
        for a in list where canFreeUp(a) {
            let u = URL(fileURLWithPath: a.item.path)
            autoreleasepool {
                do {
                    try FileManager.default.evictUbiquitousItem(at: u)
                    r.done.append(a.item.name)
                    r.freed += a.item.localSize
                } catch {
                    r.failed.append("\(a.item.name): \(error.localizedDescription)")
                }
            }
        }
        return r
    }

    /// Cloud-synced folders on this Mac: iCloud Drive and every provider macOS lists in
    /// ~/Library/CloudStorage (Google Drive, Dropbox, OneDrive, Box…).
    public static func cloudFolders() -> [(name: String, url: URL)] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        var out: [(String, URL)] = []
        let icloud = home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
        if fm.fileExists(atPath: icloud.path) { out.append(("iCloud Drive", icloud)) }
        for m in QuarantineStore.mirrorRoots {
            out.append((m.lastPathComponent == "My Drive" ? "Google Drive (My Drive)" : m.lastPathComponent, m))
        }
        let cs = home.appendingPathComponent("Library/CloudStorage")
        for d in (try? fm.contentsOfDirectory(at: cs, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [] {
            let raw = d.lastPathComponent  // e.g. GoogleDrive-name@example.com, Dropbox, OneDrive-Personal
            let provider = raw.split(separator: "-").first.map(String.init) ?? raw
            let pretty = ["GoogleDrive": "Google Drive", "OneDrive": "OneDrive", "Dropbox": "Dropbox", "Box": "Box"][provider] ?? provider
            out.append((raw.contains("-") ? "\(pretty) (\(raw.dropFirst(provider.count + 1)))" : pretty, d))
        }
        return out
    }

    /// Cloud services that are not connected on this Mac (their desktop app puts a folder into
    /// ~/Library/CloudStorage once installed and signed in).
    public static func missingCloudProviders() -> [(name: String, install: URL)] {
        var present = Set(cloudFolders().map { $0.url.lastPathComponent.split(separator: "-").first.map(String.init) ?? "" })
        if present.contains("My Drive") || present.contains("Google Drive") { present.insert("GoogleDrive") }
        let known: [(key: String, name: String, url: String)] = [
            ("GoogleDrive", "Google Drive", "https://www.google.com/drive/download/"),
            ("Dropbox", "Dropbox", "https://www.dropbox.com/install"),
            ("OneDrive", "OneDrive", "https://apps.apple.com/app/onedrive/id823766827"),
        ]
        return known.filter { !present.contains($0.key) }.map { ($0.name, URL(string: $0.url)!) }
    }

    /// Where an archive goes inside a cloud folder. Google Drive only syncs inside "My Drive"
    /// (named per language); nil when that folder cannot be told apart — pick it by hand then.
    public static func archiveFolder(inCloud cloud: URL) -> URL? {
        guard cloud.lastPathComponent.hasPrefix("GoogleDrive") else { return cloud.appendingPathComponent("AICleaner Archive") }
        let fm = FileManager.default
        let myDrive = ["My Drive", "Мой диск", "Meine Ablage", "Mon Drive", "Mi unidad", "Il mio Drive", "Mijn Drive", "Meu Drive", "Mój dysk"]
        if let hit = myDrive.map({ cloud.appendingPathComponent($0) }).first(where: { fm.fileExists(atPath: $0.path) }) {
            return hit.appendingPathComponent("AICleaner Archive")
        }
        let notMine: Set<String> = ["Shared drives", "Общие диски", "Other computers", "Компьютеры", "Geteilte Ablagen", "Andere Computer"]
        let dirs = ((try? fm.contentsOfDirectory(at: cloud, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true && !notMine.contains($0.lastPathComponent) }
        return dirs.count == 1 ? dirs[0].appendingPathComponent("AICleaner Archive") : nil
    }

    /// Earlier archives: attach their disk image if the disk is there, keep their link anchors
    /// current and their links on their own anchor, so items still kept there keep opening.
    /// Superseded copies that are reachable get the "retired" mark. Best effort.
    public static func refreshOtherArchives(_ config: Config) {
        for ref in config.otherArchives {
            let s = QuarantineStore(config: ref.config)
            if (try? s.prepareRoot(create: false)) != nil { _ = try? s.upgradeLinks() }
        }
        for r in config.retiredRoots + [config.previousArchiveRoot].compactMap({ $0 }) {
            QuarantineStore.markRetired(URL(fileURLWithPath: r), movedTo: config.containerImage ?? config.quarantineRoot)
        }
    }

    /// Google Drive syncs only inside My Drive and inside a shared drive; anything else (its top
    /// folder, "Shared drives" itself, "Other computers") would not be uploaded.
    static func checkCloudPlacement(_ folder: URL) throws {
        guard let provider = QuarantineStore.cloudProviderRoot(of: folder),
              provider.lastPathComponent.hasPrefix("GoogleDrive") else { return }
        let rel = Array(folder.standardizedFileURL.pathComponents.dropFirst(provider.standardizedFileURL.pathComponents.count))
        let shared: Set<String> = ["Shared drives", "Общие диски", "Geteilte Ablagen", "Drive partagés", "Unidades compartidas"]
        let computers: Set<String> = ["Other computers", "Компьютеры", "Andere Computer", "Autres ordinateurs", "Otros ordenadores"]
        let ok: Bool
        if rel.isEmpty || computers.contains(rel[0]) { ok = false }
        else if shared.contains(rel[0]) { ok = rel.count >= 2 }
        else { ok = archiveFolder(inCloud: provider).map { rel[0] == $0.deletingLastPathComponent().lastPathComponent } ?? true }
        guard ok else {
            throw CleanerError.invalidState(tr("Google Drive сохраняет в облако только то, что лежит внутри «Мой диск» (или общего диска). Выберите папку там.", "Google Drive only saves to the cloud what is inside “My Drive” (or a shared drive). Choose a folder there."))
        }
    }

    public struct MachineRename: Sendable {
        public let from: URL
        public let to: URL
        public let mountedAt: URL?
    }

    /// The current archive image still has the name from before per-machine archives
    /// ("AICleaner Archive.sparsebundle"): what renaming it to "<имя Mac> — AICleaner Archive.sparsebundle" means.
    public static func machineRenamePlan(_ config: Config) throws -> MachineRename {
        guard let image = config.containerImage else {
            throw CleanerError.invalidState(tr("архив не в образе — переименовывать нечего (обычная папка остаётся где есть)", "the archive is not in a disk image — nothing to rename (a plain folder stays where it is)"))
        }
        let from = URL(fileURLWithPath: image).standardizedFileURL
        if archiveOwner(from.lastPathComponent)?.id != nil {
            throw CleanerError.invalidState(tr("образ уже назван по компьютеру: \(from.lastPathComponent)", "the disk image is already named after this computer: \(from.lastPathComponent)"))
        }
        let to = from.deletingLastPathComponent().appendingPathComponent(imageFileName())
        guard FileManager.default.fileExists(atPath: from.path) else { throw CleanerError.notFound(from.path) }
        guard !FileManager.default.fileExists(atPath: to.path) else { throw CleanerError.invalidState(tr("уже есть \(to.path)", "already exists: \(to.path)")) }
        return MachineRename(from: from, to: to, mountedAt: ArchiveImage.mountPoint(of: from))
    }

    /// Renames the image file (detached first; the volume inside, its mount point and every link to
    /// it stay the same), then attaches it again and checks it is the same archive.
    @discardableResult
    public static func renameImageForMachine(_ config: Config) throws -> Config {
        let plan = try machineRenamePlan(config)
        return try QuarantineStore(config: config).withLock {
            var id = config.archiveID
            if id == nil { id = QuarantineStore.archiveID(at: try QuarantineStore(config: config).prepareRoot(create: false)) }
            if let mp = ArchiveImage.mountPoint(of: plan.from) {
                do { try ArchiveImage.detach(mp) }
                catch { throw CleanerError.invalidState(tr("образ занят (открыт файл из архива?) — закройте программы и повторите: \(error)", "the disk image is busy (a file from the archive is open?) — quit apps and try again: \(error)")) }
            }
            try FileManager.default.moveItem(at: plan.from, to: plan.to)
            var n = config
            n.containerImage = plan.to.path
            do {
                let root = try QuarantineStore(config: n).prepareRoot(create: false)
                guard id == nil || QuarantineStore.archiveID(at: root) == id else {
                    throw CleanerError.invalidState(tr("после переименования открылся другой архив", "a different archive opened after the rename"))
                }
                try AppFiles.save(n, to: AppFiles.configURL)
                return n
            } catch {
                // put everything back as it was
                if let mp = ArchiveImage.mountPoint(of: plan.to) { try? ArchiveImage.detach(mp) }
                try? FileManager.default.moveItem(at: plan.to, to: plan.from)
                _ = try? QuarantineStore(config: config).prepareRoot(create: false)
                throw error
            }
        }
    }

    public static func loadConfig() -> Config? { AppFiles.load(Config.self, from: AppFiles.configURL) }
}
