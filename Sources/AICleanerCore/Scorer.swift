import Foundation

public enum Verdict: String, Codable, Sendable, CaseIterable {
    case quarantine, review, keep, protected
}

public enum Category: String, Codable, Sendable {
    case installer, archive, partial, screenshot, document, media, app, folder, project, other

    public var title: String {
        switch self {
        case .installer: return tr("установщик", "installer")
        case .archive: return tr("zip-архив", "zip archive")
        case .partial: return tr("недокачанный файл", "partial download")
        case .screenshot: return tr("скриншот", "screenshot")
        case .document: return tr("документ", "document")
        case .media: return tr("медиа", "media")
        case .app: return tr("приложение", "app")
        case .folder: return tr("папка", "folder")
        case .project: return tr("git-проект", "git project")
        case .other: return tr("файл", "file")
        }
    }
}

public struct Policy: Codable, Sendable {
    /// Default idle period before an ordinary file becomes a candidate.
    public var minIdleDays = 90
    public var installerIdleDays = 30
    public var partialIdleDays = 7
    public var screenshotIdleDays = 60
    public var archiveIdleDays = 60
    public var documentIdleDays = 180
    public var duplicateIdleDays = 14
    /// A whole git project counts as abandoned after this many days without changes.
    public var projectIdleDays = 90
    public var threshold = 0.7
    /// When true (default), rules quarantine only installers, partial downloads, screenshots,
    /// duplicates and archives next to their extracted folder; everything else needs AI or the user.
    public var rulesMoveOnlyObviousJunk = true

    public init() {}

    /// Missing keys fall back to defaults, so configs written by older versions keep loading.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Policy()
        minIdleDays = try c.decodeIfPresent(Int.self, forKey: .minIdleDays) ?? d.minIdleDays
        installerIdleDays = try c.decodeIfPresent(Int.self, forKey: .installerIdleDays) ?? d.installerIdleDays
        partialIdleDays = try c.decodeIfPresent(Int.self, forKey: .partialIdleDays) ?? d.partialIdleDays
        screenshotIdleDays = try c.decodeIfPresent(Int.self, forKey: .screenshotIdleDays) ?? d.screenshotIdleDays
        archiveIdleDays = try c.decodeIfPresent(Int.self, forKey: .archiveIdleDays) ?? d.archiveIdleDays
        documentIdleDays = try c.decodeIfPresent(Int.self, forKey: .documentIdleDays) ?? d.documentIdleDays
        duplicateIdleDays = try c.decodeIfPresent(Int.self, forKey: .duplicateIdleDays) ?? d.duplicateIdleDays
        projectIdleDays = try c.decodeIfPresent(Int.self, forKey: .projectIdleDays) ?? d.projectIdleDays
        threshold = try c.decodeIfPresent(Double.self, forKey: .threshold) ?? d.threshold
        rulesMoveOnlyObviousJunk = try c.decodeIfPresent(Bool.self, forKey: .rulesMoveOnlyObviousJunk) ?? d.rulesMoveOnlyObviousJunk
    }

    func idleThreshold(_ c: Category, duplicate: Bool) -> Int {
        let base: Int
        switch c {
        case .installer: base = installerIdleDays
        case .partial: base = partialIdleDays
        case .screenshot: base = screenshotIdleDays
        case .archive: base = archiveIdleDays
        case .document: base = documentIdleDays
        case .project: base = projectIdleDays
        default: base = minIdleDays
        }
        return duplicate ? min(base, duplicateIdleDays) : base
    }
}

public struct Assessment: Codable, Sendable {
    public let item: FileItem
    public var verdict: Verdict
    public var score: Double
    public let idleDays: Int
    public let idleThreshold: Int
    public let category: Category
    public var reasons: [String]
    public var aiReason: String?
    /// The AI's own answer (quarantine | review | keep), even when the rules did not let it through.
    public var aiVerdict: String? = nil
    /// Set when the AI says the item is recreated by a tool: how to get it back.
    public var aiRecreate: String? = nil
    /// The AI may move this item to quarantine only when the rules held it back merely for being
    /// personal (not because it is the kept duplicate, often opened, restored before, an app…).
    public var aiMayPromote: Bool = false
    /// The newest copy of a group of exact duplicates (the one the rules keep in place).
    public var isDuplicateKeeper: Bool = false
}

/// Learns from restores: every restore makes similar files less likely to be picked again.
public struct Feedback: Codable, Sendable {
    public var restoredByExt: [String: Int] = [:]
    public var restoredByCategory: [String: Int] = [:]
    public init() {}

    mutating func recordRestore(name: String, category: Category) {
        let ext = (name as NSString).pathExtension.lowercased()
        restoredByExt[ext.isEmpty ? "<none>" : ext, default: 0] += 1
        restoredByCategory[category.rawValue, default: 0] += 1
    }

    func penalty(ext: String, category: Category) -> Double {
        let e = restoredByExt[ext.isEmpty ? "<none>" : ext] ?? 0
        let c = restoredByCategory[category.rawValue] ?? 0
        return min(0.6, Double(e) * 0.2 + Double(c) * 0.05)
    }
}

public struct Scorer {
    public var policy: Policy
    public var feedback: Feedback
    public var now: Date

    public init(policy: Policy = Policy(), feedback: Feedback = Feedback(), now: Date = Date()) {
        self.policy = policy
        self.feedback = feedback
        self.now = now
    }

    static let installerExts: Set<String> = ["dmg", "pkg", "mpkg"]
    static let imageExts: Set<String> = ["png", "jpg", "jpeg", "heic", "tiff", "gif"]

    /// Encrypted disk images are private vaults, not installers.
    static func isEncryptedImage(_ path: String) -> Bool {
        guard let h = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? h.close() }
        let head = (try? h.read(upToCount: 8)) ?? Data()
        return head == Data("encrcdsa".utf8) || head == Data("cdsaencr".utf8)
    }
    static let archiveExts: Set<String> = ["zip", "rar", "7z", "tar", "gz", "tgz", "xz", "bz2", "zst"]
    static let documentExts: Set<String> = [
        "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "txt", "rtf",
        "md", "csv", "odt", "ods", "odp", "epub", "fb2", "djvu",
    ]
    static let mediaExts: Set<String> = [
        "jpg", "jpeg", "png", "heic", "gif", "webp", "tiff", "raw", "dng", "mov", "mp4", "m4v", "avi",
        "mkv", "mp3", "m4a", "wav", "flac", "aac",
    ]

    public static func category(of item: FileItem) -> Category {
        let ext = item.ext
        let lower = item.name.lowercased()
        if ext == "app" { return .app }
        if item.gitProject { return .project }
        if Safety.partialExts.contains(ext) { return .partial }
        if installerExts.contains(ext) && !item.isDirectory {
            // never open protected items (e.g. iCloud placeholders: reading would trigger a download)
            return ext == "dmg" && item.protectedReason == nil && isEncryptedImage(item.path) ? .document : .installer
        }
        if archiveExts.contains(ext) { return .archive }
        if !item.isDirectory, imageExts.contains(ext),
           lower.hasPrefix("снимок экрана") || lower.hasPrefix("screenshot") || lower.hasPrefix("screen shot") {
            return .screenshot
        }
        if documentExts.contains(ext) { return .document }
        if mediaExts.contains(ext) { return .media }
        if item.isDirectory { return .folder }
        return .other
    }

    /// `duplicateOf` maps a path to the name of the newer identical copy that is kept.
    public func assess(_ items: [FileItem], duplicateOf: [String: String] = [:]) -> [Assessment] {
        let dirNames = Set(items.filter { $0.isDirectory }.map { $0.name })
        let keeperNames = Set(duplicateOf.values)
        return items.map { item in
            let cat = Self.category(of: item)
            let idle = max(0, Int(now.timeIntervalSince(item.lastActivity) / 86_400))
            let dupName = duplicateOf[item.path]
            let limit = policy.idleThreshold(cat, duplicate: dupName != nil)

            if let why = item.protectedReason {
                return Assessment(item: item, verdict: .protected, score: 0, idleDays: idle,
                                  idleThreshold: limit, category: cat, reasons: [tr("защищено: \(why)", "protected: \(why)")])
            }

            var reasons: [String] = []
            var score: Double
            if idle < limit {
                score = Double(idle) / Double(max(limit, 1)) * 0.6
                reasons.append(tr("использовался \(idle) дн. назад; станет кандидатом через \(limit - idle) дн. (порог для «\(cat.title)» — \(limit) дн.)", "used \(idle) days ago; becomes a candidate in \(limit - idle) days (threshold for \(cat.title): \(limit) days)"))
            } else {
                score = 0.7
                reasons.append(tr("не использовался \(idle) дн. (порог для «\(cat.title)» — \(limit) дн.)", "idle \(idle) days (threshold for \(cat.title): \(limit) days)"))
                if idle >= limit * 2 { score += 0.1; reasons.append(tr("простаивает больше двух порогов", "idle for more than twice the threshold")) }
                switch cat {
                case .installer:
                    score += 0.15; reasons.append(tr("установщик: обычно не нужен после установки", "installer: usually not needed after installing"))
                case .partial:
                    score += 0.2; reasons.append(tr("недокачанный файл", "partial download"))
                case .archive:
                    let stem = (item.name as NSString).deletingPathExtension
                    if dirNames.contains(stem) { score += 0.15; reasons.append(tr("рядом лежит распакованная папка «\(stem)»", "the extracted folder \"\(stem)\" is next to it")) }
                case .document:
                    score -= 0.05
                case .app:
                    score -= 0.2; reasons.append(tr("приложение — лучше проверить вручную", "app — better to review yourself"))
                default: break
                }
            }
            if let dupName {
                score += 0.2
                reasons.append(tr("точная копия файла «\(dupName)», который остаётся", "exact copy of \"\(dupName)\", which stays"))
            }
            if let uses = item.useCount, uses >= 10 {
                score -= 0.2
                reasons.append(tr("открывался \(uses) раз — часто нужен", "opened \(uses) times — often needed"))
            }
            let p = feedback.penalty(ext: item.ext, category: cat)
            if p > 0 {
                score -= p
                reasons.append(tr("похожие файлы вы уже возвращали из архива", "you restored similar files from the archive before"))
            }
            score = min(1, max(0, score))

            var verdict: Verdict
            // "review" only for items past their idle threshold; anything not yet idle long enough is "keep".
            if score >= policy.threshold && idle >= limit { verdict = .quarantine }
            else if score >= 0.5 && idle >= limit { verdict = .review }
            else { verdict = .keep }
            // Rules alone move only obvious junk. Personal folders, documents, photos and work files
            // past the threshold go to "review": the AI advisor or the user decides.
            let stem = (item.name as NSString).deletingPathExtension
            let obvious = dupName != nil || [.installer, .partial, .screenshot].contains(cat)
                || (cat == .archive && dirNames.contains(stem))
            if verdict == .quarantine && !obvious && policy.rulesMoveOnlyObviousJunk {
                verdict = .review
                reasons.append(tr("личные файлы и папки правила сами не переносят — решает ИИ или вы", "rules do not move personal files and folders on their own — AI or you decide"))
            }
            // The copy we keep of a duplicate group must never leave together with its duplicates.
            if verdict == .quarantine && keeperNames.contains(item.name) {
                verdict = .review
                reasons.append(tr("это оставляемый экземпляр дубликатов — не переношу вместе с копиями", "this is the copy of the duplicates that stays — not moved with the others"))
            }
            let isKeeper = keeperNames.contains(item.name)
            let mayPromote = (verdict == .quarantine || verdict == .review) && idle >= limit && !isKeeper
                && !item.activityIncomplete && p == 0 && (item.useCount ?? 0) < 10 && cat != .app && cat != .project
            if verdict == .review && !mayPromote {
                var why: [String] = []
                if item.activityIncomplete { why.append(tr("не все даты известны (большая или частично недоступная папка)", "not all dates are known (a large or partly unreadable folder)")) }
                if cat == .app { why.append(tr("это приложение", "it is an app")) }
                if cat == .project { why.append(tr("целый проект — решаете вы", "a whole project — you decide")) }
                if (item.useCount ?? 0) >= 10 { why.append(tr("часто открывается", "opened often")) }
                if p > 0 { why.append(tr("похожие вы уже возвращали", "you restored similar ones before")) }
                if !why.isEmpty { reasons.append(tr("не отмечено автоматически: ", "not selected automatically: ") + why.joined(separator: ", ")) }
            }
            if item.gitProject {
                reasons.insert(tr("git-проект целиком: \(item.gitSummary ?? "—"). Уедет вместе с историей; на месте останется заглушка с README/AGENTS.md/CLAUDE.md — где проект и как вернуть", "whole git project: \(item.gitSummary ?? "—"). It moves with its history; a stub with README/AGENTS.md/CLAUDE.md stays in place — where the project is and how to restore it"), at: 0)
            }
            if let repo = item.repoRoot {
                reasons.insert(tr("данные вне git в репозитории «\(URL(fileURLWithPath: repo).lastPathComponent)»: код и история не трогаются, на месте останется ссылка", "data outside git in the repository \"\(URL(fileURLWithPath: repo).lastPathComponent)\": code and history are not touched, a link stays in place"), at: 0)
            }
            return Assessment(item: item, verdict: verdict, score: score, idleDays: idle,
                              idleThreshold: limit, category: cat, reasons: reasons, aiMayPromote: mayPromote,
                              isDuplicateKeeper: isKeeper)
        }
    }

    /// Exact duplicates among top-level files: same size, then same SHA-256. The most recently
    /// active copy is kept; the others map to its name.
    public static func findDuplicates(_ items: [FileItem]) -> [String: String] {
        var bySize: [Int64: [FileItem]] = [:]
        for i in items where !i.isDirectory && i.protectedReason == nil && i.size > 0 && i.repoRoot == nil {
            bySize[i.size, default: []].append(i)
        }
        var result: [String: String] = [:]
        for group in bySize.values where group.count > 1 {
            var byHash: [String: [FileItem]] = [:]
            for i in group {
                if let h = try? Hashing.sha256(file: URL(fileURLWithPath: i.path)) { byHash[h, default: []].append(i) }
            }
            for same in byHash.values where same.count > 1 {
                let keep = same.max { $0.lastActivity < $1.lastActivity }!
                for other in same where other.path != keep.path { result[other.path] = keep.name }
            }
        }
        return result
    }
}
