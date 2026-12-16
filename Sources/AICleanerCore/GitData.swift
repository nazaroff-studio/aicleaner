import Foundation

/// Data that lives inside a git working tree but is not part of git (ignored or untracked folders and
/// big files: work/, data/, backups/, node_modules…). Such data can be archived with a link left in
/// place, while the code, the history (.git) and every tracked file stay untouched.
public enum GitData {
    /// Smaller pieces are not worth a link.
    nonisolated(unsafe) public static var minSize: Int64 = 50 * 1_048_576

    static let gitPath: String? = ["/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }

    /// Runs git in `dir`; nil when git is missing or fails.
    static func run(_ args: [String], in dir: URL) -> (status: Int32, out: Data)? {
        guard let git = gitPath else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: git)
        p.arguments = ["-C", dir.path] + args
        var env = ProcessInfo.processInfo.environment
        env["GIT_OPTIONAL_LOCKS"] = "0"     // read-only commands must not take the index lock
        env["GIT_TERMINAL_PROMPT"] = "0"
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, data)
    }

    static func lines(_ d: Data, nul: Bool) -> [String] {
        let s = String(decoding: d, as: UTF8.self)
        return s.split(separator: nul ? "\0" : "\n").map(String.init).filter { !$0.isEmpty }
    }

    /// Top folder of the working tree `url` belongs to (nil if none).
    public static func workTreeRoot(of url: URL) -> URL? {
        let dir = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true ? url : url.deletingLastPathComponent()
        guard let r = run(["rev-parse", "--show-toplevel"], in: dir), r.status == 0,
              let top = lines(r.out, nul: false).first else { return nil }
        return URL(fileURLWithPath: top)
    }

    /// Paths (relative to `repo`) of the topmost folders and files git does not track — both
    /// ignored and untracked. Never .git or anything inside it.
    public static func untrackedTops(in repo: URL) -> [String] {
        var out: [String] = []
        for extra in [["--ignored"], []] {
            guard let r = run(["--literal-pathspecs", "ls-files", "-z", "-o", "--exclude-standard", "--directory"] + extra, in: repo), r.status == 0 else { return [] }
            out += lines(r.out, nul: true)
        }
        var seen = Set<String>()
        return out.map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
            .filter { !$0.isEmpty && $0 != ".git" && !$0.hasPrefix(".git/") && !$0.contains("/.git/") && !$0.hasSuffix("/.git") }
            .filter { seen.insert($0).inserted }
            .sorted { $0.count < $1.count }   // outer paths first
            .reduce(into: [String]()) { tops, p in
                // an ignored folder inside an untracked one (or the reverse) is offered once, as the outer one
                if tops.contains(where: { p.hasPrefix($0 + "/") }) { return }
                tops.append(p)
            }
    }

    /// Every tracked path and every folder above one (case- and Unicode-normalised), for quick lookups.
    public struct TrackedIndex {
        let all: Set<String>
        let unknown: Bool
        /// When git could not be asked, everything counts as tracked (nothing is offered).
        public func contains(_ rel: String) -> Bool { unknown || all.contains(GitData.norm(rel)) }
    }

    static func norm(_ s: String) -> String { s.precomposedStringWithCanonicalMapping.lowercased() }

    public static func trackedIndex(in repo: URL) -> TrackedIndex {
        var all = Set<String>()
        if let r = run(["ls-files", "-z"], in: repo), r.status == 0 {
            for f in lines(r.out, nul: true) {
                var comps = norm(f).split(separator: "/").map(String.init)
                while !comps.isEmpty { all.insert(comps.joined(separator: "/")); comps.removeLast() }
            }
            return TrackedIndex(all: all, unknown: false)
        }
        return TrackedIndex(all: all, unknown: true)
    }

    /// True when git tracks nothing at or below `rel` (checked right before moving). Compared
    /// without regard to letter case or Unicode form, as macOS disks treat names.
    public static func tracksNothing(at rel: String, in repo: URL) -> Bool {
        guard let r = run(["ls-files", "-z"], in: repo), r.status == 0 else { return false }
        func norm(_ s: String) -> String { s.precomposedStringWithCanonicalMapping.lowercased() }
        let want = norm(rel)
        return !lines(r.out, nul: true).contains { let t = norm($0); return t == want || t.hasPrefix(want + "/") }
    }

    public static func isIgnored(_ rel: String, in repo: URL) -> Bool {
        // "./" keeps a name like ":data" a path (check-ignore takes no --literal-pathspecs)
        run(["check-ignore", "-q", "--no-index", "--", "./" + rel], in: repo)?.status == 0
    }

    /// The repository's local exclude file (shared by its worktrees; never committed or pushed).
    static func excludeFile(of repo: URL) -> URL? {
        guard let r = run(["rev-parse", "--git-path", "info/exclude"], in: repo), r.status == 0,
              let p = lines(r.out, nul: false).first else { return nil }
        return p.hasPrefix("/") ? URL(fileURLWithPath: p) : repo.appendingPathComponent(p)
    }

    static let marker = "# AICleaner: ссылка на архив"

    /// Anchored pattern for exactly this path (special characters escaped).
    static func pattern(_ rel: String) -> String {
        var s = ""
        for ch in rel {
            if "*?[\\!#".contains(ch) { s.append("\\") }
            s.append(ch)
        }
        if s.hasSuffix(" ") { s = String(s.dropLast()) + "\\ " }
        return "/" + s
    }

    /// Our lines currently in this repository's exclude file.
    static func ourExcludeLines(in repo: URL) -> Set<String> {
        guard let f = excludeFile(of: repo), let t = try? String(contentsOf: f, encoding: .utf8) else { return [] }
        return ourLines(t)
    }

    /// Our lines in the exclude file (pattern lines right after our marker).
    static func ourLines(_ text: String) -> Set<String> {
        let all = text.components(separatedBy: "\n")
        var out = Set<String>()
        for i in all.indices.dropLast() where all[i] == marker { out.insert(all[i + 1]) }
        return out
    }

    /// Makes sure each path is excluded by one of our lines; returns our lines that now cover them
    /// (new or already there). A file that cannot be read as text is left untouched.
    static func addExcludes(_ rels: [String], in repo: URL) -> (file: String, lines: [String])? {
        let rels = rels.filter { !$0.contains("\n") && !$0.contains("\r") }  // not expressible in an exclude file
        guard !rels.isEmpty, let f = excludeFile(of: repo) else { return nil }
        var text = ""
        if FileManager.default.fileExists(atPath: f.path) {
            guard let t = try? String(contentsOf: f, encoding: .utf8) else { return nil }
            text = t
        }
        let mine = ourLines(text)
        let wanted = rels.map(pattern)
        let new = wanted.filter { !mine.contains($0) }
        guard !new.isEmpty else { return (f.path, wanted) }
        if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
        for l in new { text += marker + "\n" + l + "\n" }
        do {
            try FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Durable.write(Data(text.utf8), to: f)
        } catch { return nil }
        return (f.path, wanted)
    }

    /// Removes exactly these lines of ours (with their marker), nothing else.
    static func removeExcludes(_ lines: [String], file: String) {
        let url = URL(fileURLWithPath: file)
        guard !lines.isEmpty, let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        let drop = Set(lines)
        var out: [String] = []
        let all = text.components(separatedBy: "\n")
        var i = 0
        while i < all.count {
            if all[i] == marker, i + 1 < all.count, drop.contains(all[i + 1]) { i += 2; continue }
            out.append(all[i]); i += 1
        }
        try? Durable.write(Data(out.joined(separator: "\n").utf8), to: url)
    }
}
