import Foundation

/// An APFS sparse-bundle disk image that holds the archive. Living on an exFAT drive it still
/// stores small files compactly, keeps macOS permissions and attributes natively, and Finder
/// mounts it by itself when a link into it is opened.
public enum ArchiveImage {
    public static let volumeName = "AICleaner Archive"

    /// Largest sensible size for an image on this disk: the disk's own capacity (the image is
    /// sparse, so it only takes what is actually stored).
    public static func defaultMaxSize(forHostOf image: URL) -> String {
        let host = image.deletingLastPathComponent()
        let total = (try? host.resourceValues(forKeys: [.volumeTotalCapacityKey]))?.volumeTotalCapacity ?? 0
        let mb = max(128, Int(Double(total) / 1_048_576 * 0.95))  // APFS needs a minimum size
        return "\(mb)m"
    }

    /// Creates the image (grows as needed up to `maxSize`; default: the host disk's capacity).
    public static func create(at image: URL, maxSize: String? = nil, volumeName: String = volumeName) throws {
        let maxSize = maxSize ?? defaultMaxSize(forHostOf: image)
        guard !FileManager.default.fileExists(atPath: image.path) else {
            throw CleanerError.invalidState(tr("образ уже существует: \(image.path)", "disk image already exists: \(image.path)"))
        }
        try run(["create", "-type", "SPARSEBUNDLE", "-fs", "APFS", "-size", maxSize,
                 "-volname", volumeName, "-quiet", image.path])
    }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache: [String: URL] = [:]

    /// Where the image is mounted right now (nil if it is not attached). The mount point can differ
    /// between runs ("X", "X 1"…), so it is always looked up, never stored.
    public static func mountPoint(of image: URL) -> URL? {
        let key = image.standardizedFileURL.resolvingSymlinksInPath().path
        cacheLock.lock()
        let cached = cache[key]
        cacheLock.unlock()
        if let cached, isVolumeRoot(cached) { return cached }
        guard let data = try? run(["info", "-plist"]),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]] else { return nil }
        for img in images {
            guard let path = img["image-path"] as? String,
                  URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path == key,
                  let ents = img["system-entities"] as? [[String: Any]],
                  let mp = ents.compactMap({ $0["mount-point"] as? String }).first else { continue }
            let u = URL(fileURLWithPath: mp)
            cacheLock.lock(); cache[key] = u; cacheLock.unlock()
            return u
        }
        cacheLock.lock(); cache[key] = nil; cacheLock.unlock()
        return nil
    }

    static func isVolumeRoot(_ u: URL) -> Bool {
        guard let v = try? u.resourceValues(forKeys: [.volumeURLKey]).volume else { return false }
        return v.standardizedFileURL.path == u.standardizedFileURL.path
    }

    /// Whole-disk devices of this image that are attached but have no mounted volume. That is what is
    /// left when the disk holding the image was pulled out while the image was attached: macOS keeps
    /// the devices, a new attach finds nothing to mount ("no mountable file systems"), and the archive
    /// looks missing although its disk is back.
    static func staleAttachments(of image: URL) -> [String] {
        let key = image.standardizedFileURL.resolvingSymlinksInPath().path
        guard let data = try? run(["info", "-plist"]),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]] else { return [] }
        var out: [String] = []
        for img in images {
            guard let path = img["image-path"] as? String,
                  URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path == key,
                  let ents = img["system-entities"] as? [[String: Any]] else { continue }
            if ents.contains(where: { $0["mount-point"] != nil }) { continue }
            // the image's own device comes first; whole disks (no "sN" suffix) only, image device first
            let devs = ents.compactMap { $0["dev-entry"] as? String }
                .filter { $0.range(of: #"^/dev/disk[0-9]+$"#, options: .regularExpression) != nil }
            out += devs
        }
        return out
    }

    /// Attaches the image (no-op if already attached) and returns its mount point. A stale attachment
    /// (see `staleAttachments`) is detached first — nothing of it is mounted, so nothing can be open.
    @discardableResult
    public static func attach(_ image: URL) throws -> URL {
        if let mp = mountPoint(of: image) { return mp }
        for dev in staleAttachments(of: image) {
            if (try? run(["detach", dev])) != nil { break }           // the image device takes the rest along
            if (try? run(["detach", "-force", dev])) != nil { break }
        }
        let out: Data
        do { out = try run(["attach", "-plist", image.path]) }
        catch {
            // attached meanwhile by someone else, or stale again: one more clean try
            if let mp = mountPoint(of: image) { return mp }
            for dev in staleAttachments(of: image) { _ = try? run(["detach", "-force", dev]) }
            out = try run(["attach", "-plist", image.path])
        }
        guard let plist = try PropertyListSerialization.propertyList(from: out, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]],
              let mp = entities.compactMap({ $0["mount-point"] as? String }).first
        else { throw CleanerError.invalidState(tr("образ подключён, но точка монтирования не найдена", "disk image is attached, but its mount point was not found")) }
        let u = URL(fileURLWithPath: mp)
        cacheLock.lock(); cache[image.standardizedFileURL.resolvingSymlinksInPath().path] = u; cacheLock.unlock()
        return u
    }

    public static func detach(_ mountPoint: URL) throws {
        try run(["detach", "-quiet", mountPoint.path])
        cacheLock.lock(); cache = cache.filter { $0.value.path != mountPoint.path }; cacheLock.unlock()
    }

    @discardableResult
    static func run(_ args: [String]) throws -> Data {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        p.arguments = args
        let pipe = Pipe(), err = Pipe()
        p.standardOutput = pipe
        p.standardError = err
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let e = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw CleanerError.invalidState("hdiutil \(args.first ?? ""): \(String(data: e, encoding: .utf8) ?? "")")
        }
        return data
    }
}

/// Moves an existing archive into a new location (typically the APFS image) without ever having
/// fewer than one verified copy:
///   1. every item is copied and its content hash compared with the old copy;
///   2. only when all items match are links repointed (atomic replace, checked) and the config switched;
///   3. the old copies are left in place; `removeOld` deletes them later, after re-verifying.
public enum ArchiveMigration {
    public struct Report: Sendable {
        public var batches = 0
        public var items = 0
        public var bytes: Int64 = 0
        public var copied = 0
        public var alreadyThere = 0
        public var linksRepointed = 0
        public var linksSkipped: [String] = []
        public var problems: [String] = []
    }

    public static func migrate(from old: QuarantineStore, to new: QuarantineStore, newConfig: Config,
                               log: (String) -> Void = { _ in }) throws -> Report {
        try old.withLock {
            try old.prepareRoot(create: false)
            let newRoot = try new.prepareRoot()
            _ = try old.recoverLocked()
            let fm = FileManager.default
            var report = Report()
            let batches = try old.batches()

            // 1. copy + verify every stored copy — whatever its status: a `.failed` item that recovery
            //    kept for a manual look may be the only copy left.
            var plan: [(oldDir: URL, newDir: URL, manifest: Manifest)] = []
            for (oldDir, m) in batches {
                let newDir = newRoot.appendingPathComponent(m.batchId)
                try fm.createDirectory(at: newDir.appendingPathComponent("items"), withIntermediateDirectories: true)
                for e in m.items {
                    try autoreleasepool {
                        let src = oldDir.appendingPathComponent(e.storedRelPath)
                        let dst = newDir.appendingPathComponent(e.storedRelPath)
                        guard QuarantineStore.occupied(src) else {
                            if e.status == .quarantined {
                                report.problems.append(tr("\(m.batchId)#\(e.id) \(e.name): нет копии в старом архиве", "\(m.batchId)#\(e.id) \(e.name): no copy in the old archive"))
                            }
                            return
                        }
                        let want = try Hashing.treeHash(src)
                        if QuarantineStore.occupied(dst), (try? Hashing.treeHash(dst)) == want {
                            report.alreadyThere += 1  // resumed run
                        } else {
                            if QuarantineStore.occupied(dst) { try fm.removeItem(at: dst) }  // partial copy from an earlier attempt
                            try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                            try fm.copyItem(at: src, to: dst)
                            Metadata.removeAppleDoubleArtefacts(in: dst, keep: Set(e.preexistingAppleDouble))
                            Durable.flushTree(dst)
                            guard try Hashing.treeHash(dst) == want else {
                                report.problems.append(tr("\(m.batchId)#\(e.id) \(e.name): копия не совпала", "\(m.batchId)#\(e.id) \(e.name): copy does not match"))
                                try? fm.removeItem(at: dst)
                                return
                            }
                            report.copied += 1
                        }
                        // APFS can hold what exFAT could not: permissions of the whole tree, xattrs.
                        var withModes = e
                        if e.treeModesFile != nil {
                            guard let from = QuarantineStore.modesURL(oldDir, e.treeModesFile),
                                  let to = QuarantineStore.modesURL(newDir, e.treeModesFile),
                                  let modes = AppFiles.load([String: Int].self, from: from) else {
                                report.problems.append(tr("\(m.batchId)#\(e.id) \(e.name): нет файла с правами доступа \(e.treeModesFile ?? "")", "\(m.batchId)#\(e.id) \(e.name): permissions file missing \(e.treeModesFile ?? "")"))
                                return
                            }
                            try AppFiles.save(modes, to: to)
                            withModes.treeModes = modes
                        }
                        Metadata.apply(withModes, to: dst, keepDates: true)
                        if e.status == .quarantined {
                            report.items += 1
                            report.bytes += e.size
                        }
                        log("  ✓ \(e.name)")
                    }
                }
                plan.append((oldDir, newDir, m))
                report.batches += 1
            }
            guard report.problems.isEmpty else { return report }  // nothing switched, old archive untouched

            // 2. manifests, then links (all or nothing), then the config
            for p in plan { try new.saveManifest(p.manifest, in: p.newDir) }
            var undo: [() -> Void] = []
            var linkProblems: [String] = []
            func replaceAtomically(_ at: URL, make: (URL) throws -> Void) throws {
                let tmp = at.deletingLastPathComponent().appendingPathComponent(".aiclean-link-\(UUID().uuidString)")
                do {
                    try make(tmp)
                    guard rename(tmp.path, at.path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
                } catch {
                    try? fm.removeItem(at: tmp)
                    throw error
                }
            }
            for p in plan {
                for e in p.manifest.items where e.status == .quarantined {
                    let oldStored = p.oldDir.appendingPathComponent(e.storedRelPath)
                    let newStored = p.newDir.appendingPathComponent(e.storedRelPath)
                    if let a = e.aliasPath {
                        let alias = URL(fileURLWithPath: a)
                        if QuarantineStore.isOurAlias(alias, pointingTo: newStored) {
                            report.linksRepointed += 1  // resumed run
                        } else if QuarantineStore.isOurAlias(alias, pointingTo: oldStored) {
                            do {
                                try replaceAtomically(alias) { try QuarantineStore.writeAlias(at: $0, to: newStored) }
                                guard QuarantineStore.isOurAlias(alias, pointingTo: newStored) else {
                                    throw CleanerError.invalidState(tr("новая ссылка не указывает в образ", "the new link does not point into the disk image"))
                                }
                                undo.append { try? replaceAtomically(alias) { try QuarantineStore.writeAlias(at: $0, to: oldStored) } }
                                report.linksRepointed += 1
                            } catch { linkProblems.append(tr("ссылка \(a): \(error)", "link \(a): \(error)")) }
                        } else {
                            report.linksSkipped.append(a)  // user changed or removed it: leave alone
                        }
                    }
                    if let s = e.symlinkPath {
                        let link = URL(fileURLWithPath: s)
                        let want = new.symlinkTarget(batchId: p.manifest.batchId, rel: e.storedRelPath)  // new archive's anchor
                        guard let dest = try? fm.destinationOfSymbolicLink(atPath: s) else { report.linksSkipped.append(s); continue }
                        if dest == want { report.linksRepointed += 1; continue }  // resumed run
                        guard old.isOurSymlink(link, batchId: p.manifest.batchId, rel: e.storedRelPath, stored: oldStored) else {
                            report.linksSkipped.append(s)
                            continue
                        }
                        do {
                            try replaceAtomically(link) { try fm.createSymbolicLink(atPath: $0.path, withDestinationPath: want) }
                            undo.append { try? replaceAtomically(link) { try fm.createSymbolicLink(atPath: $0.path, withDestinationPath: dest) } }
                            report.linksRepointed += 1
                        } catch { linkProblems.append(tr("ссылка \(s): \(error)", "link \(s): \(error)")) }
                    }
                }
            }
            guard linkProblems.isEmpty else {
                // Not switched: every link goes back to the old archive, which stays the working one.
                undo.reversed().forEach { $0() }
                report.problems += linkProblems
                return report
            }
            var saved = newConfig
            saved.previousArchiveRoot = old.root.path
            // the old folder is now a stale copy: never to be picked as an archive again
            if !saved.retiredRoots.contains(old.root.path) { saved.retiredRoots.append(old.root.path) }
            QuarantineStore.markRetired(old.root, movedTo: newConfig.containerImage ?? newRoot.path)
            if let id = QuarantineStore.archiveID(at: old.root), !saved.retiredArchiveIDs.contains(id) { saved.retiredArchiveIDs.append(id) }
            saved.archiveID = QuarantineStore.archiveID(at: newRoot)
            let drop: Set<String> = [old.config.locationKey, saved.locationKey]
            saved.otherArchives.removeAll { drop.contains($0.config.locationKey) }
            try AppFiles.save(saved, to: AppFiles.configURL)
            return report
        }
    }

    /// Deletes the old archive only if every stored copy in it (any status) is present and identical
    /// in the new one, nothing unknown lies in its batch folders, and no link still points into it.
    public static func removeOld(oldRoot: URL, newStore: QuarantineStore, apply: Bool,
                                 log: (String) -> Void = { _ in }) throws -> (checked: Int, freed: Int64) {
        try newStore.withLock {
            let newRoot = try newStore.prepareRoot(create: false)
            let fm = FileManager.default
            guard QuarantineStore.occupied(oldRoot) else { throw CleanerError.notFound(oldRoot.path) }
            // Never the live archive itself (whatever name the image got mounted under this time).
            let o = oldRoot.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
            let n = newRoot.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
            func identity(_ u: URL) -> (dev_t, ino_t)? { var st = stat(); return stat(u.path, &st) == 0 ? (st.st_dev, st.st_ino) : nil }
            if o == n || o.hasPrefix(n + "/") || n.hasPrefix(o + "/")
                || identity(oldRoot).map({ id in identity(newRoot).map { $0 == id } ?? false }) == true
                || (QuarantineStore.volumeUUID(of: oldRoot) != nil && QuarantineStore.volumeUUID(of: oldRoot) == QuarantineStore.volumeUUID(of: newRoot)) {
                throw CleanerError.invalidState(tr("это и есть текущий архив (или его часть) — удалять нельзя", "this is the current archive (or part of it) — it cannot be deleted"))
            }
            var checked = 0
            var freed: Int64 = 0
            var doomed: [URL] = []
            let dirs = try fm.contentsOfDirectory(at: oldRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            for dir in dirs {
                guard let m = AppFiles.load(Manifest.self, from: dir.appendingPathComponent("manifest.json")) else { continue }
                let newDir = newRoot.appendingPathComponent(m.batchId)
                guard let nm = AppFiles.load(Manifest.self, from: newDir.appendingPathComponent("manifest.json")) else {
                    throw CleanerError.invalidState(tr("в новом архиве нет партии \(m.batchId) — старую не удаляю", "batch \(m.batchId) is missing from the new archive — the old one is kept"))
                }
                // nothing in the batch folder that the manifest does not account for
                let known = Set(m.items.compactMap { $0.storedRelPath.split(separator: "/").dropFirst().first.map(String.init) })
                for sub in (try? fm.contentsOfDirectory(atPath: dir.appendingPathComponent("items").path)) ?? []
                where !sub.hasPrefix(".") && !known.contains(sub) {
                    throw CleanerError.invalidState(tr("в партии \(m.batchId) есть неизвестные данные items/\(sub) — старую не удаляю", "batch \(m.batchId) has unknown data items/\(sub) — the old one is kept"))
                }
                for e in m.items {
                    let a = dir.appendingPathComponent(e.storedRelPath)
                    guard QuarantineStore.occupied(a) else { continue }
                    guard let ne = nm.items.first(where: { $0.id == e.id && $0.storedRelPath == e.storedRelPath }) else {
                        throw CleanerError.invalidState(tr("\(m.batchId)#\(e.id) \(e.name) не найден в новом архиве", "\(m.batchId)#\(e.id) \(e.name) not found in the new archive"))
                    }
                    if ne.status != .restored && ne.status != .purged {
                        let b = newDir.appendingPathComponent(e.storedRelPath)
                        let same = try autoreleasepool { QuarantineStore.occupied(b) ? try Hashing.treeHash(a) == Hashing.treeHash(b) : false }
                        guard same else { throw CleanerError.invalidState(tr("\(e.name): копии различаются или нет в образе — старую не удаляю", "\(e.name): copies differ or it is missing from the disk image — the old one is kept")) }
                    }
                    checked += 1
                    freed += e.size
                }
                // no link of a live item may still lead into the old copy
                for ne in nm.items where ne.status == .quarantined {
                    let a = dir.appendingPathComponent(ne.storedRelPath)
                    if let p = ne.aliasPath, QuarantineStore.isOurAlias(URL(fileURLWithPath: p), pointingTo: a) {
                        throw CleanerError.invalidState(tr("ссылка \(p) ещё указывает в старый архив — старую копию не удаляю", "link \(p) still points into the old archive — the old copy is kept"))
                    }
                    if let p = ne.symlinkPath, (try? fm.destinationOfSymbolicLink(atPath: p)) != nil,
                       URL(fileURLWithPath: p).resolvingSymlinksInPath().path.hasPrefix(oldRoot.resolvingSymlinksInPath().path + "/") {
                        throw CleanerError.invalidState(tr("ссылка \(p) ещё указывает в старый архив — старую копию не удаляю", "link \(p) still points into the old archive — the old copy is kept"))
                    }
                }
                doomed.append(dir)
            }
            // delete only after every batch passed
            if apply {
                for dir in doomed {
                    try fm.removeItem(at: dir)
                    log(tr("удалена старая партия \(dir.lastPathComponent)", "deleted old batch \(dir.lastPathComponent)"))
                }
            }
            return (checked, freed)
        }
    }
}
