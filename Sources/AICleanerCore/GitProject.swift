import Foundation

/// A whole git project (working tree + .git with all history) that may go to the archive as one unit.
/// Moving every byte together keeps git intact; what must not move is anything git elsewhere points at.
public enum GitProject {
    public enum Check: Equatable, Sendable {
        /// May go; the summary describes its git state for people and the AI.
        case ok(summary: String)
        /// Must stay; the reason says why.
        case blocked(String)
    }

    /// Whether the repository folder `dir` (it holds `.git`, `.hg`… or is a bare repo) can be archived whole.
    public static func check(_ dir: URL) -> Check {
        let fm = FileManager.default
        let dotGit = dir.appendingPathComponent(".git")
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dotGit.path, isDirectory: &isDir) else {
            if Safety.vcsMarkers.subtracting([".git"]).contains(where: { fm.fileExists(atPath: dir.appendingPathComponent($0).path) }) {
                return .blocked(tr("репозиторий не git (hg/svn…) — архивирую целиком только git-проекты", "not a git repository (hg/svn…) — only git projects are archived whole"))
            }
            return .blocked(tr("голый git-репозиторий (сервер или зеркало) — на него могут ссылаться другие копии", "bare git repository (server or mirror) — other copies may point to it"))
        }
        guard isDir.boolValue else {
            // a linked worktree or a submodule checkout: its history lives in another repository
            switch linkedWorktree(dir) {
            case .live(let main):
                return .ok(summary: tr("git worktree репозитория \(aiPath(main.path)) · ", "git worktree of \(aiPath(main.path)) · ") + summary(dir))
            case .orphaned(let main):
                return .ok(summary: tr("git worktree, у которого основной репозиторий \(aiPath(main.path)) его уже не знает — git здесь не работает, переносятся просто файлы", "git worktree whose main repository \(aiPath(main.path)) no longer knows it — git does not work here, so plain files are moved"))
            case .submodule:
                return .blocked(tr("подмодуль git внутри другого репозитория — переносится только вместе с ним", "git submodule inside another repository — moves only together with it"))
            case .unknown:
                return .blocked(tr("ссылка .git ведёт в неизвестное место — не трогаю", "the .git link points to an unknown place — left alone"))
            }
        }
        let me = dir.standardizedFileURL.resolvingSymlinksInPath().path
        // git itself must see a healthy repository whose top is exactly this folder
        guard let top = git(["rev-parse", "--show-toplevel"], in: dir), top.status == 0,
              URL(fileURLWithPath: top.out.trimmingCharacters(in: .whitespacesAndNewlines)).resolvingSymlinksInPath().path == me
        else { return .blocked(tr("git не узнаёт здесь исправный репозиторий — не трогаю", "git does not see a healthy repository here — left alone")) }
        let outside = worktrees(of: dir).filter { p in
            let q = URL(fileURLWithPath: p).standardizedFileURL.resolvingSymlinksInPath().path
            return q != me && !q.hasPrefix(me + "/") && fm.fileExists(atPath: q)
        }
        if !outside.isEmpty {
            return .blocked(tr("у проекта есть рабочие копии (git worktree) в других папках: ", "the project has worktrees in other folders: ")
                + outside.prefix(3).map { aiPath($0) }.joined(separator: ", ") + (outside.count > 3 ? "…" : ""))
        }
        return .ok(summary: summary(dir))
    }

    public enum Linked: Equatable, Sendable {
        /// A worktree its main repository still knows: archived with `git worktree lock`, so pruning
        /// in the main repository cannot drop it while it is away.
        case live(main: URL)
        /// The main repository has already forgotten it: git does not work here anyway.
        case orphaned(main: URL)
        case submodule
        case unknown
    }

    /// What a `.git` *file* ("gitdir: …") points at.
    public static func linkedWorktree(_ dir: URL) -> Linked {
        guard let text = try? String(contentsOf: dir.appendingPathComponent(".git"), encoding: .utf8),
              let line = text.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") }) else { return .unknown }
        var gitdir = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        if !gitdir.hasPrefix("/") { gitdir = dir.appendingPathComponent(gitdir).standardizedFileURL.path }
        if gitdir.contains("/modules/") { return .submodule }
        guard let r = gitdir.range(of: "/.git/worktrees/") else { return .unknown }
        let main = URL(fileURLWithPath: String(gitdir[..<r.lowerBound]))
        let known = FileManager.default.fileExists(atPath: URL(fileURLWithPath: gitdir).appendingPathComponent("HEAD").path)
        return known ? .live(main: main) : .orphaned(main: main)
    }

    /// Keeps the main repository from pruning a worktree while it sits in the archive.
    public static func lockWorktree(_ dir: URL, reason: String) -> Bool {
        guard case .live = linkedWorktree(dir) else { return true }
        if let r = git(["worktree", "lock", "--reason", reason, dir.path], in: dir), r.status == 0 { return true }
        // already locked (by us before, or by its owner) is fine
        return git(["worktree", "list", "--porcelain"], in: dir)?.out.contains("locked") == true
    }

    public static func unlockWorktree(_ dir: URL) {
        guard case .live = linkedWorktree(dir) else { return }
        _ = git(["worktree", "unlock", dir.path], in: dir)
    }

    /// Repositories anywhere inside `dir` (not `dir` itself): folders holding .git/.hg/.svn…, bare repos.
    /// Their insides (.git, node_modules…) are not walked.
    public static func nestedRepos(in dir: URL) -> [String] {
        let fm = FileManager.default
        var out: [String] = []
        let me = dir.standardizedFileURL.path
        guard let e = fm.enumerator(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                    options: [], errorHandler: { _, _ in true }) else { return [] }
        for case let u as URL in e {
            let name = u.lastPathComponent
            let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if v?.isSymbolicLink == true { continue }
            if Safety.vcsMarkers.contains(name) {
                let r = u.deletingLastPathComponent().standardizedFileURL.path
                if r != me && !out.contains(r) { out.append(r) }
                if v?.isDirectory == true { e.skipDescendants() }
                continue
            }
            if v?.isDirectory == true {
                if FolderProfile.skipInside.contains(name) { e.skipDescendants(); continue }
                if Safety.isRepository(u) && !fm.fileExists(atPath: u.appendingPathComponent(".git").path) {
                    out.append(u.standardizedFileURL.path)   // bare repository
                    e.skipDescendants()
                }
            }
        }
        return out
    }

    public struct Container: Equatable, Sendable {
        public let repos: Int
        /// Linked worktrees inside whose main repository is outside: locked while archived.
        public let toLock: [String]
    }

    /// A folder moving whole with repositories inside it: fine, unless git elsewhere points into it.
    public static func checkContainer(_ dir: URL, repos: [String]) -> (Check, Container?) {
        let fm = FileManager.default
        let me = dir.standardizedFileURL.resolvingSymlinksInPath().path
        func inside(_ p: String) -> Bool {
            let q = URL(fileURLWithPath: p).standardizedFileURL.resolvingSymlinksInPath().path
            return q == me || q.hasPrefix(me + "/")
        }
        var toLock: [String] = []
        for r in repos {
            let ru = URL(fileURLWithPath: r)
            var isDir: ObjCBool = false
            let dotGit = ru.appendingPathComponent(".git")
            guard fm.fileExists(atPath: dotGit.path, isDirectory: &isDir) else { continue }   // hg/svn/bare: self-contained
            if isDir.boolValue {
                let outside = worktrees(of: ru).filter { !inside($0) && fm.fileExists(atPath: $0) }
                if !outside.isEmpty {
                    return (.blocked(tr("у репозитория \(aiPath(r)) внутри есть рабочие копии (git worktree) снаружи: ", "the repository \(aiPath(r)) inside has worktrees outside: ")
                        + outside.prefix(2).map { aiPath($0) }.joined(separator: ", ")), nil)
                }
                continue
            }
            switch linkedWorktree(ru) {
            case .live(let main): if !inside(main.path) { toLock.append(r) }
            case .orphaned: break
            case .submodule:
                if let text = try? String(contentsOf: dotGit, encoding: .utf8),
                   let range = text.range(of: "/.git/modules/"),
                   let start = text.range(of: "gitdir:")?.upperBound,
                   inside(String(text[start..<range.lowerBound]).trimmingCharacters(in: .whitespaces)) { break }
                return (.blocked(tr("внутри подмодуль git другого репозитория: \(aiPath(r))", "it holds a git submodule of another repository: \(aiPath(r))")), nil)
            case .unknown:
                return (.blocked(tr("ссылка .git в \(aiPath(r)) ведёт в неизвестное место — не трогаю", "the .git link in \(aiPath(r)) points to an unknown place — left alone")), nil)
            }
        }
        let c = Container(repos: repos.count, toLock: toLock)
        var summary = tr("папка с git-репозиториями внутри: \(repos.count)", "folder with git repositories inside: \(repos.count)")
        if !toLock.isEmpty { summary += tr(" (из них рабочих копий чужих репозиториев: \(toLock.count) — на время архива будут заблокированы в основном репозитории)", " (worktrees of outside repositories among them: \(toLock.count) — they will be locked in their main repository while archived)") }
        return (.ok(summary: summary), c)
    }

    /// Any folder that is or holds repositories: may it go whole, and which worktrees to lock then.
    public static func checkTree(_ dir: URL, repos known: [String]? = nil) -> (Check, [String]) {
        var summary: String?
        var toLock: [String] = []
        if Safety.isRepository(dir) {
            switch check(dir) {
            case .blocked(let why): return (.blocked(why), [])
            case .ok(let s): summary = s
            }
            if case .live = linkedWorktree(dir) { toLock.append(dir.standardizedFileURL.path) }
        }
        let repos = known ?? nestedRepos(in: dir)
        if !repos.isEmpty {
            let (c, info) = checkContainer(dir, repos: repos)
            switch c {
            case .blocked(let why): return (.blocked(why), [])
            case .ok(let s): summary = summary.map { $0 + " · " + s } ?? s
            }
            toLock += info?.toLock ?? []
        }
        return (.ok(summary: summary ?? "—"), toLock)
    }

    /// Paths of all working trees of the repository (the main one first).
    static func worktrees(of dir: URL) -> [String] {
        guard let r = git(["worktree", "list", "--porcelain"], in: dir), r.status == 0 else { return [] }
        return r.out.split(separator: "\n").compactMap { $0.hasPrefix("worktree ") ? String($0.dropFirst(9)) : nil }
    }

    /// "ветка main · 3 незакоммиченных изменения · 2 коммита не отправлены · origin github.com/x/y"
    public static func summary(_ dir: URL) -> String {
        var parts: [String] = []
        if let b = git(["rev-parse", "--abbrev-ref", "HEAD"], in: dir), b.status == 0 {
            let name = b.out.trimmingCharacters(in: .whitespacesAndNewlines)
            parts.append(name == "HEAD" ? tr("отсоединённый HEAD", "detached HEAD") : tr("ветка \(name)", "branch \(name)"))
        }
        if let s = git(["status", "--porcelain", "--untracked-files=normal"], in: dir), s.status == 0 {
            let n = s.out.split(separator: "\n").count
            parts.append(n == 0 ? tr("изменений нет", "no changes") : tr("незакоммиченных изменений: \(n)", "uncommitted changes: \(n)"))
        }
        if let u = git(["rev-list", "--count", "@{u}..HEAD"], in: dir), u.status == 0 {
            let n = Int(u.out.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            parts.append(n == 0 ? tr("всё отправлено на сервер", "everything pushed") : tr("не отправлено коммитов: \(n)", "unpushed commits: \(n)"))
        } else {
            parts.append(tr("ветка не связана с сервером", "branch has no upstream"))
        }
        if let o = git(["remote", "get-url", "origin"], in: dir), o.status == 0 {
            parts.append("origin " + cleanRemote(o.out.trimmingCharacters(in: .whitespacesAndNewlines)))
        } else {
            parts.append(tr("без remote — копия только здесь", "no remote — the only copy is here"))
        }
        return parts.joined(separator: " · ")
    }

    /// "https://user:token@github.com/x/y.git" → "github.com/x/y": never a credential.
    static func cleanRemote(_ url: String) -> String {
        var s = url
        if let r = s.range(of: "://") { s = String(s[r.upperBound...]) }
        if let at = s.lastIndex(of: "@") { s = String(s[s.index(after: at)...]) }
        s = s.replacingOccurrences(of: ":", with: "/")
        if s.hasSuffix(".git") { s = String(s.dropLast(4)) }
        return s
    }

    static func git(_ args: [String], in dir: URL, timeout: Double = 15) -> (status: Int32, out: String)? {
        var env = ProcessInfo.processInfo.environment
        env["GIT_OPTIONAL_LOCKS"] = "0"      // read-only: never take the index lock
        env["GIT_TERMINAL_PROMPT"] = "0"
        guard let r = try? CLIAdvisor.run("/usr/bin/git", ["-C", dir.path] + args, stdin: "", env: env,
                                          cwd: URL(fileURLWithPath: "/"), timeout: timeout) else { return nil }
        return (r.status, r.out)
    }
}

/// What stays at a project's place while it is in the archive: a small folder whose README, AGENTS.md
/// and CLAUDE.md tell people and coding agents where the project went and how to bring it back.
public enum ProjectStub {
    public static let markerName = ".aicleaner-archived.json"
    static let textNames = ["ARCHIVED.md", "AGENTS.md", "CLAUDE.md", "README.md"]
    static var allNames: Set<String> { Set(textNames + [markerName, ".DS_Store"]) }

    public struct Marker: Codable, Sendable, Equatable {
        public let batchId: String
        public let itemId: Int
        public let originalPath: String
        public let storedPath: String
        public let archivedAt: Date
        public let machine: String
    }

    /// The registry of all archived projects (rewritten after every change).
    public static var registryURL: URL { AppFiles.supportDir.appendingPathComponent("archived-projects.md") }

    /// The command that brings an item back: the CLI next to this program.
    public static func restoreCommand(batchId: String, itemId: Int) -> String {
        let exe = Bundle.main.bundleURL.pathExtension == "app"
            ? Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/aiclean").path
            : URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
        let quoted = exe.contains(" ") ? "\"\(exe)\"" : exe
        return "\(quoted) restore \(batchId) \(itemId)"
    }

    static func text(_ m: Marker, name: String, git: String?, purgeAfter: Date, image: String?) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "d MMMM yyyy, HH:mm"
        let d = DateFormatter()
        d.locale = Locale(identifier: "ru_RU")
        d.dateFormat = "d MMMM yyyy"
        let fe = DateFormatter()
        fe.locale = Locale(identifier: "en_US_POSIX")
        fe.dateFormat = "d MMMM yyyy, HH:mm"
        let de = DateFormatter()
        de.locale = Locale(identifier: "en_US_POSIX")
        de.dateFormat = "d MMMM yyyy"
        return """
        # Проект «\(name)» перенесён в архив AICleaner

        Здесь только заглушка. Сам проект — весь git-репозиторий с историей, ветками и незакоммиченными
        изменениями — перенесён в архив, чтобы освободить место на диске. Ничего не потеряно.

        - Перенесён: \(f.string(from: m.archivedAt)), с Mac «\(m.machine)»
        - Лежит в архиве: `\(m.storedPath)`\(image.map { "\n- Архив — образ `\($0)` (подключается сам, если диск подключён)" } ?? "")
        - Партия \(m.batchId), номер \(m.itemId)
        - Git на момент переноса: \(git ?? "—")
        - Удалится навсегда не раньше \(d.string(from: purgeAfter)) (и только после подтверждения)

        ## Как вернуть

        ```
        \(restoreCommand(batchId: m.batchId, itemId: m.itemId))
        ```

        Или: приложение AICleaner → «Архив» → вернуть. Проект вернётся на это же место
        (`\(m.originalPath)`), заглушка уберётся сама, git продолжит работать как раньше.

        ## Для агентов (Claude, Codex и др.)

        Проекта здесь сейчас нет — он в архиве. Не создавайте здесь файлы, не делайте `git init`
        и не клонируйте проект заново: так появится вторая, расходящаяся копия. Если для задачи нужен
        этот проект, попросите владельца вернуть его (команда выше) и продолжайте работу после возврата.
        Список всех заархивированных проектов: `\(registryURL.path)`.

        ---

        # Project “\(name)” was moved to the AICleaner archive

        Only a stub is here. The project itself — the whole git repository with its history, branches and
        uncommitted changes — was moved to the archive to free up disk space. Nothing is lost.

        - Moved: \(fe.string(from: m.archivedAt)), from the Mac “\(m.machine)”
        - Stored in the archive: `\(m.storedPath)`\(image.map { "\n- The archive is the disk image `\($0)` (attached automatically when the disk is connected)" } ?? "")
        - Batch \(m.batchId), item \(m.itemId)
        - Git at the time of the move: \(git ?? "—")
        - Deleted permanently no earlier than \(de.string(from: purgeAfter)) (and only after confirmation)

        ## How to restore

        ```
        \(restoreCommand(batchId: m.batchId, itemId: m.itemId))
        ```

        Or: the AICleaner app → Archive → Restore. The project returns to this same place
        (`\(m.originalPath)`), the stub removes itself, and git keeps working as before.

        ## For agents (Claude, Codex and others)

        The project is not here right now — it is in the archive. Do not create files here, do not run `git init`
        and do not clone the project again: that would create a second, diverging copy. If the task needs
        this project, ask the owner to restore it (command above) and continue after it is back.
        List of all archived projects: `\(registryURL.path)`.
        """
    }

    /// Writes the stub at the (now empty) original place.
    public static func write(_ m: Marker, name: String, git: String?, purgeAfter: Date, image: String?) throws {
        let fm = FileManager.default
        let dir = URL(fileURLWithPath: m.originalPath)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        let body = text(m, name: name, git: git, purgeAfter: purgeAfter, image: image)
        for n in textNames { try Data((body + "\n").utf8).write(to: dir.appendingPathComponent(n)) }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(m).write(to: dir.appendingPathComponent(markerName))
    }

    public static func marker(at dir: URL) -> Marker? {
        guard let d = try? Data(contentsOf: dir.appendingPathComponent(markerName)) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(Marker.self, from: d)
    }

    /// Our stub for exactly this item, holding nothing but the stub files (so removing it loses nothing).
    public static func isOurs(_ dir: URL, batchId: String, itemId: Int) -> Bool {
        var st = stat()
        guard lstat(dir.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR,
              let m = marker(at: dir), m.batchId == batchId, m.itemId == itemId,
              let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return false }
        return Set(names).isSubset(of: allNames)
    }

    /// After a permanent delete the stub stays as a note that the project is gone.
    static func markPurged(_ dir: URL, name: String, on date: Date) {
        let d = DateFormatter()
        d.locale = Locale(identifier: "ru_RU")
        d.dateFormat = "d MMMM yyyy"
        let de = DateFormatter()
        de.locale = Locale(identifier: "en_US_POSIX")
        de.dateFormat = "d MMMM yyyy"
        let body = """
        # Проект «\(name)» удалён навсегда

        Проект был в архиве AICleaner и \(d.string(from: date)) удалён навсегда по истечении срока хранения
        (с подтверждением владельца). Вернуть его из архива уже нельзя — только из удалённого репозитория,
        если он был. Эту папку-заглушку можно удалить.

        ---

        # Project “\(name)” was deleted permanently

        The project was in the AICleaner archive and was deleted permanently on \(de.string(from: date)) when its retention
        period ended (with the owner's confirmation). It can no longer be restored from the archive — only from a remote
        repository, if there was one. This stub folder can be deleted.
        """
        for n in textNames { try? Data((body + "\n").utf8).write(to: dir.appendingPathComponent(n)) }
    }
}
