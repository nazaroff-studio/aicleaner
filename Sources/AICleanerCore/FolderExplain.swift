import Foundation

/// Facts about one folder gathered on this Mac before asking the AI "what is it, who uses it, what
/// happens if it goes to the archive". Names, dates and who refers to it — never file contents.
public struct FolderEvidence: Codable, Sendable {
    public var path: String                 // relative to home: "~/Library/Caches/com.x"
    public var isFolder: Bool
    public var size: String
    public var fileCount: Int
    public var createdDaysAgo: Int?
    public var modifiedDaysAgo: Int?
    /// Spotlight: last opened through Finder/Dock/apps, and how many times.
    public var lastOpenedDaysAgo: Int?
    public var timesOpened: Int?
    public var profile: FolderProfile?
    /// Processes that have a file inside open right now, or work in it ("Spotify (pid 812)").
    public var openNow: [String] = []
    /// Startup/config files that mention the path: LaunchAgents/Daemons, crontab, shell profiles.
    public var referencedBy: [String] = []
    /// An installed app whose bundle id matches a part of the path (caches, Application Support…).
    public var owningApp: String?
    /// Inside a git working tree: the repository folder and whether git tracks anything in here.
    public var gitRepo: String?
    public var gitTracksInside: Bool?
    /// The folder is a whole git project that may be archived as one unit (with a stub left in place).
    public var gitProject: String?
    /// Why the program itself would never touch it (protected), if so.
    public var protectedReason: String?
    /// What the rules say (verdict and reasons) — the AI must not contradict protection.
    public var ruleVerdict: String?
    public var ruleReasons: [String] = []
    /// Lives in a cloud-synced folder (moving it also removes it from the cloud copy).
    public var cloud: Bool

    /// Gathers everything (a few seconds at most: lsof is bounded by a timeout).
    public static func gather(_ url: URL, config: Config?, now: Date = Date(), lsofTimeout: Double = 15) -> FolderEvidence? {
        let u = url.standardizedFileURL
        guard let item = Scanner().item(at: u) else { return nil }
        var judged: Assessment?
        if let config { judged = Scorer(policy: config.policy, now: now).assess([item]).first }
        func days(_ d: Date?) -> Int? { d.map { max(0, Int(now.timeIntervalSince($0) / 86_400)) } }
        var e = FolderEvidence(
            path: aiPath(u.path), isFolder: item.isDirectory, size: formatBytes(item.size), fileCount: item.fileCount,
            createdDaysAgo: days(item.created), modifiedDaysAgo: days(item.modified),
            lastOpenedDaysAgo: days(item.lastUsed), timesOpened: item.useCount,
            profile: item.isDirectory && !item.isPackage ? FolderProfile.build(u, now: now) : nil,
            protectedReason: item.protectedReason ?? Cleaner.systemProtection(u.resolvingSymlinksInPath().path),
            ruleVerdict: judged?.verdict.rawValue, ruleReasons: judged?.reasons ?? [], cloud: item.inCloud)
        e.openNow = openBy(u, timeout: lsofTimeout)
        e.referencedBy = references(to: u)
        e.owningApp = owningApp(for: u)
        if item.gitProject { e.gitProject = item.gitSummary ?? "git" }
        if let top = Safety.inGitWorkTree(u) {
            e.gitRepo = aiPath(top.path)
            let base = top.standardizedFileURL.resolvingSymlinksInPath().path
            let p = u.resolvingSymlinksInPath().path
            e.gitTracksInside = p == base ? true : !GitData.tracksNothing(at: String(p.dropFirst(base.count + 1)), in: top)
        }
        return e
    }

    /// Who holds a file inside open, or works in it (cwd): one `lsof` over all processes, filtered by
    /// path prefix — fast and independent of the folder's size. Process names and pids only.
    static func openBy(_ u: URL, timeout: Double) -> [String] {
        guard let out = lsofAll(timeout: timeout) else { return [tr("(не удалось проверить за \(Int(timeout)) с)", "(could not check in \(Int(timeout)) s)")] }
        return holders(lsofOutput: out, inside: u).filter { !isBackgroundWatcher($0) }
    }

    /// Every open file of every process, in lsof's field format; nil when lsof did not answer in time.
    static func lsofAll(timeout: Double) -> String? {
        (try? CLIAdvisor.run("/usr/sbin/lsof", ["-n", "-P", "-w", "-F", "pcn"], stdin: "",
                             env: ProcessInfo.processInfo.environment, cwd: URL(fileURLWithPath: "/"), timeout: timeout))?.out
    }

    /// git's own file-watching daemon (started by IDEs and git clients) is not "using" the project.
    static func isBackgroundWatcher(_ holder: String) -> Bool {
        guard holder.hasPrefix("git "), let r = holder.range(of: "(pid ", options: .backwards) else { return false }
        let pid = holder[r.upperBound...].dropLast()
        guard let r = try? CLIAdvisor.run("/bin/ps", ["-o", "command=", "-p", String(pid)], stdin: "",
                                          env: ProcessInfo.processInfo.environment, cwd: URL(fileURLWithPath: "/"), timeout: 5)
        else { return false }
        return r.out.contains("fsmonitor--daemon")
    }

    static func holders(lsofOutput: String, inside u: URL) -> [String] {
        // lsof reports kernel paths (/private/var/…); Foundation's resolving drops /private — use realpath too
        var roots = Set([u.standardizedFileURL.path, u.standardizedFileURL.resolvingSymlinksInPath().path])
        if let r = realpath(u.path, nil) { roots.insert(String(cString: r)); free(r) }
        var seen: [String] = []
        var pid = "", cmd = ""
        for line in lsofOutput.split(separator: "\n") {
            switch line.first {
            case "p": pid = String(line.dropFirst())
            case "c": cmd = String(line.dropFirst())
            case "n":
                let path = String(line.dropFirst())
                guard roots.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) else { continue }
                if pid == String(getpid()) { continue }  // not ourselves
                let s = "\(cmd) (pid \(pid))"
                if !seen.contains(s) { seen.append(s) }
            default: break
            }
        }
        return Array(seen.prefix(20))
    }

    /// Files that start things or set up the shell and mention this path. File names only: the lines
    /// themselves may hold tokens and are never sent.
    static func references(to u: URL) -> [String] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        var full = u.resolvingSymlinksInPath().path
        if let r = realpath(u.path, nil) { full = String(cString: r); free(r) }
        var needles = [full, u.path, u.resolvingSymlinksInPath().path, aiPath(full)]
        if full.hasPrefix(home + "/") { needles.append("$HOME" + full.dropFirst(home.count)) }
        needles = Array(Set(needles.filter { $0.count > 2 }))
        var files: [String] = []
        for d in ["\(home)/Library/LaunchAgents", "/Library/LaunchAgents", "/Library/LaunchDaemons"] {
            for f in (try? fm.contentsOfDirectory(atPath: d)) ?? [] where f.hasSuffix(".plist") { files.append(d + "/" + f) }
        }
        for f in [".zshrc", ".zprofile", ".zshenv", ".bashrc", ".bash_profile", ".profile", ".config/fish/config.fish"] {
            files.append(home + "/" + f)
        }
        var hits: [String] = []
        for f in files {
            guard let text = try? String(contentsOfFile: f, encoding: .utf8) else { continue }
            if needles.contains(where: { n in text.range(of: n, options: [], range: nil, locale: nil).map { r in
                // whole path component: "/a/b" must not match "/a/bc"
                r.upperBound == text.endIndex || !(text[r.upperBound].isLetter || text[r.upperBound].isNumber)
            } ?? false }) {
                hits.append(aiPath(f))
            }
        }
        if let r = try? CLIAdvisor.run("/usr/bin/crontab", ["-l"], stdin: "", env: ProcessInfo.processInfo.environment,
                                       cwd: URL(fileURLWithPath: "/"), timeout: 5),
           r.status == 0, needles.contains(where: { r.out.contains($0) }) {
            hits.append("crontab")
        }
        return hits
    }

    /// "com.spotify.client" anywhere in the path → the installed app with that bundle id.
    static func owningApp(for u: URL) -> String? {
        let comps = u.pathComponents.reversed()
        for c in comps {
            let id = c.replacingOccurrences(of: ".savedState", with: "")
            guard id.split(separator: ".").count >= 3, id.range(of: #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+){2,}$"#, options: .regularExpression) != nil
            else { continue }
            if let r = try? CLIAdvisor.run("/usr/bin/mdfind", ["kMDItemCFBundleIdentifier == '\(id)'"], stdin: "",
                                           env: ProcessInfo.processInfo.environment, cwd: URL(fileURLWithPath: "/"), timeout: 5),
               let app = r.out.split(separator: "\n").first(where: { $0.hasSuffix(".app") }) {
                return tr("\(id) → \(URL(fileURLWithPath: String(app)).lastPathComponent) (установлена)", "\(id) → \(URL(fileURLWithPath: String(app)).lastPathComponent) (installed)")
            }
            return tr("\(id) → программа с таким идентификатором не найдена (возможно, удалена)", "\(id) → no app with this identifier found (possibly removed)")
        }
        return nil
    }
}

/// The AI's answer to "what is this folder".
public struct FolderExplanation: Codable, Sendable {
    public let what: String
    public let lastUsed: String
    public let usedBy: String
    public let ifArchived: String
    public let answer: String
    public let verdict: String       // delete | archive | review | keep
    public let recreate: String
    public let confidence: String    // high | medium | low
}

public enum FolderExplain {
    public static let system = """
    Ты — помощник программы очистки диска Mac. Пользователь спрашивает про одну папку (или файл). \\
    Тебе дают факты, собранные на его Mac: путь от домашней папки (~), размер, даты, состав (имена \\
    верхних элементов, расширения, маркеры вроде package.json, node_modules/, .git/, .env), какие \\
    процессы держат файлы открытыми прямо сейчас (openNow), какие файлы автозапуска и профили \\
    оболочки упоминают путь (referencedBy), программу-владельца по bundle id (owningApp), git, \\
    защиту программы и вердикт правил. Содержимого файлов нет.
    Ответь \(tr("по-русски", "in English")), коротко и по делу:
    - what — что это за папка и откуда она, скорее всего, взялась;
    - lastUsed — когда ей пользовались (по датам; скажи, если данных мало);
    - usedBy — кто/что от неё зависит: программа, процесс, автозапуск, проект; «никто не замечен», если так;
    - ifArchived — что сломается или изменится, если перенести в архив (программа пересоздаст кэш, \\
    слетят настройки, перестанет работать служба, придётся заново ставить зависимости…) и как вернуть;
    - answer — прямой ответ на вопрос пользователя (если вопроса нет — итог в одну-две фразы);
    - verdict: delete — воссоздаётся сама или командой, можно убрать; archive — не нужна, но не \\
    восстанавливается, лучше в архив; review — решать человеку; keep — нужна, не трогать;
    - recreate — команда/способ восстановить, если verdict = delete, иначе пустая строка;
    - confidence — high/medium/low.
    gitProject задан — это целый git-проект: его можно перенести в архив целиком (история, ветки и \
    незакоммиченное сохраняются), на месте останется папка-заглушка с README/AGENTS.md/CLAUDE.md, где \
    сказано, где проект и как вернуть его одной командой; после возврата git работает как прежде. \
    Для брошенных или переданных другим проектов это нормальный verdict archive; предупреди про \
    неотправленные коммиты и отсутствие remote. Проект, с которым работают сейчас, — keep.
    Если есть protectedReason, процессы в openNow или ссылки в referencedBy — verdict не delete и не archive, \\
    пока это не устранено (объясни в ifArchived). Признаки секретов (.env, *.pem, id_rsa, ключи) — keep или review.
    """

    public static let schema: [String: Any] = {
        let fields = ["what", "lastUsed", "usedBy", "ifArchived", "answer", "verdict", "recreate", "confidence"]
        var props: [String: Any] = [:]
        for f in fields { props[f] = ["type": "string"] }
        props["verdict"] = ["type": "string", "enum": ["delete", "archive", "review", "keep"]]
        props["confidence"] = ["type": "string", "enum": ["high", "medium", "low"]]
        return ["type": "object", "properties": props, "required": fields, "additionalProperties": false]
    }()

    public static func schemaJSON() -> String {
        String(data: try! JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys]), encoding: .utf8)!
    }

    public static func message(_ e: FolderEvidence, question: String?) throws -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]
        let q = question?.trimmingCharacters(in: .whitespacesAndNewlines)
        return "Вопрос пользователя: \(q?.isEmpty == false ? q! : "что это за папка, кто ей пользуется и что будет, если перенести её в архив?")\n\nФакты:\n"
            + String(data: try enc.encode(e), encoding: .utf8)!
    }

    public static func decode(_ text: String) throws -> FolderExplanation {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("```") {
            t = t.components(separatedBy: "\n").dropFirst().joined(separator: "\n")
            if let r = t.range(of: "```", options: .backwards) { t = String(t[..<r.lowerBound]) }
        }
        do { return try JSONDecoder().decode(FolderExplanation.self, from: Data(t.utf8)) }
        catch { throw CleanerError.ai(tr("ответ ИИ не в ожидаемом формате: \(t.prefix(200))", "the AI answer is not in the expected format: \(t.prefix(200))")) }
    }

    /// Asks through the logged-in CLI accounts. Protection always wins over the AI's verdict.
    public static func ask(_ e: FolderEvidence, question: String?, advisor: CLIAdvisor) throws -> FolderExplanation {
        let text = try advisor.query(system: system, schemaJSON: schemaJSON(), message: message(e, question: question))
        let x = try decode(text)
        guard e.protectedReason != nil, x.verdict == "delete" || x.verdict == "archive" else { return x }
        return FolderExplanation(what: x.what, lastUsed: x.lastUsed, usedBy: x.usedBy,
                                 ifArchived: x.ifArchived + tr(" Программа эту папку не тронет: \(e.protectedReason!).", " AICleaner will not touch this folder: \(e.protectedReason!)."),
                                 answer: x.answer, verdict: "keep", recreate: x.recreate, confidence: x.confidence)
    }
}
