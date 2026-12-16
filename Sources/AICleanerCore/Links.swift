import Foundation

/// Links left in place of an archived ("offloaded") item:
///   • at the original path — a symbolic link: works in Terminal, IDEs, git and every app;
///   • right next to it — a Finder alias "<name> (архив)": found by Spotlight, and opening it
///     mounts the archive image by itself if it is not attached.
/// Symbolic links store a path, but an image may mount under another name ("X 1"), so they all go
/// through one anchor link in the app's support folder that always points at the live archive
/// root. Moving the archive (e.g. into an image) only repoints the anchor.
/// Symbolic links store a path, but an image may mount under another name ("X 1"), so they go
/// through an anchor link in the app's support folder that always points at the live root of
/// *that* archive. Each archive has its own anchor (ArchiveLinks/<id>), so choosing another
/// archive location never breaks the links of items still kept in the previous one.
import CryptoKit

extension QuarantineStore {
    /// Anchor used by the first version (one for all archives); links into it are rewritten by `upgradeLinks`.
    public static var legacyLinkAnchor: URL { AppFiles.supportDir.appendingPathComponent("ArchiveLink") }

    static let idFileName = ".aiclean-archive-id"
    /// Written into a folder an archive was moved out of: that copy must never become an archive again.
    static let retiredFileName = ".aiclean-retired"

    /// Where the folder physically is: the disk's UUID and the folder's inode. A renamed disk or
    /// another mount name keeps both; a copy of the folder gets a new inode.
    static func placeStamp(_ root: URL) -> String? {
        var st = stat()
        guard stat(root.path, &st) == 0, let vol = volumeUUID(of: root) else { return nil }
        return "\(vol):\(st.st_ino)"
    }

    /// The archive's own identity, written inside it: survives renamed disks, other mount names and
    /// paths spelled differently. A copied folder does not inherit it (the place stamp differs).
    public static func archiveID(at root: URL) -> String? {
        guard let d = try? Data(contentsOf: root.appendingPathComponent(idFileName)),
              let text = String(data: d, encoding: .utf8) else { return nil }
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let id = lines.first, !id.isEmpty, !id.contains("/") else { return nil }
        if lines.count >= 2, let here = placeStamp(root), lines[1] != here { return nil }  // a copy
        return id
    }

    /// Creates the ID (or a fresh one for a copy), and stamps older single-line ID files with the place.
    static func ensureArchiveID(in root: URL) {
        let url = root.appendingPathComponent(idFileName)
        guard let place = placeStamp(root) else { return }
        let existing = (try? String(contentsOf: url, encoding: .utf8))?.split(whereSeparator: \.isNewline).map(String.init) ?? []
        if existing.count >= 2, existing[1] == place, archiveID(at: root) != nil { return }
        let id = existing.count == 1 && !existing[0].isEmpty ? existing[0] : UUID().uuidString  // copies get a new one
        try? Durable.write(Data("\(id)\n\(place)\n".utf8), to: url)
    }

    public static func isRetiredCopy(_ folder: URL) -> Bool { occupied(folder.appendingPathComponent(retiredFileName)) }

    static func markRetired(_ folder: URL, movedTo: String) {
        guard occupied(folder), !isRetiredCopy(folder) else { return }
        try? Durable.write(Data("Этот архив перенесён в \(movedTo). Не используйте эту копию.\nThis archive has moved to \(movedTo). Do not use this copy.\n".utf8),
                           to: folder.appendingPathComponent(retiredFileName))
    }

    /// Folder holding one anchor per archive.
    public static var anchorsDir: URL { AppFiles.supportDir.appendingPathComponent("ArchiveLinks") }

    /// <support dir>/ArchiveLinks/<archive id> → this archive's current root.
    /// (Before the ID file exists, a hash of the location is used.)
    public var linkAnchor: URL {
        let id = Self.archiveID(at: root) ?? SHA256.hash(data: Data(config.locationKey.utf8))
            .prefix(8).map { String(format: "%02x", $0) }.joined()
        return Self.anchorsDir.appendingPathComponent(id)
    }

    /// Points `anchor` at `root` (only ever replaces a symlink, never a real file or folder).
    static func setAnchor(_ a: URL, to root: URL) {
        let fm = FileManager.default
        if let cur = try? fm.destinationOfSymbolicLink(atPath: a.path), cur == root.path { return }
        if occupied(a) {
            guard (try? a.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true else { return }
            try? fm.removeItem(at: a)
        }
        try? fm.createDirectory(at: a.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.createSymbolicLink(atPath: a.path, withDestinationPath: root.path)
    }

    /// What a symbolic link for this item contains: always via this archive's anchor.
    func symlinkTarget(batchId: String, rel: String) -> String {
        linkAnchor.appendingPathComponent(batchId).appendingPathComponent(rel).path
    }

    /// A symbolic link at `url` that is ours for this stored item: via our anchor, via the legacy
    /// anchor, or written/resolving straight to the stored path.
    func isOurSymlink(_ url: URL, batchId: String, rel: String, stored: URL) -> Bool {
        guard let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) else { return false }
        if dest == symlinkTarget(batchId: batchId, rel: rel) { return true }
        if dest == Self.legacyLinkAnchor.appendingPathComponent(batchId).appendingPathComponent(rel).path { return true }
        // through any archive's anchor (e.g. one this archive had before it got its ID): batch + item identify it
        let prefix = Self.anchorsDir.path + "/", suffix = "/" + batchId + "/" + rel
        if dest.hasPrefix(prefix), dest.hasSuffix(suffix),
           !dest.dropFirst(prefix.count).dropLast(suffix.count).contains("/") { return true }
        return URL(fileURLWithPath: dest).standardizedFileURL.path == stored.standardizedFileURL.path
            || URL(fileURLWithPath: dest).resolvingSymlinksInPath().path == stored.resolvingSymlinksInPath().path
    }

    /// "<name> (архив)" next to the original; numbered if taken.
    static func aliasBeside(_ original: URL) -> URL {
        let dir = original.deletingLastPathComponent()
        let name = original.lastPathComponent
        for n in 1... {
            let word = tr("архив", "archive")  // only names a new alias: the path found is stored in the manifest
            let candidate = dir.appendingPathComponent(n == 1 ? "\(name) (\(word))" : "\(name) (\(word) \(n))")
            if !occupied(candidate) { return candidate }
        }
        fatalError("unreachable")
    }

    /// Creates both links for an item that has just been archived. Returns (symlinkPath, aliasPath);
    /// either may be nil if that link could not be made (the item itself is safe either way).
    func leaveLinks(original: URL, batchId: String, rel: String, stored: URL) -> (symlink: String?, alias: String?, problems: [String]) {
        var problems: [String] = []
        var sym: String?
        var ali: String?
        if Self.occupied(original) {
            problems.append(tr("на старом месте уже что-то есть — ссылки не созданы", "something is already at the original place — links not created"))
            return (nil, nil, problems)
        }
        do {
            try fm.createSymbolicLink(atPath: original.path, withDestinationPath: symlinkTarget(batchId: batchId, rel: rel))
            sym = original.path
        } catch { problems.append(tr("символическую ссылку создать не удалось: \(error.localizedDescription)", "could not create the symbolic link: \(error.localizedDescription)")) }
        let beside = Self.aliasBeside(original)
        do {
            try Self.writeAlias(at: beside, to: stored)
            ali = beside.path
        } catch { problems.append(tr("ссылку Finder создать не удалось: \(error.localizedDescription)", "could not create the Finder alias: \(error.localizedDescription)")) }
        return (sym, ali, problems)
    }

    /// For data inside a repository: keep `git status` as it was. The alias next to it is always
    /// hidden; the symbolic link only when the folder it replaces was ignored (a "data/" rule does
    /// not match a link). Lines go to the repository's local exclude file, never to .gitignore.
    func hideLinksFromGit(_ e: inout ManifestItem, wasIgnored: Bool) {
        guard let repo = e.repoRoot else { return }
        let repoURL = URL(fileURLWithPath: repo)
        func rel(_ p: String) -> String? {
            let base = repoURL.standardizedFileURL.path + "/"
            let q = URL(fileURLWithPath: p).standardizedFileURL.path
            return q.hasPrefix(base) ? String(q.dropFirst(base.count)) : nil
        }
        // hidden by one of our lines already (e.g. written before a crash) counts as ours to record
        let ours = GitData.ourExcludeLines(in: repoURL)
        func needs(_ r: String) -> Bool { ours.contains(GitData.pattern(r)) || !GitData.isIgnored(r, in: repoURL) }
        var hide: [String] = []
        if let a = e.aliasPath, let r = rel(a), needs(r) { hide.append(r) }
        if wasIgnored, let s = e.symlinkPath, let r = rel(s), needs(r) { hide.append(r) }
        if let added = GitData.addExcludes(hide, in: repoURL), !added.lines.isEmpty {
            e.gitExcludeFile = added.file
            var l = e.gitExcludeLines ?? []
            for x in added.lines where !l.contains(x) { l.append(x) }
            e.gitExcludeLines = l
        }
    }

    /// Drops this item's exclude lines unless another archived item still relies on the same line
    /// (worktrees share one exclude file; the same path can be archived twice).
    func releaseExcludes(_ e: ManifestItem, batchId: String) {
        guard let f = e.gitExcludeFile, let lines = e.gitExcludeLines, !lines.isEmpty else { return }
        var stillNeeded = Set<String>()
        for (_, m) in (try? batches()) ?? [] {
            for o in m.items where o.status == .quarantined && o.gitExcludeFile == f
                && !(m.batchId == batchId && o.id == e.id) {
                stillNeeded.formUnion(o.gitExcludeLines ?? [])
            }
        }
        GitData.removeExcludes(lines.filter { !stillNeeded.contains($0) }, file: f)
    }

    /// One-time, repeatable upgrade of items archived before links came in pairs:
    /// an alias sitting at the original path becomes "<name> (архив)" and a symbolic link takes
    /// the original name. Also (re)points the anchor. Safe to run any number of times.
    @discardableResult
    public func upgradeLinks(log: (String) -> Void = { _ in }) throws -> (upgraded: Int, skipped: [String]) {
        try withLock {
            try prepareRoot(create: false)  // also points this archive's anchor at its live root
            var upgraded = 0
            var skipped: [String] = []
            for (dir, var m) in try batches() {
                var changed = false
                for i in m.items.indices where m.items[i].status == .quarantined {
                    let e0 = m.items[i]
                    let stored0 = dir.appendingPathComponent(e0.storedRelPath)
                    // a symbolic link written by an earlier version (shared anchor) → this archive's own anchor
                    if let sp = e0.symlinkPath {
                        let link = URL(fileURLWithPath: sp)
                        let want = symlinkTarget(batchId: m.batchId, rel: e0.storedRelPath)
                        if let dest = try? fm.destinationOfSymbolicLink(atPath: sp), dest != want,
                           isOurSymlink(link, batchId: m.batchId, rel: e0.storedRelPath, stored: stored0) {
                            let tmp = link.deletingLastPathComponent().appendingPathComponent(".aiclean-link-\(UUID().uuidString)")
                            if (try? fm.createSymbolicLink(atPath: tmp.path, withDestinationPath: want)) != nil,
                               rename(tmp.path, link.path) == 0 {
                                upgraded += 1
                                log(tr("  ссылка: \(e0.name)", "  link: \(e0.name)"))
                            } else {
                                try? fm.removeItem(at: tmp)
                                skipped.append(sp)
                            }
                        }
                        continue
                    }
                    // links wanted but not (all) recorded: a crash between the move and the links
                    let orig = URL(fileURLWithPath: e0.originalPath)
                    if e0.linksWanted == true, e0.aliasPath == nil, Self.occupied(stored0) {
                        let ourLink = isOurSymlink(orig, batchId: m.batchId, rel: e0.storedRelPath, stored: stored0)
                        if ourLink || (e0.symlinkPath == nil && !Self.occupied(orig)) {
                            if !ourLink {
                                try? fm.createSymbolicLink(atPath: orig.path, withDestinationPath: symlinkTarget(batchId: m.batchId, rel: e0.storedRelPath))
                            }
                            if isOurSymlink(orig, batchId: m.batchId, rel: e0.storedRelPath, stored: stored0) { m.items[i].symlinkPath = orig.path }
                            // adopt an alias already written next to it, else write one
                            let dir = orig.deletingLastPathComponent(), name = orig.lastPathComponent
                            let existing = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
                                .filter { $0.hasPrefix(name + " (архив") }
                                .map { dir.appendingPathComponent($0) }
                                .first { Self.isOurAlias($0, pointingTo: stored0) }
                            if let existing { m.items[i].aliasPath = existing.path }
                            else {
                                let beside = Self.aliasBeside(orig)
                                if (try? Self.writeAlias(at: beside, to: stored0)) != nil { m.items[i].aliasPath = beside.path }
                            }
                            hideLinksFromGit(&m.items[i], wasIgnored: e0.gitIgnoredBefore ?? false)
                            upgraded += 1; changed = true; log(tr("  ссылки: \(e0.name)", "  links: \(e0.name)"))
                            continue
                        }
                    }
                    guard let a = m.items[i].aliasPath, a == m.items[i].originalPath else { continue }
                    let e = m.items[i]
                    let original = URL(fileURLWithPath: e.originalPath)
                    let stored = dir.appendingPathComponent(e.storedRelPath)
                    guard Self.isOurAlias(original, pointingTo: stored) else { skipped.append(e.originalPath); continue }
                    let beside = Self.aliasBeside(original)
                    // 1) the alias moves next to the original (rename keeps it intact)
                    guard rename(original.path, beside.path) == 0 else { skipped.append(e.originalPath); continue }
                    // 2) the symbolic link takes the original name; on failure put the alias back
                    do {
                        try fm.createSymbolicLink(atPath: original.path,
                                                  withDestinationPath: symlinkTarget(batchId: m.batchId, rel: e.storedRelPath))
                    } catch {
                        _ = rename(beside.path, original.path)
                        skipped.append(e.originalPath)
                        continue
                    }
                    m.items[i].aliasPath = beside.path
                    m.items[i].symlinkPath = original.path
                    changed = true
                    upgraded += 1
                    log(tr("  ссылки: \(e.name)", "  links: \(e.name)"))
                }
                if changed { try saveManifest(m, in: dir) }
            }
            return (upgraded, skipped)
        }
    }
}
