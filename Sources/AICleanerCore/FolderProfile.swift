import Foundation

/// What the AI sees inside a folder, so it can judge whether the folder can go: names and counts only,
/// never file contents. Built locally with a bounded walk (huge folders are sampled, never read whole).
public struct FolderProfile: Codable, Sendable, Equatable {
    /// Direct children (folders end with "/"), at most `maxNames`, hidden ones included.
    public var topEntries: [String]
    /// How many direct children there are in total.
    public var topEntryCount: Int
    /// File extensions inside (any depth), most frequent first: "pdf:12". "(без расширения)" for none.
    public var extensions: [String]
    /// Recognised markers found at any depth ≤ 3: project files ("package.json"), folders that tools
    /// recreate ("node_modules/"), version control (".git/"), secrets (".env", "*.pem").
    public var markers: [String]
    /// Days since the newest change of any file inside (nil when nothing could be read).
    public var newestChangeDays: Int?
    /// Days since the oldest change inside.
    public var oldestChangeDays: Int?
    /// The walk stopped early: the numbers above describe only a sample.
    public var sampled: Bool
    /// Project files next to the folder ("package.json", "uv.lock"): what a tool-made folder is rebuilt from.
    public var siblingProjectFiles: [String] = []

    public static let maxNames = 30
    public static let maxWalk = 25_000

    /// Folders that a build tool / package manager recreates from the project's own files.
    public static let regenerableDirs: Set<String> = [
        "node_modules", ".venv", "venv", "env", "__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache", ".tox",
        ".nox", "build", "dist", "target", ".next", ".nuxt", ".svelte-kit", ".gradle", "DerivedData", "Pods", ".build",
        ".cache", ".parcel-cache", ".turbo", "coverage", ".angular", "bower_components", ".dart_tool", ".expo",
        ".terraform", "vendor", "out", "obj", "bin", ".swiftpm", "Carthage",
    ]
    /// Files that say "this is the source of a project": the folder is somebody's work.
    public static let projectFiles: Set<String> = [
        "package.json", "package-lock.json", "yarn.lock", "pnpm-lock.yaml", "bun.lockb", "Cargo.toml", "Cargo.lock",
        "go.mod", "pyproject.toml", "requirements.txt", "setup.py", "Pipfile", "poetry.lock", "uv.lock", "Gemfile",
        "pom.xml", "build.gradle", "build.gradle.kts", "Package.swift", "Podfile", "Makefile", "CMakeLists.txt",
        "Dockerfile", "docker-compose.yml", "composer.json", "mix.exs", "pubspec.yaml", "README.md", "CLAUDE.md",
        "AGENTS.md",
    ]
    /// Heavy tool-made folders whose insides are never worth walking (generic names like build/ or bin/ are walked).
    public static let skipInside: Set<String> = [
        "node_modules", ".venv", "venv", "__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache", ".tox", ".nox",
        ".next", ".nuxt", ".gradle", "DerivedData", "Pods", ".build", ".parcel-cache", ".turbo", "bower_components",
        ".dart_tool", ".terraform", ".swiftpm",
    ]
    static let projectExts: Set<String> = ["xcodeproj", "xcworkspace", "sln", "csproj", "ipynb"]
    static let secretNames: Set<String> = [".env", ".env.local", ".env.production", "id_rsa", "id_ed25519", ".netrc", "credentials.json"]
    static let secretExts: Set<String> = ["pem", "key", "p12", "pfx", "keychain", "keychain-db", "kdbx", "ovpn", "mobileprovision"]
    static let vcsDirs: Set<String> = [".git", ".hg", ".svn"]

    public init(topEntries: [String], topEntryCount: Int, extensions: [String], markers: [String],
                newestChangeDays: Int?, oldestChangeDays: Int?, sampled: Bool) {
        self.topEntries = topEntries
        self.topEntryCount = topEntryCount
        self.extensions = extensions
        self.markers = markers
        self.newestChangeDays = newestChangeDays
        self.oldestChangeDays = oldestChangeDays
        self.sampled = sampled
    }

    /// Profile of `dir`, or nil if it is not a readable folder. Symlinks are listed, never followed.
    public static func build(_ dir: URL, now: Date = Date(), maxWalk: Int = maxWalk) -> FolderProfile? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue,
              let children = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [])
        else { return nil }

        func isRealDir(_ u: URL) -> Bool {
            let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return v?.isDirectory == true && v?.isSymbolicLink != true
        }
        let sorted = children.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        let names = sorted.filter { $0.lastPathComponent != ".DS_Store" }
            .map { $0.lastPathComponent + (isRealDir($0) ? "/" : "") }

        var exts: [String: Int] = [:]
        var markers: [String: Int] = [:]
        var newest: Date?
        var oldest: Date?
        var walked = 0
        var sampled = false
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        let base = dir.standardizedFileURL.pathComponents.count

        func mark(_ m: String) { markers[m, default: 0] += 1 }

        if let e = fm.enumerator(at: dir, includingPropertiesForKeys: keys, options: [], errorHandler: { _, _ in true }) {
            for case let u as URL in e {
                walked += 1
                if walked > maxWalk { sampled = true; break }
                let name = u.lastPathComponent
                if name == ".DS_Store" { continue }
                let v = try? u.resourceValues(forKeys: Set(keys))
                let depth = u.standardizedFileURL.pathComponents.count - base
                let folder = v?.isDirectory == true && v?.isSymbolicLink != true
                if folder {
                    if depth <= 3 {
                        if vcsDirs.contains(name) { mark(name + "/") }
                        else if regenerableDirs.contains(name) { mark(name + "/") }
                        else if projectExts.contains((name as NSString).pathExtension.lowercased()) { mark("*." + (name as NSString).pathExtension.lowercased()) }
                    }
                    // their insides say nothing new and can be huge: count the folder, skip the rest
                    if vcsDirs.contains(name) || skipInside.contains(name) { e.skipDescendants() }
                    continue
                }
                let ext = (name as NSString).pathExtension.lowercased()
                exts[ext.isEmpty ? tr("(без расширения)", "(no extension)") : ext, default: 0] += 1
                if depth <= 3 {
                    if projectFiles.contains(name) { mark(name) }
                    if projectExts.contains(ext) { mark("*." + ext) }
                    if secretNames.contains(name) { mark(name) }
                    if secretExts.contains(ext) { mark("*." + ext) }
                }
                if let m = v?.contentModificationDate {
                    newest = max(newest ?? m, m)
                    oldest = min(oldest ?? m, m)
                }
            }
        }
        func days(_ d: Date?) -> Int? { d.map { max(0, Int(now.timeIntervalSince($0) / 86_400)) } }
        let siblings = ((try? fm.contentsOfDirectory(atPath: dir.deletingLastPathComponent().path)) ?? [])
            .filter { projectFiles.contains($0) || $0.hasPrefix("requirements") && $0.hasSuffix(".txt")
                      || projectExts.contains(($0 as NSString).pathExtension.lowercased()) }
            .sorted()
        var profile = FolderProfile(
            topEntries: Array(names.prefix(maxNames)) + (names.count > maxNames ? [tr("… ещё \(names.count - maxNames)", "… \(names.count - maxNames) more")] : []),
            topEntryCount: names.count,
            extensions: exts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(12).map { "\($0.key):\($0.value)" },
            markers: markers.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { markers[$0]! > 1 ? "\($0) ×\(markers[$0]!)" : $0 },
            newestChangeDays: days(newest), oldestChangeDays: days(oldest), sampled: sampled)
        profile.siblingProjectFiles = Array(siblings.prefix(20))
        return profile
    }
}

/// Path shown to the AI: relative to the home folder ("~/Downloads/x"), so the account name never leaves
/// the Mac; outside home only the last three components.
public func aiPath(_ path: String, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String {
    let p = URL(fileURLWithPath: path).standardizedFileURL.path
    let h = URL(fileURLWithPath: home).standardizedFileURL.path
    if p == h { return "~" }
    if p.hasPrefix(h + "/") { return "~/" + p.dropFirst(h.count + 1) }
    let comps = URL(fileURLWithPath: p).pathComponents.filter { $0 != "/" }
    return "…/" + comps.suffix(3).joined(separator: "/")
}
