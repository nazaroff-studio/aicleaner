import CryptoKit
import Foundation
import XCTest

@testable import AICleanerCore

let day: TimeInterval = 86_400

func makeItem(_ name: String, idle: Int, size: Int64 = 1000, dir: Bool = false, uses: Int? = nil,
              protected: String? = nil, now: Date) -> FileItem {
    FileItem(path: "/tmp/fake/\(name)", name: name, isDirectory: dir, isPackage: false, size: size, fileCount: 1,
             created: now.addingTimeInterval(-Double(idle) * day), modified: now.addingTimeInterval(-Double(idle) * day),
             accessed: nil, added: nil, lastUsed: nil, useCount: uses,
             lastActivity: now.addingTimeInterval(-Double(idle) * day), protectedReason: protected)
}

final class ScorerTests: XCTestCase {
    let now = Date()

    func verdict(_ item: FileItem, feedback: Feedback = Feedback(), dups: [String: String] = [:]) -> Assessment {
        Scorer(feedback: feedback, now: now).assess([item], duplicateOf: dups)[0]
    }

    func testOldInstallerGoesToQuarantine() {
        let a = verdict(makeItem("Zoom.dmg", idle: 45, now: now))
        XCTAssertEqual(a.category, .installer)
        XCTAssertEqual(a.verdict, .quarantine)
    }

    func testRecentFileIsKept() {
        XCTAssertEqual(verdict(makeItem("report.pdf", idle: 10, now: now)).verdict, .keep)
        XCTAssertEqual(verdict(makeItem("Zoom.dmg", idle: 10, now: now)).verdict, .keep)
    }

    func testDocumentsNeedLongerIdle() {
        XCTAssertEqual(verdict(makeItem("contract.pdf", idle: 120, now: now)).verdict, .keep)
        XCTAssertEqual(verdict(makeItem("contract.pdf", idle: 200, now: now)).verdict, .review)
        XCTAssertEqual(verdict(makeItem("contract.pdf", idle: 400, now: now)).verdict, .review, "rules never move documents alone")
    }

    func testRulesAloneMoveOnlyObviousJunk() {
        let r = Scorer(now: now).assess([
            makeItem("Юридическое", idle: 300, dir: true, now: now),
            makeItem("Снимок экрана 2025.png", idle: 300, now: now),
            makeItem("backup.zip", idle: 300, now: now),
            makeItem("Unpacked.zip", idle: 300, now: now),
            makeItem("Unpacked", idle: 300, dir: true, now: now),
        ])
        XCTAssertEqual(r.map(\.verdict), [.review, .quarantine, .review, .quarantine, .review])
    }

    func testAIPromotesReviewOnlyPastThreshold() {
        var list = Scorer(now: now).assess([makeItem("Юридическое", idle: 300, dir: true, now: now)])
        let (_, ids) = AdvisorMerge.inputs(for: list, now: now)
        AdvisorMerge.apply([Advice(id: 1, verdict: "quarantine", reason: "старая выгрузка")], to: &list, ids: ids)
        XCTAssertEqual(list[0].verdict, .quarantine)
    }

    func testProtectedNeverQuarantined() {
        let a = verdict(makeItem("photos", idle: 999, protected: "медиатека", now: now))
        XCTAssertEqual(a.verdict, .protected)
    }

    func testFrequentlyOpenedIsDowngraded() {
        XCTAssertNotEqual(verdict(makeItem("notes.txt", idle: 200, uses: 25, now: now)).verdict, .quarantine)
    }

    func testRestoreFeedbackLowersScore() {
        var fb = Feedback()
        fb.recordRestore(name: "a.dmg", category: .installer)
        fb.recordRestore(name: "b.dmg", category: .installer)
        let plain = verdict(makeItem("c.dmg", idle: 40, now: now))
        let learned = verdict(makeItem("c.dmg", idle: 40, now: now), feedback: fb)
        XCTAssertEqual(plain.verdict, .quarantine)
        XCTAssertLessThan(learned.score, plain.score)
        XCTAssertNotEqual(learned.verdict, .quarantine)
    }

    func testKeptDuplicateNeverLeavesWithItsCopies() {
        let a = makeItem("photo.jpg", idle: 200, now: now)
        let b = makeItem("photo copy.jpg", idle: 200, now: now)
        let r = Scorer(now: now).assess([a, b], duplicateOf: [b.path: "photo.jpg"])
        XCTAssertEqual(r[0].verdict, .review)
        XCTAssertEqual(r[1].verdict, .quarantine)
    }

    func testScreenshotNeedsImageFileAndEncryptedDmgIsPrivate() throws {
        XCTAssertEqual(Scorer.category(of: makeItem("Снимок экрана 2025.png", idle: 1, now: now)), .screenshot)
        XCTAssertEqual(Scorer.category(of: makeItem("Screenshot notes.pdf", idle: 1, now: now)), .document)
        XCTAssertEqual(Scorer.category(of: makeItem("Screenshots", idle: 1, dir: true, now: now)), .folder)
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("enc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let vault = dir.appendingPathComponent("vault.dmg")
        try Data("encrcdsa-----".utf8).write(to: vault)
        let item = FileItem(path: vault.path, name: "vault.dmg", isDirectory: false, isPackage: false, size: 10,
                            fileCount: 1, created: nil, modified: nil, accessed: nil, added: nil, lastUsed: nil,
                            useCount: nil, lastActivity: now.addingTimeInterval(-400 * day), protectedReason: nil)
        XCTAssertEqual(Scorer.category(of: item), .document)
        XCTAssertNotEqual(Scorer(now: now).assess([item])[0].verdict, .quarantine)
    }

    func testDuplicateUsesShortThreshold() {
        let item = makeItem("photo copy.jpg", idle: 20, now: now)
        XCTAssertEqual(verdict(item).verdict, .keep)
        XCTAssertEqual(verdict(item, dups: [item.path: "photo.jpg"]).verdict, .quarantine)
    }
}

final class AdvisorTests: XCTestCase {
    func testMergeRules() {
        let now = Date()
        var list = Scorer(now: now).assess([
            makeItem("old.dmg", idle: 60, now: now),      // quarantine by rules
            makeItem("fresh.txt", idle: 5, now: now),     // keep by rules
            makeItem("lib", idle: 500, protected: "x", now: now),
            makeItem("passport.pdf", idle: 400, now: now),
        ])
        let (inputs, ids) = AdvisorMerge.inputs(for: list, now: now)
        XCTAssertEqual(inputs.count, 3, "protected items are never sent to the AI")
        let advice = [
            Advice(id: 1, verdict: "keep", reason: "нужен"),           // AI may veto
            Advice(id: 2, verdict: "quarantine", reason: "мусор"),     // but not promote a fresh file
            Advice(id: 3, verdict: "review", reason: "личный документ"),
        ]
        AdvisorMerge.apply(advice, to: &list, ids: ids)
        XCTAssertEqual(list[0].verdict, .keep)
        XCTAssertEqual(list[1].verdict, .keep)
        XCTAssertEqual(list[2].verdict, .protected)
        XCTAssertEqual(list[3].verdict, .review)
        XCTAssertEqual(list[3].aiReason, "личный документ")
    }

    func testOldConfigStillLoads() throws {
        let old = #"{"quarantineRoot":"/x","retentionDays":90,"policy":{"minIdleDays":45}}"#
        let c = try JSONCoding.decoder.decode(Config.self, from: Data(old.utf8))
        XCTAssertEqual(c.policy.minIdleDays, 45)
        XCTAssertTrue(c.policy.rulesMoveOnlyObviousJunk)
    }

    func testAICannotOverrideProtectiveSignals() {
        let now = Date()
        let keeper = makeItem("photo.jpg", idle: 300, now: now)
        let copy = makeItem("photo copy.jpg", idle: 300, now: now)
        let popular = makeItem("plan.docx", idle: 400, uses: 30, now: now)
        var incomplete = makeItem("Big", idle: 400, dir: true, now: now)
        incomplete.activityIncomplete = true
        var list = Scorer(now: now).assess([keeper, copy, popular, incomplete], duplicateOf: [copy.path: "photo.jpg"])
        let (inputs, ids) = AdvisorMerge.inputs(for: list, now: now)
        AdvisorMerge.apply(inputs.map { Advice(id: $0.id, verdict: "quarantine", reason: "мусор") }, to: &list, ids: ids)
        XCTAssertEqual(list[0].verdict, .review, "kept duplicate stays")
        XCTAssertEqual(list[1].verdict, .quarantine)
        XCTAssertNotEqual(list[2].verdict, .quarantine, "often opened")
        XCTAssertNotEqual(list[3].verdict, .quarantine, "activity unknown")
        XCTAssertNil(list[0].aiReason, "overruled AI reason is not shown as the verdict's reason")
    }

    func testDuplicateAdviceTakesSafest() {
        let now = Date()
        var list = Scorer(now: now).assess([makeItem("Old", idle: 400, dir: true, now: now)])
        let (_, ids) = AdvisorMerge.inputs(for: list, now: now)
        AdvisorMerge.apply([Advice(id: 1, verdict: "quarantine", reason: "a"), Advice(id: 1, verdict: "keep", reason: "b")],
                           to: &list, ids: ids)
        XCTAssertEqual(list[0].verdict, .keep)
    }

    func testDefaultSelectionWithLinks() {
        let now = Date()
        let keeper = makeItem("photo.jpg", idle: 300, now: now)
        let copy = makeItem("photo copy.jpg", idle: 300, now: now)
        let list = Scorer(now: now).assess([
            makeItem("Old.dmg", idle: 60, now: now),                 // obvious junk
            makeItem("Юридическое", idle: 300, dir: true, now: now), // personal, idle → with links
            makeItem("plan.docx", idle: 400, uses: 30, now: now),    // often opened → never pre-ticked
            makeItem("fresh.txt", idle: 3, now: now),                // fresh → never
            keeper, copy,
        ], duplicateOf: [copy.path: "photo.jpg"])
        let names = { (s: Set<String>) in Set(list.filter { s.contains($0.item.path) }.map(\.item.name)) }
        XCTAssertEqual(names(Cleaner.defaultSelection(list, withLinks: false)), ["Old.dmg", "photo copy.jpg"])
        XCTAssertEqual(names(Cleaner.defaultSelection(list, withLinks: true)), ["Old.dmg", "photo copy.jpg", "Юридическое", "photo.jpg"],
                       "with links the kept copy goes too (reachable via its link)")
    }

    func testReviewMeansPastThresholdAndIsPreTickedWithLinks() {
        let now = Date()
        let list = Scorer(now: now).assess([
            makeItem("Horizon Alpha Blueprint.pdf", idle: 190, now: now),  // document past 180
            makeItem("Аналитика встреч прогноз.xlsx", idle: 177, now: now), // not yet
        ])
        XCTAssertEqual(list.map(\.verdict), [.review, .keep])
        XCTAssertTrue(list[1].reasons.joined().contains("через 3 дн."))
        let ticked = Cleaner.defaultSelection(list, withLinks: true)
        XCTAssertEqual(ticked, [list[0].item.path])
    }

    func testParseResponse() throws {
        let ok = #"{"stop_reason":"end_turn","content":[{"type":"thinking","thinking":""},{"type":"text","text":"{\"items\":[{\"id\":1,\"verdict\":\"review\",\"reason\":\"скан\"}]}"}]}"#
        let items = try ClaudeAdvisor.parse(Data(ok.utf8))
        XCTAssertEqual(items.first?.verdict, "review")
        let refusal = #"{"stop_reason":"refusal","content":[]}"#
        XCTAssertThrowsError(try ClaudeAdvisor.parse(Data(refusal.utf8)))
    }
}

func residentMB() -> Double {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) }
    }
    return kr == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : -1
}

final class MemoryTests: XCTestCase {
    /// Regression: hashing on a background thread (as the app does) must not keep every 4 MB chunk alive.
    /// The app reached 61 GB while quarantining 8 GB.
    func testHashingLargeFilesOnBackgroundThreadStaysFlat() async throws {
        let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("big-\(UUID().uuidString).bin")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let h = try FileHandle(forWritingTo: file)
        try h.truncate(atOffset: 2 << 30)  // 2 GB sparse: reads are real but cost no disk
        try h.close()
        defer { try? FileManager.default.removeItem(at: file) }
        let before = residentMB()
        let peak = try await Task.detached { () -> Double in
            _ = try Hashing.treeHash(file)
            return residentMB()
        }.value
        XCTAssertLessThan(peak - before, 300, "memory grew by \(Int(peak - before)) MB while hashing 2 GB")
    }
}

/// Works in a temp folder; never touches real user files.
@discardableResult
func gitRun(_ args: [String], in dir: URL) throws -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    p.arguments = ["-C", dir.path, "-c", "user.email=t@t", "-c", "user.name=t", "-c", "commit.gpgsign=false"] + args
    let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
    try p.run(); p.waitUntilExit()
    return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
}

/// A real project: committed code, an executable script, a symlink, history, uncommitted and untracked work.
func makeGitProject(in parent: URL, name: String = "proj") throws -> URL {
    let fm = FileManager.default
    let repo = parent.appendingPathComponent(name)
    try fm.createDirectory(at: repo.appendingPathComponent("src"), withIntermediateDirectories: true)
    try Data("print(1)\n".utf8).write(to: repo.appendingPathComponent("src/main.py"))
    try Data("#!/bin/sh\necho hi\n".utf8).write(to: repo.appendingPathComponent("run.sh"))
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: repo.appendingPathComponent("run.sh").path)
    try fm.createSymbolicLink(atPath: repo.appendingPathComponent("main-link").path, withDestinationPath: "src/main.py")
    try gitRun(["init", "-q", "-b", "main"], in: repo)
    try gitRun(["add", "."], in: repo)
    try gitRun(["commit", "-q", "-m", "first"], in: repo)
    try Data("print(2)\n".utf8).write(to: repo.appendingPathComponent("src/main.py"))
    try gitRun(["commit", "-qam", "second"], in: repo)
    try Data("print(3)\n".utf8).write(to: repo.appendingPathComponent("src/main.py"))   // uncommitted
    try Data("todo".utf8).write(to: repo.appendingPathComponent("notes.txt"))           // untracked
    return repo
}

struct GitState: Equatable {
    let head: String, status: String, log: String, fsckOK: Bool
    init(_ repo: URL) throws {
        head = try gitRun(["rev-parse", "HEAD"], in: repo)
        status = try gitRun(["status", "--porcelain"], in: repo)
        log = try gitRun(["log", "--format=%H %s", "--all"], in: repo)
        let fsck = try gitRun(["fsck", "--full", "--no-progress"], in: repo)
        let inside = try gitRun(["rev-parse", "--is-inside-work-tree"], in: repo)
        fsckOK = !fsck.contains("error") && inside.hasPrefix("true")
    }
}

class SandboxTestCase: XCTestCase {
    var base: URL!
    var source: URL!
    let fm = FileManager.default

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath()
            .appendingPathComponent("aiclean-test-\(UUID().uuidString)")
        source = base.appendingPathComponent("Source")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        setenv("AICLEANER_HOME", base.appendingPathComponent("home").path, 1)
        Safety.recentlyWritten = 0  // test files are all brand new
    }

    override func tearDownWithError() throws {
        Safety.recentlyWritten = 3 * 3600
        try? fm.removeItem(at: base)
    }

    @discardableResult
    func write(_ rel: String, _ text: String, in dir: URL? = nil) throws -> URL {
        let u = (dir ?? source).appendingPathComponent(rel)
        try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: u)
        return u
    }

    func setXattr(_ url: URL, _ name: String, _ value: String) {
        let d = Data(value.utf8)
        _ = d.withUnsafeBytes { setxattr(url.path, name, $0.baseAddress, d.count, 0, 0) }
    }

    func getXattr(_ url: URL, _ name: String) -> String? {
        let len = getxattr(url.path, name, nil, 0, 0, 0)
        guard len >= 0 else { return nil }
        var d = Data(count: len)
        _ = d.withUnsafeMutableBytes { getxattr(url.path, name, $0.baseAddress, len, 0, 0) }
        return String(data: d, encoding: .utf8)
    }

    func assessAll(now: Date = Date().addingTimeInterval(400 * day)) throws -> [Assessment] {
        let items = try Scanner().scan(root: source)
        return Scorer(now: now).assess(items)
    }

    func roundTrip(quarantineRoot: URL, expectCopy: Bool) throws {
        let file = try write("Установщик Zoom.dmg", "dmg-bytes")
        setXattr(file, "com.apple.quarantine", "0083;5f000000;Safari;")
        try fm.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
        try write("Проект/a.txt", "AAA")
        try write("Проект/sub/b.txt", "BBB")
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: source.appendingPathComponent("Проект/a.txt").path)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: source.appendingPathComponent("Проект/sub/b.txt").path)
        try write("weird:name?.txt", "x")
        let dirHashBefore = try Hashing.treeHash(source.appendingPathComponent("Проект"))

        let config = Config(quarantineRoot: quarantineRoot.path, retentionDays: 30)
        let store = QuarantineStore(config: config)
        let all = try assessAll()
        XCTAssertEqual(all.first { $0.item.name == "Проект" }?.verdict, .review, "own folders are not moved by rules")
        let list = all.filter { $0.verdict != .protected }  // store test: send everything movable
        XCTAssertEqual(list.count, 3)

        let (dir, m) = try store.quarantine(list, sourceRoot: source)
        XCTAssertEqual(m.items.filter { $0.status == .quarantined }.count, 3, "\(m.items.map { $0.note ?? "" })")
        XCTAssertFalse(fm.fileExists(atPath: file.path), "original must be gone")
        XCTAssertFalse(fm.fileExists(atPath: source.appendingPathComponent("Проект").path))
        XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent("manifest.json").path))
        XCTAssertEqual(m.items.allSatisfy { $0.contentHash != nil }, expectCopy)
        let folderItem = try XCTUnwrap(m.items.first { $0.name == "Проект" })
        XCTAssertNil(folderItem.treeModes, "per-file permissions are kept out of the manifest")
        let modesFile = try XCTUnwrap(folderItem.treeModesFile)
        XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent(modesFile).path))
        XCTAssertEqual(try store.search("zoom").count, 1)

        // the item reappears in the source folder before restore → restore must not overwrite it
        try write("weird:name?.txt", "new version")

        var fb = Feedback()
        let restored = try store.restore(batchId: m.batchId, feedback: &fb)
        XCTAssertEqual(restored.count, 3)
        XCTAssertEqual(try String(contentsOf: file), "dmg-bytes")
        XCTAssertEqual(getXattr(file, "com.apple.quarantine"), "0083;5f000000;Safari;", "Gatekeeper flag kept")
        let perms = try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o640)
        XCTAssertEqual(try Hashing.treeHash(source.appendingPathComponent("Проект")), dirHashBefore)
        func mode(_ rel: String) throws -> Int? {
            try fm.attributesOfItem(atPath: source.appendingPathComponent(rel).path)[.posixPermissions] as? Int
        }
        XCTAssertEqual(try mode("Проект/a.txt"), 0o644, "nested permissions restored")
        XCTAssertEqual(try mode("Проект/sub/b.txt"), 0o600)
        XCTAssertFalse(fm.fileExists(atPath: dir.appendingPathComponent(modesFile).path), "removed once restored")
        // RawFS, not FileManager: Foundation hides "._*" names and would make this check blind.
        let leftovers = RawFS.walk(source).filter { ($0 as NSString).lastPathComponent.hasPrefix("._") }
        XCTAssertEqual(leftovers, [], "no AppleDouble artefacts after restore")
        XCTAssertEqual(try String(contentsOf: source.appendingPathComponent("weird:name?.txt")), "new version")
        XCTAssertTrue(fm.fileExists(atPath: source.appendingPathComponent("weird:name? (восстановлено).txt").path))
        XCTAssertEqual(fb.restoredByCategory["installer"], 1)
        XCTAssertTrue(try store.batches()[0].manifest.items.allSatisfy { $0.status == .restored })
    }
}

final class QuarantineSameDiskTests: SandboxTestCase {
    func testRoundTripOnSameDisk() throws {
        try roundTrip(quarantineRoot: base.appendingPathComponent("Quarantine"), expectCopy: false)
    }

    func testProtectedItemsAreDetected() throws {
        try write("repo/.git/HEAD", "ref")
        try write("repo/main.swift", "x")
        try fm.createSymbolicLink(at: source.appendingPathComponent("link"), withDestinationURL: base)
        try fm.createDirectory(at: source.appendingPathComponent("My.photoslibrary"), withIntermediateDirectories: true)
        let byName = Dictionary(uniqueKeysWithValues: try assessAll().map { ($0.item.name, $0) })
        XCTAssertEqual(byName["repo"]?.verdict, .protected)
        XCTAssertEqual(byName["link"]?.verdict, .protected)
        XCTAssertEqual(byName["My.photoslibrary"]?.verdict, .protected)
        let store = QuarantineStore(config: Config(quarantineRoot: base.appendingPathComponent("Q").path))
        XCTAssertThrowsError(try store.quarantine([byName["repo"]!], sourceRoot: source))
        XCTAssertTrue(fm.fileExists(atPath: source.appendingPathComponent("repo/main.swift").path))
    }

    func testAllRepositoryKindsAreProtected() throws {
        try write("Hg/.hg/store", "x")
        try write("Svn/.svn/wc.db", "x")
        try write("Bare.git/HEAD", "ref: refs/heads/main")
        try fm.createDirectory(at: source.appendingPathComponent("Bare.git/objects"), withIntermediateDirectories: true)
        try fm.createDirectory(at: source.appendingPathComponent("Bare.git/refs"), withIntermediateDirectories: true)
        try write("Nested/inner/.git/HEAD", "x")
        var list = try assessAll()
        XCTAssertEqual(Set(list.filter { $0.verdict == .protected }.map(\.item.name)), ["Hg", "Svn", "Bare.git"])
        let nested = try XCTUnwrap(list.first { $0.item.name == "Nested" })
        XCTAssertEqual(nested.category, .project, "a folder holding a repository moves whole, like a project")
        XCTAssertFalse(nested.aiMayPromote)
        let (_, ids) = AdvisorMerge.inputs(for: list)
        XCTAssertEqual(ids.count, 1, "only the folder with a repository inside goes to the AI")
        AdvisorMerge.apply([Advice(id: 1, verdict: "quarantine", reason: "x")], to: &list, ids: ids)
        XCTAssertTrue(list.filter { $0.item.name != "Nested" }.allSatisfy { $0.verdict == .protected })
        XCTAssertNotEqual(list.first { $0.item.name == "Nested" }?.verdict, .quarantine, "the AI cannot tick it")
    }

    func testRestoreNeverChmodsThroughSymlinks() throws {
        let secret = base.appendingPathComponent("secret.key")
        try Data("k".utf8).write(to: secret)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: secret.path)
        try write("Unpacked/a.txt", "a")
        try fm.createSymbolicLink(atPath: source.appendingPathComponent("Unpacked/link").path, withDestinationPath: secret.path)
        let store = QuarantineStore(config: Config(quarantineRoot: base.appendingPathComponent("Q").path))
        let (_, m) = try store.quarantine(try assessAll().filter { $0.verdict != .protected }, sourceRoot: source)
        var fb = Feedback()
        _ = try store.restore(batchId: m.batchId, feedback: &fb)
        XCTAssertEqual(try fm.attributesOfItem(atPath: secret.path)[.posixPermissions] as? Int, 0o600)
    }

    func testRootInsideRepositoryIsRefused() throws {
        try write("proj/.git/HEAD", "ref")
        try write("proj/src/a.swift", "x")
        XCTAssertThrowsError(try Scanner().scan(root: source.appendingPathComponent("proj")))
        XCTAssertThrowsError(try Scanner().scan(root: source.appendingPathComponent("proj/src")))
    }

    func testVerifiedCopyIsNeverDiscardedByRecovery() throws {
        let q = base.appendingPathComponent("Q")
        let store = QuarantineStore(config: Config(quarantineRoot: q.path))
        try write("a.dmg", "payload")
        let (dir, m0) = try store.quarantine(try assessAll().filter { $0.verdict == .quarantine }, sourceRoot: source)
        // Crash after verification while the original was being deleted: both exist, status .verified.
        try write("a.dmg", "partial leftover")
        var m = m0
        m.items[0].status = .verified
        m.items[0].contentHash = try Hashing.treeHash(dir.appendingPathComponent(m.items[0].storedRelPath))
        try AppFiles.save(m, to: dir.appendingPathComponent("manifest.json"))
        _ = try store.recover()
        let after = try store.batches()[0].manifest.items[0]
        XCTAssertEqual(after.status, .quarantined)
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent(after.storedRelPath)), "payload")
        XCTAssertEqual(try String(contentsOf: source.appendingPathComponent("a.dmg")), "partial leftover")
    }

    func testSecondProcessIsLockedOut() throws {
        let store = QuarantineStore(config: Config(quarantineRoot: base.appendingPathComponent("Q").path))
        try write("a.dmg", "a")
        let list = try assessAll().filter { $0.verdict == .quarantine }
        try fm.createDirectory(at: AppFiles.supportDir, withIntermediateDirectories: true)
        let fd = open(AppFiles.supportDir.appendingPathComponent("aiclean.lock").path, O_CREAT | O_RDWR, 0o644)
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        XCTAssertThrowsError(try store.quarantine(list, sourceRoot: source))
        XCTAssertTrue(fm.fileExists(atPath: source.appendingPathComponent("a.dmg").path))
        flock(fd, LOCK_UN); close(fd)
        XCTAssertNoThrow(try store.quarantine(list, sourceRoot: source))
    }

    func testRestoreNeverDeletesWhatIsAtTheOriginalPath() throws {
        let store = QuarantineStore(config: Config(quarantineRoot: base.appendingPathComponent("Q").path))
        try write("report.dmg", "old")
        let (_, m) = try store.quarantine(try assessAll().filter { $0.verdict == .quarantine }, sourceRoot: source)
        let link = source.appendingPathComponent("report.dmg")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "/nonexistent/target")  // dangling
        var fb = Feedback()
        let done = try store.restore(batchId: m.batchId, feedback: &fb)
        XCTAssertEqual(done.first.map { URL(fileURLWithPath: $0.restoredTo!).lastPathComponent }, "report (восстановлено).dmg")
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), "/nonexistent/target")
    }

    func testPurgeDeletesExactlyTheConfirmedList() throws {
        let store = QuarantineStore(config: Config(quarantineRoot: base.appendingPathComponent("Q").path, retentionDays: 30))
        try write("a.dmg", "a")
        try write("b.dmg", "b")
        let (_, m) = try store.quarantine(try assessAll().filter { $0.verdict == .quarantine }, sourceRoot: source)
        let later = Date().addingTimeInterval(31 * day)
        let due = try store.duePurge(now: later)
        XCTAssertEqual(due.count, 2)
        var fb = Feedback()
        _ = try store.restore(batchId: m.batchId, itemIds: [1], feedback: &fb)  // changed after confirmation
        let gone = try store.purge(due, now: later)
        XCTAssertEqual(gone.map { $0.item.id }, [2])
        XCTAssertTrue(fm.fileExists(atPath: source.appendingPathComponent("a.dmg").path))
    }

    func testRevalidateDropsWhatChangedSinceTheScan() throws {
        try write("a.dmg", "a")
        try write("b.dmg", "b")
        try write("c.dmg", "c")
        let seen = try assessAll()
        try write("b.dmg", "b was edited after the scan")
        try fm.removeItem(at: source.appendingPathComponent("c.dmg"))
        let (fresh, skipped) = try Cleaner.revalidate(seen, root: source)
        XCTAssertEqual(fresh.map(\.item.name), ["a.dmg"])
        XCTAssertEqual(skipped.count, 2)
    }

    // MARK: offloaded items (alias left at the original place)

    func offload(_ names: [String: String]) throws -> (QuarantineStore, URL, Manifest) {
        for (n, text) in names { try write(n, text) }
        let store = QuarantineStore(config: Config(quarantineRoot: base.appendingPathComponent("Q").path, retentionDays: 30))
        let list = try assessAll().filter { $0.verdict != .protected }
        let (dir, m) = try store.quarantine(list, sourceRoot: source, leaveAlias: { _ in true })
        return (store, dir, m)
    }

    func testOffloadLeavesSearchableAliasThatOpensTheQuarantinedCopy() throws {
        let (_, dir, m) = try offload(["Проект.dmg": "v1"])
        let e = m.items[0]
        let original = source.appendingPathComponent("Проект.dmg")
        let stored = dir.appendingPathComponent(e.storedRelPath)
        let beside = source.appendingPathComponent("Проект.dmg (архив)")
        XCTAssertEqual(e.status, .quarantined)
        XCTAssertEqual(e.symlinkPath, e.originalPath, "symbolic link takes the original name")
        XCTAssertEqual(e.aliasPath, e.originalPath + " (архив)", "Finder alias sits next to it")
        XCTAssertEqual(try String(contentsOf: original), "v1", "the original path still reads the file (Terminal, IDEs)")
        XCTAssertTrue(QuarantineStore.isOurAlias(beside, pointingTo: stored))
        let resolved = try URL(resolvingAliasFileAt: beside, options: [.withoutUI])
        XCTAssertEqual(try String(contentsOf: resolved), "v1", "opening the alias opens the archived copy")
        let rescanned = try Scanner().scan(root: source)
        XCTAssertEqual(rescanned.count, 2)
        XCTAssertTrue(rescanned.allSatisfy { $0.protectedReason != nil }, "links are never archived again")
    }

    func testOffloadedFolderGetsAliasAndComesBack() throws {
        try write("Проект/src/main.swift", "print(1)")
        let (store, dir, m) = try offload([:])
        let original = source.appendingPathComponent("Проект")
        let stored = dir.appendingPathComponent(m.items[0].storedRelPath)
        XCTAssertNil(m.items[0].note)
        XCTAssertTrue(QuarantineStore.isOurAlias(source.appendingPathComponent("Проект (архив)"), pointingTo: stored), "a folder leaves an alias too")
        // `cd Проект` and an IDE keep working through the symbolic link
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: original.appendingPathComponent("src").path), ["main.swift"])
        XCTAssertEqual(try String(contentsOf: original.appendingPathComponent("src/main.swift")), "print(1)")
        var fb = Feedback()
        _ = try store.restore(batchId: m.batchId, feedback: &fb)
        XCTAssertNil(try? fm.destinationOfSymbolicLink(atPath: original.path), "a real folder again")
        XCTAssertEqual(try String(contentsOf: original.appendingPathComponent("src/main.swift")), "print(1)")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: source.path), ["Проект"], "the alias next to it is gone too")
    }

    func testRestoreReplacesAliasAndKeepsEditsMadeThroughIt() throws {
        let (store, dir, m) = try offload(["Отчёт.dmg": "v1"])
        let stored = dir.appendingPathComponent(m.items[0].storedRelPath)
        try Data("v2 edited from quarantine".utf8).write(to: stored)
        var fb = Feedback()
        let done = try store.restore(batchId: m.batchId, feedback: &fb)
        let original = source.appendingPathComponent("Отчёт.dmg")
        XCTAssertEqual(done.first?.restoredTo.map { URL(fileURLWithPath: $0).lastPathComponent }, "Отчёт.dmg", "same name, alias replaced")
        XCTAssertFalse((try original.resourceValues(forKeys: [.isAliasFileKey])).isAliasFile ?? true)
        XCTAssertNil(try? fm.destinationOfSymbolicLink(atPath: original.path))
        XCTAssertEqual(try String(contentsOf: original), "v2 edited from quarantine")
        XCTAssertFalse(QuarantineStore.occupied(source.appendingPathComponent("Отчёт.dmg (архив)")))
    }

    func testForeignFileAtOriginalPathIsNeverRemoved() throws {
        let (store, _, m) = try offload(["a.dmg": "old"])
        let original = source.appendingPathComponent("a.dmg")
        try fm.removeItem(at: original)                       // user deleted our link…
        try Data("user's new file".utf8).write(to: original)  // …and put a real file there
        var fb = Feedback()
        let done = try store.restore(batchId: m.batchId, feedback: &fb)
        XCTAssertEqual(try String(contentsOf: original), "user's new file")
        XCTAssertEqual(done.first.map { URL(fileURLWithPath: $0.restoredTo!).lastPathComponent }, "a (восстановлено).dmg")
    }

    func testOffloadedItemsLiveUntilSixMonthsWithoutUse() throws {
        let (store, dir, m) = try offload(["used.dmg": "u", "unused.dmg": "n"])
        let used = m.items.first { $0.name == "used.dmg" }!
        let usedStored = dir.appendingPathComponent(used.storedRelPath)
        // opened/changed through the link 100 days after it was offloaded
        try Data("changed via alias".utf8).write(to: usedStored)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(100 * day)], ofItemAtPath: usedStored.path)

        XCTAssertEqual(try store.duePurge(now: Date().addingTimeInterval(31 * day)).count, 0, "offloaded: 30-day period is not enough")
        let at200 = try store.duePurge(now: Date().addingTimeInterval(200 * day))
        XCTAssertEqual(at200.map { $0.item.name }, ["unused.dmg"], "unused for 6 months → due; used one restarted its clock")
        _ = try store.purge(at200, now: Date().addingTimeInterval(200 * day))
        XCTAssertFalse(QuarantineStore.occupied(source.appendingPathComponent("unused.dmg")), "its links are removed with it")
        XCTAssertFalse(QuarantineStore.occupied(source.appendingPathComponent("unused.dmg (архив)")))
        XCTAssertTrue(QuarantineStore.occupied(source.appendingPathComponent("used.dmg")), "used item and its link stay")
        XCTAssertEqual(try store.batches()[0].manifest.items.first { $0.name == "used.dmg" }!.usedInQuarantine, true)

        let at290 = try store.duePurge(now: Date().addingTimeInterval(290 * day))
        XCTAssertEqual(at290.map { $0.item.name }, ["used.dmg"], "6 months after its last use it is due too")
    }

    func testArchiveLinksGoThroughTheAnchor() throws {
        // the configured archive: its symbolic links go through <support>/ArchiveLink
        let q1 = base.appendingPathComponent("Q1")
        let c1 = Config(quarantineRoot: q1.path, retentionDays: 30)
        try AppFiles.save(c1, to: AppFiles.configURL)
        try write("Проект/readme.txt", "hi")
        let store = QuarantineStore(config: c1)
        let (_, m) = try store.quarantine(try assessAll().filter { $0.verdict != .protected }, sourceRoot: source, leaveAlias: { _ in true })
        let original = source.appendingPathComponent("Проект")
        XCTAssertTrue(try fm.destinationOfSymbolicLink(atPath: original.path).hasPrefix(store.linkAnchor.path + "/"))
        XCTAssertEqual(try String(contentsOf: original.appendingPathComponent("readme.txt")), "hi")

        var fb = Feedback()
        _ = try store.restore(batchId: m.batchId, feedback: &fb)
        XCTAssertNil(try? fm.destinationOfSymbolicLink(atPath: original.path))
        XCTAssertEqual(try String(contentsOf: original.appendingPathComponent("readme.txt")), "hi")
    }

    func testChoosingAnotherArchiveKeepsTheLinksOfThePreviousOne() throws {
        let (first, _, _) = try offload(["Первый.dmg": "one"])
        let firstLink = source.appendingPathComponent("Первый.dmg")
        // a second archive elsewhere (e.g. in the cloud) with its own items
        let second = QuarantineStore(config: Config(quarantineRoot: base.appendingPathComponent("Q-second").path, retentionDays: 30))
        try write("Второй.dmg", "two")
        let list = try assessAll().filter { $0.item.name == "Второй.dmg" }
        _ = try second.quarantine(list, sourceRoot: source, leaveAlias: { _ in true })
        XCTAssertNotEqual(first.linkAnchor, second.linkAnchor)
        try first.prepareRoot(create: false)
        try second.prepareRoot(create: false)
        XCTAssertEqual(try String(contentsOf: firstLink), "one", "the first archive's links still work")
        XCTAssertEqual(try String(contentsOf: source.appendingPathComponent("Второй.dmg")), "two")
    }

    func testUpgradeMovesLinksOffTheSharedLegacyAnchor() throws {
        let (store, dir, m) = try offload(["Легаси.dmg": "L"])
        let link = source.appendingPathComponent("Легаси.dmg")
        // as written by the first version: via <support>/ArchiveLink
        try fm.removeItem(at: link)
        let legacy = QuarantineStore.legacyLinkAnchor
        try fm.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: legacy.path, withDestinationPath: dir.deletingLastPathComponent().path)
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath:
            legacy.appendingPathComponent(m.batchId).appendingPathComponent(m.items[0].storedRelPath).path)
        XCTAssertEqual(try store.upgradeLinks().upgraded, 1)
        XCTAssertTrue(try fm.destinationOfSymbolicLink(atPath: link.path).hasPrefix(store.linkAnchor.path + "/"))
        try fm.removeItem(at: legacy)  // the shared anchor is no longer needed
        XCTAssertEqual(try String(contentsOf: link), "L")
        XCTAssertEqual(try store.upgradeLinks().upgraded, 0)
    }

    /// The same archive reached under another path (disk remounted as "X 1", picked again):
    /// its own ID keeps the anchor, so links keep opening.
    func testSameArchiveUnderAnotherPathKeepsItsLinks() throws {
        let disk1 = base.appendingPathComponent("Disk"), disk2 = base.appendingPathComponent("Disk 1")
        let c1 = try Cleaner.setup(quarantine: disk1.appendingPathComponent("Q"), retentionDays: 30)
        try write("P.dmg", "p")
        let s1 = QuarantineStore(config: c1)
        let (_, m) = try s1.quarantine(try assessAll(), sourceRoot: source, leaveAlias: { _ in true })
        let link = source.appendingPathComponent("P.dmg")
        XCTAssertEqual(try String(contentsOf: link), "p")
        let anchor1 = s1.linkAnchor.lastPathComponent
        try fm.moveItem(at: disk1, to: disk2)
        let c2 = try Cleaner.setup(quarantine: disk2.appendingPathComponent("Q"), retentionDays: 30, keeping: c1)
        let s2 = QuarantineStore(config: c2)
        XCTAssertEqual(anchor1, s2.linkAnchor.lastPathComponent, "same archive, same anchor")
        XCTAssertEqual(try String(contentsOf: link), "p", "link follows the archive to its new path")
        XCTAssertEqual(c2.otherArchives, [], "not a different archive")
        var fb = Feedback()
        let done = try s2.restore(batchId: m.batchId, feedback: &fb)
        XCTAssertEqual(done.first?.restoredTo.map { URL(fileURLWithPath: $0).lastPathComponent }, "P.dmg", "our link was recognised and replaced")
    }

    /// Switching to another archive: the earlier one is remembered and its links kept alive.
    func testEarlierArchiveIsRememberedAndItsLinksKeptAlive() throws {
        let c1 = try Cleaner.setup(quarantine: base.appendingPathComponent("A"), retentionDays: 30)
        try write("old.dmg", "o")
        _ = try QuarantineStore(config: c1).quarantine(try assessAll(), sourceRoot: source, leaveAlias: { _ in true })
        let c2 = try Cleaner.setup(quarantine: base.appendingPathComponent("B"), retentionDays: 30, keeping: c1)
        XCTAssertEqual(c2.otherArchives.map(\.quarantineRoot), [c1.quarantineRoot])
        // its anchor is broken meanwhile (e.g. the image mounted elsewhere) and gets repaired
        let a1 = QuarantineStore(config: c1).linkAnchor
        try fm.removeItem(at: a1)
        try fm.createSymbolicLink(atPath: a1.path, withDestinationPath: "/nonexistent")
        Cleaner.refreshOtherArchives(c2)
        XCTAssertEqual(try String(contentsOf: source.appendingPathComponent("old.dmg")), "o")
        // and switching back makes it current again (not remembered twice)
        let c3 = try Cleaner.setup(quarantine: base.appendingPathComponent("A"), retentionDays: 30, keeping: c2)
        XCTAssertEqual(c3.otherArchives.map(\.quarantineRoot), [c2.quarantineRoot])
    }

    func testRetiredCopyStaysRefusedAfterSwitchingElsewhere() throws {
        var c = try Cleaner.setup(quarantine: base.appendingPathComponent("Live"), retentionDays: 30)
        let stale = base.appendingPathComponent("Stale")
        try fm.createDirectory(at: stale, withIntermediateDirectories: true)
        c.retiredRoots = [stale.path]
        let c2 = try Cleaner.setup(quarantine: base.appendingPathComponent("Cloudish"), retentionDays: 30, keeping: c)
        XCTAssertThrowsError(try Cleaner.setup(quarantine: stale, retentionDays: 30, keeping: c2))
        // also recognised by its ID when reached under another path
        let id = "TEST-ID"
        try Data(id.utf8).write(to: stale.appendingPathComponent(".aiclean-archive-id"))
        let moved = base.appendingPathComponent("Stale moved")
        try fm.moveItem(at: stale, to: moved)
        var c3 = c2
        c3.retiredArchiveIDs = [id]
        XCTAssertThrowsError(try Cleaner.setup(quarantine: moved, retentionDays: 30, keeping: c3))
    }

    func testGoogleDriveArchiveGoesIntoMyDriveInAnyLanguage() throws {
        let g = base.appendingPathComponent("GoogleDrive-me@example.com")
        try fm.createDirectory(at: g.appendingPathComponent("Meine Ablage"), withIntermediateDirectories: true)
        try fm.createDirectory(at: g.appendingPathComponent("Geteilte Ablagen"), withIntermediateDirectories: true)
        XCTAssertEqual(Cleaner.archiveFolder(inCloud: g)?.deletingLastPathComponent().lastPathComponent, "Meine Ablage")
        let h = base.appendingPathComponent("GoogleDrive-x")
        try fm.createDirectory(at: h.appendingPathComponent("Unità"), withIntermediateDirectories: true)
        try fm.createDirectory(at: h.appendingPathComponent("Altro"), withIntermediateDirectories: true)
        XCTAssertNil(Cleaner.archiveFolder(inCloud: h), "ambiguous: never the provider root")
        XCTAssertEqual(Cleaner.archiveFolder(inCloud: base.appendingPathComponent("Dropbox"))?.lastPathComponent, "AICleaner Archive")
    }

    /// A copied archive folder brings the ID file along but does not take over the archive's identity.
    func testCopiedArchiveGetsItsOwnIDAndTheOriginalKeepsItsLinks() throws {
        let a = base.appendingPathComponent("A"), c = base.appendingPathComponent("C")
        let cA = try Cleaner.setup(quarantine: a, retentionDays: 30)
        try write("one.dmg", "1")
        _ = try QuarantineStore(config: cA).quarantine(try assessAll(), sourceRoot: source, leaveAlias: { _ in true })
        try fm.copyItem(at: a, to: c)
        try write("two.dmg", "2")
        _ = try QuarantineStore(config: cA).quarantine(try assessAll().filter { $0.item.name == "two.dmg" }, sourceRoot: source, leaveAlias: { _ in true })
        XCTAssertNil(QuarantineStore.archiveID(at: c), "a copy is not the archive")
        let cC = try Cleaner.setup(quarantine: c, retentionDays: 30, keeping: cA)
        XCTAssertNotEqual(cC.archiveID, cA.archiveID)
        XCTAssertEqual(cC.otherArchives.map(\.quarantineRoot), [cA.quarantineRoot], "the original is remembered")
        Cleaner.refreshOtherArchives(cC)
        XCTAssertEqual(try String(contentsOf: source.appendingPathComponent("two.dmg")), "2", "original's links still open")
        XCTAssertEqual(try String(contentsOf: source.appendingPathComponent("one.dmg")), "1")
    }

    func testFolderMarkedRetiredIsRefusedWhateverItsPath() throws {
        let c = try Cleaner.setup(quarantine: base.appendingPathComponent("Live"), retentionDays: 30)
        let old = base.appendingPathComponent("Old")
        try fm.createDirectory(at: old, withIntermediateDirectories: true)
        var c2 = c
        c2.previousArchiveRoot = old.path   // migrated by an earlier version: no mark yet
        Cleaner.refreshOtherArchives(c2)    // runs on app launch
        let renamed = base.appendingPathComponent("Old on renamed disk")
        try fm.moveItem(at: old, to: renamed)
        XCTAssertThrowsError(try Cleaner.setup(quarantine: renamed, retentionDays: 30, keeping: c2))
    }

    /// First-version links of an archive that is switched away from before they were upgraded.
    func testLegacyLinksOfAnEarlierArchiveAreRepaired() throws {
        let cA = try Cleaner.setup(quarantine: base.appendingPathComponent("A"), retentionDays: 30)
        let sA = QuarantineStore(config: cA)
        try write("L.dmg", "L")
        let (dir, m) = try sA.quarantine(try assessAll(), sourceRoot: source, leaveAlias: { _ in true })
        let link = source.appendingPathComponent("L.dmg")
        try fm.removeItem(at: link)
        let legacy = QuarantineStore.legacyLinkAnchor
        try fm.createSymbolicLink(atPath: legacy.path, withDestinationPath: dir.deletingLastPathComponent().path)
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: legacy.appendingPathComponent(m.batchId).appendingPathComponent(m.items[0].storedRelPath).path)
        let cB = try Cleaner.setup(quarantine: base.appendingPathComponent("B"), retentionDays: 30, keeping: cA)
        try QuarantineStore(config: cB).prepareRoot(create: false)
        Cleaner.refreshOtherArchives(cB)
        XCTAssertEqual(try String(contentsOf: link), "L")
        XCTAssertTrue(try fm.destinationOfSymbolicLink(atPath: link.path).hasPrefix(sA.linkAnchor.path + "/"))
    }

    func testGoogleDriveOutsideMyDriveIsRefused() throws {
        let g = base.appendingPathComponent("GoogleDrive-me")
        try fm.createDirectory(at: g.appendingPathComponent("My Drive"), withIntermediateDirectories: true)
        try fm.createDirectory(at: g.appendingPathComponent("Shared drives/Team"), withIntermediateDirectories: true)
        QuarantineStore.extraCloudRoots = [g.path]
        defer { QuarantineStore.extraCloudRoots = [] }
        XCTAssertThrowsError(try Cleaner.setup(quarantine: g, retentionDays: 30))
        XCTAssertThrowsError(try Cleaner.setup(quarantine: g.appendingPathComponent("Shared drives"), retentionDays: 30))
        XCTAssertNoThrow(try Cleaner.setup(quarantine: g.appendingPathComponent("My Drive/AICleaner Archive"), retentionDays: 30))
        XCTAssertNoThrow(try Cleaner.setup(quarantine: g.appendingPathComponent("Shared drives/Team/Archive"), retentionDays: 30))
    }

    func testUpgradeTurnsAnOldAliasIntoSymlinkPlusAliasBesideIt() throws {
        let (store, dir, m0) = try offload(["Старое.dmg": "old"])
        // make it look like an archive from before links came in pairs: alias at the original path
        let original = source.appendingPathComponent("Старое.dmg")
        let beside = source.appendingPathComponent("Старое.dmg (архив)")
        let stored = dir.appendingPathComponent(m0.items[0].storedRelPath)
        try fm.removeItem(at: original)
        try fm.removeItem(at: beside)
        try QuarantineStore.writeAlias(at: original, to: stored)
        var m = m0
        m.items[0].aliasPath = m.items[0].originalPath
        m.items[0].symlinkPath = nil
        try store.saveManifest(m, in: dir)

        XCTAssertEqual(try store.upgradeLinks().upgraded, 1)
        XCTAssertEqual(try String(contentsOf: original), "old", "original path works in Terminal now")
        XCTAssertTrue(QuarantineStore.isOurAlias(beside, pointingTo: stored), "the alias moved next to it")
        XCTAssertEqual(try store.batches()[0].manifest.items[0].aliasPath, m.items[0].originalPath + " (архив)")
        XCTAssertEqual(try store.upgradeLinks().upgraded, 0, "repeatable: nothing left to do")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: source.path).sorted(), ["Старое.dmg", "Старое.dmg (архив)"])

        var fb = Feedback()
        _ = try store.restore(batchId: m.batchId, feedback: &fb)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: source.path), ["Старое.dmg"])
        XCTAssertNil(try? fm.destinationOfSymbolicLink(atPath: original.path))
    }

    func testUpgradeLeavesAUserFileAlone() throws {
        let (store, dir, m0) = try offload(["x.dmg": "x"])
        let original = source.appendingPathComponent("x.dmg")
        try fm.removeItem(at: original)
        try fm.removeItem(at: source.appendingPathComponent("x.dmg (архив)"))
        try Data("user".utf8).write(to: original)
        var m = m0
        m.items[0].aliasPath = m.items[0].originalPath
        m.items[0].symlinkPath = nil
        try store.saveManifest(m, in: dir)
        let r = try store.upgradeLinks()
        XCTAssertEqual(r.upgraded, 0)
        XCTAssertEqual(r.skipped, [m.items[0].originalPath])
        XCTAssertEqual(try String(contentsOf: original), "user")
    }

    func testCloudNativeDocumentsAndFoldersWithThemAreProtected() throws {
        let provider = base.appendingPathComponent("CloudStorage/GoogleDrive-test")
        QuarantineStore.extraCloudRoots = [provider.path]
        defer { QuarantineStore.extraCloudRoots = [] }
        let drive = provider.appendingPathComponent("My Drive")
        try write("Отчёт.gdoc", "{\"doc_id\":\"1\"}", in: drive)
        try write("Папка/Таблица.gsheet", "{}", in: drive)
        try write("Папка/old.dmg", "x", in: drive)
        try write("installer.dmg", "x", in: drive)
        let items = try Scanner().scan(root: drive)
        let byName = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0) })
        XCTAssertNotNil(byName["Отчёт.gdoc"]?.protectedReason)
        XCTAssertNotNil(byName["Папка"]?.protectedReason, "a folder holding a Google Sheet is protected as a whole")
        XCTAssertNil(byName["installer.dmg"]?.protectedReason)
        // outside a cloud folder such files are ordinary
        try write("Отчёт.gdoc", "{}")
        XCTAssertNil(try Scanner().scan(root: source).first?.protectedReason)
    }

    /// A big download is written under its final name (e.g. mes.bak) while it is still arriving.
    func testFileStillBeingWrittenIsNeverOffered() throws {
        Safety.recentlyWritten = 3 * 3600
        try write("DATA/mes.bak", "MSSQLBAK partial")
        let old = try write("old.bak", "old")
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-400 * day)], ofItemAtPath: old.path)
        let items = try Scanner().scan(root: source)
        XCTAssertNotNil(items.first { $0.name == "DATA" }?.protectedReason, "folder with a file being written")
        try write("x.dmg", "x")
        XCTAssertNotNil(try Scanner().scan(root: source).first { $0.name == "x.dmg" }?.protectedReason)
    }

    // MARK: data inside git repositories

    @discardableResult
    func git(_ args: [String], in dir: URL) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", dir.path, "-c", "user.email=t@t", "-c", "user.name=t", "-c", "commit.gpgsign=false"] + args
        let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    func makeRepo() throws -> URL {
        let repo = source.appendingPathComponent("proj")
        try write("proj/src/main.py", "print(1)")
        try write("proj/.gitignore", "data/\n")
        try git(["init", "-q"], in: repo)
        try git(["add", "."], in: repo)
        try git(["commit", "-q", "-m", "init"], in: repo)
        try write("proj/data/big.bin", String(repeating: "x", count: 4096))
        try write("proj/scratch/notes.txt", "draft")
        return repo
    }

    func testRepoDataIsOfferedAndArchivedWhileCodeAndHistoryStay() throws {
        GitData.minSize = 1
        defer { GitData.minSize = 50 * 1_048_576 }
        let repo = try makeRepo()
        let statusBefore = try git(["status", "--porcelain"], in: repo)
        let all = try assessAll()
        XCTAssertEqual(all.first { $0.item.name == "proj" }?.category, .project, "the repository itself is a whole project now")
        XCTAssertFalse(Cleaner.defaultSelection(all, withLinks: true).contains { $0.hasSuffix("/proj") }, "a project is never pre-ticked")
        let data = try XCTUnwrap(all.first { $0.item.repoRel == "data" })
        XCTAssertEqual(data.item.displayName, "proj/data")
        XCTAssertNotNil(all.first { $0.item.repoRel == "scratch" }, "untracked folders are offered too")
        XCTAssertNil(all.first { $0.item.repoRel?.hasPrefix(".git") == true || $0.item.repoRel == "src" }, "never .git or tracked code")

        let store = QuarantineStore(config: Config(quarantineRoot: base.appendingPathComponent("Q").path, retentionDays: 30))
        let (_, m) = try store.quarantine([data], sourceRoot: source, leaveAlias: { _ in false })
        let e = m.items[0]
        XCTAssertEqual(e.status, .quarantined)
        XCTAssertNotNil(e.symlinkPath, "links are always left for repository data")
        XCTAssertEqual(try String(contentsOf: repo.appendingPathComponent("data/big.bin")).count, 4096, "scripts still find their data")
        XCTAssertEqual(try git(["status", "--porcelain"], in: repo), statusBefore, "git status unchanged: no new untracked link or alias")
        XCTAssertEqual(try String(contentsOf: repo.appendingPathComponent("src/main.py")), "print(1)")
        XCTAssertFalse(try String(contentsOf: repo.appendingPathComponent(".gitignore")).contains("AICleaner"), ".gitignore never edited")

        var fb = Feedback()
        _ = try store.restore(batchId: m.batchId, feedback: &fb)
        XCTAssertNil(try? fm.destinationOfSymbolicLink(atPath: repo.appendingPathComponent("data").path))
        XCTAssertEqual(try git(["status", "--porcelain"], in: repo), statusBefore)
        let exclude = try String(contentsOf: repo.appendingPathComponent(".git/info/exclude"))
        XCTAssertFalse(exclude.contains("AICleaner"), "our exclude lines are gone again")
    }

    // MARK: whole git projects

    func testWholeGitProjectGoesToArchiveWithAStubAndComesBackIntact() throws {
        let repo = try makeGitProject(in: source)
        try write("proj/node_modules/x/index.js", "module")
        let before = try GitState(repo)
        XCTAssertTrue(before.fsckOK)
        GitData.minSize = 1
        defer { GitData.minSize = 50 * 1_048_576 }
        let all = try assessAll()
        let p = try XCTUnwrap(all.first { $0.item.name == "proj" })
        XCTAssertEqual(p.category, .project)
        XCTAssertEqual(p.verdict, .review, "abandoned project: offered, the user decides")
        XCTAssertFalse(p.aiMayPromote, "the AI never ticks a whole project")
        XCTAssertTrue(p.item.gitSummary?.contains("незакоммиченных изменений: 3") == true, p.item.gitSummary ?? "")
        XCTAssertTrue(p.item.gitSummary?.contains("без remote") == true)
        let data = try XCTUnwrap(all.first { $0.item.repoRel == "node_modules" }, "its untracked data is still offered on its own")

        let config = Config(quarantineRoot: base.appendingPathComponent("Q").path, retentionDays: 30)
        let store = QuarantineStore(config: config)
        // both chosen: node_modules travels inside the project, never on its own
        let (dir, m) = try store.quarantine([data, p], sourceRoot: source, leaveAlias: { _ in true })
        XCTAssertEqual(m.items.count, 1, "\(m.items.map(\.name))")
        let e = try XCTUnwrap(m.items.first)
        XCTAssertEqual(e.status, .quarantined, e.note ?? "")
        XCTAssertNil(e.symlinkPath, "no symlink: an agent must not work inside the archive by accident")
        XCTAssertEqual(e.projectStub.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }, repo.resolvingSymlinksInPath().path)
        XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent(e.storedRelPath).appendingPathComponent(".git/HEAD").path))

        // the stub: what agents read first
        for n in ["AGENTS.md", "CLAUDE.md", "README.md", "ARCHIVED.md"] {
            let t = try String(contentsOf: repo.appendingPathComponent(n), encoding: .utf8)
            XCTAssertTrue(t.contains("перенесён в архив"), n)
            XCTAssertTrue(t.contains("restore \(m.batchId) \(e.id)"), n)
            XCTAssertTrue(t.contains("Для агентов"), n)
        }
        XCTAssertFalse(fm.fileExists(atPath: repo.appendingPathComponent(".git").path), "the stub is not a repository")
        XCTAssertEqual(ProjectStub.marker(at: repo)?.batchId, m.batchId)
        let stubItem = try XCTUnwrap(try Scanner().scan(root: source).first { $0.name == "proj" })
        XCTAssertTrue(stubItem.protectedReason?.contains("заглушка") == true, "the stub is never offered")
        let registry = try String(contentsOf: ProjectStub.registryURL, encoding: .utf8)
        XCTAssertTrue(registry.contains("proj") && registry.contains("restore \(m.batchId) \(e.id)"))

        var fb = Feedback()
        let back = try store.restore(batchId: m.batchId, feedback: &fb)
        XCTAssertEqual(back.first.flatMap { $0.restoredTo }.map { URL(fileURLWithPath: $0).lastPathComponent }, "proj", "back at its own place, stub gone")
        XCTAssertFalse(fm.fileExists(atPath: repo.appendingPathComponent("AGENTS.md").path))
        XCTAssertNil(ProjectStub.marker(at: repo))
        XCTAssertEqual(try GitState(repo), before, "history, branch, uncommitted and untracked work as before")
        XCTAssertEqual(try fm.attributesOfItem(atPath: repo.appendingPathComponent("run.sh").path)[.posixPermissions] as? Int, 0o755)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: repo.appendingPathComponent("main-link").path), "src/main.py")
        XCTAssertTrue(fm.fileExists(atPath: repo.appendingPathComponent("node_modules/x/index.js").path))
        XCTAssertTrue(try String(contentsOf: ProjectStub.registryURL, encoding: .utf8).contains("Сейчас в архиве нет проектов"))
        XCTAssertTrue(RawFS.walk(source).filter { $0.contains(".aiclean-stub-") }.isEmpty, "no leftovers")
    }

    func testStubWithSomeoneElsesFilesIsKeptAndProjectComesBackNextToIt() throws {
        let repo = try makeGitProject(in: source)
        let p = try XCTUnwrap(try assessAll().first { $0.item.name == repo.lastPathComponent })
        let store = QuarantineStore(config: Config(quarantineRoot: base.appendingPathComponent("Q").path, retentionDays: 30))
        let (_, m) = try store.quarantine([p], sourceRoot: source)
        try write("proj/new-work.txt", "an agent wrote here anyway")
        var fb = Feedback()
        let back = try store.restore(batchId: m.batchId, feedback: &fb)
        XCTAssertEqual(back.first.flatMap { $0.restoredTo }.map { URL(fileURLWithPath: $0).lastPathComponent }, "proj (восстановлено)")
        XCTAssertEqual(try String(contentsOf: repo.appendingPathComponent("new-work.txt")), "an agent wrote here anyway")
        XCTAssertTrue(try GitState(source.appendingPathComponent("proj (восстановлено)")).fsckOK)
    }

    func testProjectsThatOtherGitPointsAtStay() throws {
        let repo = try makeGitProject(in: source)
        try gitRun(["commit", "-qam", "wip"], in: repo)
        try gitRun(["worktree", "add", "-q", source.appendingPathComponent("wt").path], in: repo)
        let items = try Scanner().scan(root: source)
        XCTAssertTrue(items.first { $0.name == "proj" }?.protectedReason?.contains("рабочие копии") == true,
                      "moving it would break the worktree elsewhere")
        let wt = try XCTUnwrap(items.first { $0.name == "wt" })
        XCTAssertNil(wt.protectedReason, "a linked worktree may go (it is locked in its main repository meanwhile)")
        XCTAssertTrue(wt.gitSummary?.contains("git worktree репозитория") == true, wt.gitSummary ?? "")
        // worktrees inside the project travel with it (Claude/Codex keep them under the project)
        let inner = try makeGitProject(in: source, name: "proj2")
        try gitRun(["commit", "-qam", "wip"], in: inner)
        try gitRun(["worktree", "add", "-q", inner.appendingPathComponent(".claude/worktrees/x").path], in: inner)
        let p2 = try XCTUnwrap(try Scanner().scan(root: source).first { $0.name == "proj2" })
        XCTAssertNil(p2.protectedReason)
        XCTAssertTrue(p2.gitProject)
    }

    func testLinkedWorktreeIsLockedWhileArchivedAndWorksAfterRestore() throws {
        let repo = try makeGitProject(in: source)
        try gitRun(["commit", "-qam", "wip"], in: repo)
        let wtURL = source.appendingPathComponent("wt")
        try gitRun(["worktree", "add", "-q", "-b", "feature", wtURL.path], in: repo)
        try write("wt/feature.txt", "work in the worktree")
        let before = try GitState(wtURL)
        let wt = try XCTUnwrap(try assessAll().first { $0.item.name == "wt" })
        let store = QuarantineStore(config: Config(quarantineRoot: base.appendingPathComponent("Q").path, retentionDays: 30))
        let (_, m) = try store.quarantine([wt], sourceRoot: source)
        let e = try XCTUnwrap(m.items.first)
        XCTAssertEqual(e.status, .quarantined, e.note ?? "")
        XCTAssertEqual(e.gitWorktreeLocked, true)
        // the main repository cleans up — the archived worktree must survive it
        try gitRun(["worktree", "prune"], in: repo)
        XCTAssertTrue(try gitRun(["worktree", "list"], in: repo).contains("locked"))
        var fb = Feedback()
        _ = try store.restore(batchId: m.batchId, feedback: &fb)
        XCTAssertEqual(try GitState(wtURL), before, "the worktree works as before")
        XCTAssertFalse(try gitRun(["worktree", "list"], in: repo).contains("locked"), "unlocked again")
    }

    func testFolderHoldingReposGoesWholeAndLocksWorktreesOfReposOutside() throws {
        let main = try makeGitProject(in: base, name: "main-repo")      // outside the scanned folder
        try gitRun(["commit", "-qam", "wip"], in: main)
        let bench = source.appendingPathComponent("bench")
        try gitRun(["worktree", "add", "-q", "-b", "cand1", bench.appendingPathComponent("atsrc/wt1").path], in: main)
        try gitRun(["worktree", "add", "-q", "-b", "cand2", bench.appendingPathComponent("wt2").path], in: main)
        _ = try makeGitProject(in: bench, name: "own-clone")             // an independent repo inside
        try write("bench/data/run.log", "log")
        let wt1 = bench.appendingPathComponent("atsrc/wt1")
        let before = try GitState(wt1)
        let it = try XCTUnwrap(try assessAll().first { $0.item.name == "bench" })
        XCTAssertNil(it.item.protectedReason)
        XCTAssertEqual(it.category, .project)
        XCTAssertTrue(it.item.gitSummary?.contains("git-репозиториями внутри: 3") == true, it.item.gitSummary ?? "")

        let store = QuarantineStore(config: Config(quarantineRoot: base.appendingPathComponent("Q").path, retentionDays: 30))
        let (_, m) = try store.quarantine([it], sourceRoot: source)
        let e = try XCTUnwrap(m.items.first)
        XCTAssertEqual(e.status, .quarantined, e.note ?? "")
        XCTAssertEqual(Set(e.gitLockedWorktrees ?? []), ["atsrc/wt1", "wt2"])
        XCTAssertTrue(fm.fileExists(atPath: bench.appendingPathComponent("AGENTS.md").path), "stub left")
        try gitRun(["worktree", "prune"], in: main)
        XCTAssertEqual(try gitRun(["worktree", "list"], in: main).components(separatedBy: "locked").count - 1, 2,
                       "both archived worktrees survive pruning in the main repo")
        var fb = Feedback()
        _ = try store.restore(batchId: m.batchId, feedback: &fb)
        XCTAssertEqual(try GitState(wt1), before)
        XCTAssertFalse(try gitRun(["worktree", "list"], in: main).contains("locked"), "unlocked after restore")
        XCTAssertTrue(try GitState(bench.appendingPathComponent("own-clone")).fsckOK)
    }

    func testFolderHoldingAMainRepoWithWorktreesOutsideStays() throws {
        let holder = source.appendingPathComponent("holder")
        let inner = try makeGitProject(in: holder, name: "inner")
        try gitRun(["commit", "-qam", "wip"], in: inner)
        try gitRun(["worktree", "add", "-q", "-b", "x", source.appendingPathComponent("outside-wt").path], in: inner)
        let it = try XCTUnwrap(try Scanner().scan(root: source).first { $0.name == "holder" })
        XCTAssertTrue(it.protectedReason?.contains("снаружи") == true, it.protectedReason ?? "nil")
    }

    func testOrphanedWorktreeCopyCanGo() throws {
        let repo = try makeGitProject(in: source)
        try gitRun(["commit", "-qam", "wip"], in: repo)
        let wtURL = source.appendingPathComponent("old-copy")
        try gitRun(["worktree", "add", "-q", "-b", "old", wtURL.path], in: repo)
        try fm.removeItem(at: repo.appendingPathComponent(".git/worktrees/old-copy"))   // main forgot it
        let it = try XCTUnwrap(try Scanner().scan(root: source).first { $0.name == "old-copy" })
        XCTAssertNil(it.protectedReason)
        XCTAssertTrue(it.gitSummary?.contains("git здесь не работает") == true, it.gitSummary ?? "")
    }

    func testProjectInUseIsLeftInPlace() throws {
        let repo = try makeGitProject(in: source)
        let p = try XCTUnwrap(try assessAll().first { $0.item.name == repo.lastPathComponent })
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sleep")
        proc.arguments = ["30"]
        proc.currentDirectoryURL = repo   // a shell or a dev server working in it
        try proc.run()
        defer { proc.terminate() }
        let store = QuarantineStore(config: Config(quarantineRoot: base.appendingPathComponent("Q").path, retentionDays: 30))
        let (_, m) = try store.quarantine([p], sourceRoot: source)
        XCTAssertEqual(m.items.first?.status, .failed)
        XCTAssertTrue(m.items.first?.note?.contains("открыт прямо сейчас") == true, m.items.first?.note ?? "")
        XCTAssertTrue(try GitState(repo).fsckOK, "untouched")
        XCTAssertNil(ProjectStub.marker(at: repo))
    }

    func testProjectPurgeLeavesANoteAndWaitsLonger() throws {
        let repo = try makeGitProject(in: source)
        let p = try XCTUnwrap(try assessAll().first { $0.item.name == repo.lastPathComponent })
        let store = QuarantineStore(config: Config(quarantineRoot: base.appendingPathComponent("Q").path, retentionDays: 30))
        let (_, m) = try store.quarantine([p], sourceRoot: source)
        XCTAssertTrue(try store.duePurge(now: Date().addingTimeInterval(60 * day)).isEmpty, "projects stay at least offloadIdleDays (180)")
        let later = Date().addingTimeInterval(200 * day)
        XCTAssertEqual(try store.purge(now: later, apply: true).count, 1)
        let t = try String(contentsOf: repo.appendingPathComponent("AGENTS.md"), encoding: .utf8)
        XCTAssertTrue(t.contains("удалён навсегда"))
        XCTAssertEqual(try store.batches().first?.manifest.batchId, m.batchId)
    }

    func testRepoDataThatGitStartedTrackingIsLeftInPlace() throws {
        GitData.minSize = 1
        defer { GitData.minSize = 50 * 1_048_576 }
        let repo = try makeRepo()
        let data = try XCTUnwrap(try assessAll().first { $0.item.repoRel == "data" })
        try git(["add", "-f", "data/big.bin"], in: repo)   // tracked after the scan
        let store = QuarantineStore(config: Config(quarantineRoot: base.appendingPathComponent("Q").path, retentionDays: 30))
        let (_, m) = try store.quarantine([data], sourceRoot: source, leaveAlias: { _ in true })
        XCTAssertEqual(m.items[0].status, .failed)
        XCTAssertEqual(try String(contentsOf: repo.appendingPathComponent("data/big.bin")).count, 4096)
    }

    func testLinksMissingAfterACrashAreRepaired() throws {
        GitData.minSize = 1
        defer { GitData.minSize = 50 * 1_048_576 }
        let repo = try makeRepo()
        let data = try XCTUnwrap(try assessAll().first { $0.item.repoRel == "data" })
        let store = QuarantineStore(config: Config(quarantineRoot: base.appendingPathComponent("Q").path, retentionDays: 30))
        let (dir, m0) = try store.quarantine([data], sourceRoot: source, leaveAlias: { _ in true })
        // simulate a crash right after the move: no links, no exclude lines yet
        var m = m0
        try fm.removeItem(atPath: m.items[0].symlinkPath!)
        try fm.removeItem(atPath: m.items[0].aliasPath!)
        GitData.removeExcludes(m.items[0].gitExcludeLines ?? [], file: m.items[0].gitExcludeFile ?? "")
        m.items[0].symlinkPath = nil; m.items[0].aliasPath = nil; m.items[0].gitExcludeLines = nil
        try store.saveManifest(m, in: dir)
        XCTAssertEqual(try store.upgradeLinks().upgraded, 1)
        XCTAssertEqual(try String(contentsOf: repo.appendingPathComponent("data/big.bin")).count, 4096)
        XCTAssertEqual(try git(["status", "--porcelain"], in: repo), "?? scratch/\n")
    }

    /// Opening a repository itself ("Почистить эту папку" on the map): code stays, data is offered.
    func testRepositoryFolderItselfCanBeScanned() throws {
        GitData.minSize = 1
        defer { GitData.minSize = 50 * 1_048_576 }
        let repo = try makeRepo()
        try write("proj/.venv-x/lib/a.py", "venv")           // hidden, ignored via exclude
        try write("proj/.git/info/exclude", ".venv-x/\n")
        try write("proj/src/cache/blob.bin", "untracked inside a tracked folder")
        let items = try Scanner().scan(root: repo)
        let byRel = Dictionary(items.map { ($0.repoRel ?? $0.name, $0) }, uniquingKeysWith: { a, _ in a })
        XCTAssertNotNil(byRel["src"]?.protectedReason, "a folder with tracked files stays protected")
        XCTAssertNil(byRel["src/cache"]?.protectedReason, "data git does not track inside it is offered")
        XCTAssertNil(byRel["data"]?.protectedReason)
        XCTAssertNil(byRel[".venv-x"]?.protectedReason, "hidden data folders count too")
        XCTAssertNil(items.first { $0.name == ".git" }, "never .git")
        XCTAssertNil(items.first { $0.name == ".gitignore" && $0.protectedReason == nil }, "tracked files are never offered")
        // and from a folder inside the repository
        let inner = try Scanner().scan(root: repo.appendingPathComponent("src"))
        XCTAssertEqual(inner.first { $0.repoRel == "src/cache" }?.protectedReason, nil)
        XCTAssertNotNil(inner.first { $0.name == "main.py" }?.protectedReason)
        // a moved data folder from this view keeps git status as it was
        let before = try git(["status", "--porcelain"], in: repo)
        let a = Scorer(now: Date().addingTimeInterval(400 * day)).assess(items).first { $0.item.repoRel == "data" }!
        let store = QuarantineStore(config: Config(quarantineRoot: base.appendingPathComponent("Q").path, retentionDays: 30))
        _ = try store.quarantine([a], sourceRoot: repo, leaveAlias: { _ in false })
        XCTAssertEqual(try git(["status", "--porcelain"], in: repo), before)
    }

    func testNestedUntrackedDataIsOfferedOnceAsTheOuterFolder() throws {
        GitData.minSize = 1
        defer { GitData.minSize = 50 * 1_048_576 }
        let repo = try makeRepo()
        try write("proj/.gitignore", "data/\nexport/\n")
        try git(["commit", "-qam", "ignore export"], in: repo)
        try write("proj/work/run1/export/big.bin", "e")
        try write("proj/work/run1/log.txt", "l")
        try write("proj/work-x/export/a.bin", "a")   // '-' sorts before '/'
        let rels = try assessAll().compactMap { $0.item.repoRel }.sorted()
        XCTAssertEqual(rels, ["data", "scratch", "work", "work-x"])
    }

    func testTrackingCheckIgnoresPathspecMagicAndLetterCase() throws {
        let repo = try makeRepo()
        try write("proj/:data/x", "x")
        try write("proj/Build/y", "y")
        try git(["--literal-pathspecs", "add", "-f", ":data/x", "Build/y"], in: repo)
        XCTAssertFalse(GitData.tracksNothing(at: ":data", in: repo), "':' is a name, not pathspec magic")
        XCTAssertFalse(GitData.tracksNothing(at: "build", in: repo), "same folder on a case-insensitive disk")
        XCTAssertTrue(GitData.tracksNothing(at: "data", in: repo))
    }

    func testUnreadableExcludeFileIsNeverRewritten() throws {
        let repo = try makeRepo()
        let f = repo.appendingPathComponent(".git/info/exclude")
        let original = Data("secret.env\nnotes-caf".utf8) + Data([0xE9]) + Data("/\n".utf8)
        try original.write(to: f)
        XCTAssertNil(GitData.addExcludes(["data"], in: repo))
        XCTAssertEqual(try Data(contentsOf: f), original)
    }

    func testSharedExcludeLineStaysWhileAnotherItemNeedsIt() throws {
        GitData.minSize = 1
        defer { GitData.minSize = 50 * 1_048_576 }
        let repo = try makeRepo()
        let wt = source.appendingPathComponent("proj-wt")
        try git(["worktree", "add", "-q", wt.path], in: repo)
        try write("proj-wt/data/big.bin", String(repeating: "y", count: 4096))
        let all = try assessAll()
        let a = try XCTUnwrap(all.first { $0.item.repoRel == "data" && $0.item.repoRoot?.hasSuffix("/proj") == true })
        let b = try XCTUnwrap(all.first { $0.item.repoRel == "data" && $0.item.repoRoot?.hasSuffix("/proj-wt") == true })
        let store = QuarantineStore(config: Config(quarantineRoot: base.appendingPathComponent("Q").path, retentionDays: 30))
        let (_, m1) = try store.quarantine([a], sourceRoot: source, leaveAlias: { _ in true })
        _ = try store.quarantine([b], sourceRoot: source, leaveAlias: { _ in true })
        var fb = Feedback()
        _ = try store.restore(batchId: m1.batchId, feedback: &fb)
        XCTAssertFalse(try git(["status", "--porcelain"], in: wt).contains("data"), "the worktree's link stays hidden")
    }

    func testCrashAfterSymlinkBeforeManifestIsRepaired() throws {
        GitData.minSize = 1
        defer { GitData.minSize = 50 * 1_048_576 }
        let repo = try makeRepo()
        let data = try XCTUnwrap(try assessAll().first { $0.item.repoRel == "data" })
        let store = QuarantineStore(config: Config(quarantineRoot: base.appendingPathComponent("Q").path, retentionDays: 30))
        let (dir, m0) = try store.quarantine([data], sourceRoot: source, leaveAlias: { _ in true })
        var m = m0   // links exist on disk, but the manifest never recorded them
        m.items[0].symlinkPath = nil; m.items[0].aliasPath = nil; m.items[0].gitExcludeLines = nil; m.items[0].gitExcludeFile = nil
        try store.saveManifest(m, in: dir)
        XCTAssertEqual(try store.upgradeLinks().upgraded, 1)
        let e = try store.batches()[0].manifest.items[0]
        XCTAssertNotNil(e.symlinkPath)
        XCTAssertEqual(e.aliasPath.map { URL(fileURLWithPath: $0).lastPathComponent }, "data (архив)", "existing alias adopted, not a second one")
        XCTAssertFalse(e.gitExcludeLines?.isEmpty ?? true)
        var fb = Feedback()
        _ = try store.restore(batchId: m.batchId, feedback: &fb)
        XCTAssertFalse(try String(contentsOf: repo.appendingPathComponent(".git/info/exclude")).contains("AICleaner"))
        XCTAssertEqual(try git(["status", "--porcelain"], in: repo), "?? scratch/\n")
    }

    // MARK: cloud folders (simulated: a temp folder registered as a provider root)

    func testCloudArchiveAlwaysCopiesAndVerifiesAndRefusesWhenSignedOut() throws {
        let provider = base.appendingPathComponent("CloudStorage/GoogleDrive-test")
        try fm.createDirectory(at: provider, withIntermediateDirectories: true)
        QuarantineStore.extraCloudRoots = [provider.path]
        defer { QuarantineStore.extraCloudRoots = [] }
        XCTAssertEqual(Cleaner.recommendedStorage(for: provider.appendingPathComponent("Archive")), .cloud)

        let store = QuarantineStore(config: Config(quarantineRoot: provider.appendingPathComponent("Archive").path))
        try write("a.dmg", "a")
        let (_, m) = try store.quarantine(try assessAll(), sourceRoot: source)
        XCTAssertEqual(m.items[0].status, .quarantined)
        XCTAssertEqual(m.items[0].crossDisk, true, "same disk, but a cloud folder: copy, not rename")
        XCTAssertNotNil(m.items[0].contentHash, "copy was verified")
        var fb = Feedback()
        _ = try store.restore(batchId: m.batchId, feedback: &fb)
        XCTAssertEqual(try String(contentsOf: source.appendingPathComponent("a.dmg")), "a")

        // provider signed out: its folder is gone → refuse, and never create a look-alike
        try fm.removeItem(at: provider)
        XCTAssertThrowsError(try store.prepareRoot())
        XCTAssertFalse(fm.fileExists(atPath: provider.path))
    }

    func testCloudFoldersCanBeScannedButTheRestOfLibraryCannot() throws {
        let home = fm.homeDirectoryForCurrentUser
        let icloud = home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
        if fm.fileExists(atPath: icloud.path) { XCTAssertNoThrow(try Safety.checkRoot(icloud)) }
        XCTAssertThrowsError(try Safety.checkRoot(home.appendingPathComponent("Library/Preferences")))
    }

    func testFreeUpNeverDeletesWhenTheProviderRefuses() throws {
        let provider = base.appendingPathComponent("CloudStorage/Dropbox")
        try fm.createDirectory(at: provider, withIntermediateDirectories: true)
        QuarantineStore.extraCloudRoots = [provider.path]
        defer { QuarantineStore.extraCloudRoots = [] }
        let f = try write("old.dmg", "data", in: provider)
        let items = try Scanner().scan(root: provider)
        XCTAssertEqual(items.first?.inCloud, true)
        XCTAssertGreaterThan(items.first?.localSize ?? 0, 0)
        let list = Scorer(now: Date().addingTimeInterval(400 * day)).assess(items)
        XCTAssertTrue(Cleaner.canFreeUp(list[0]))
        let r = Cleaner.freeUpCloudSpace(list)   // not a real synced file: the system refuses
        XCTAssertEqual(r.done.count, 0)
        XCTAssertEqual(r.failed.count, 1)
        XCTAssertEqual(try String(contentsOf: f), "data", "nothing deleted")
    }

    func testRealCloudLocationsAreRecognised() {
        let home = fm.homeDirectoryForCurrentUser.path
        XCTAssertEqual(QuarantineStore.cloudProviderRoot(of: URL(fileURLWithPath: home + "/Library/CloudStorage/Dropbox/Archive/x"))?.lastPathComponent, "Dropbox")
        XCTAssertNotNil(QuarantineStore.cloudProviderRoot(of: URL(fileURLWithPath: home + "/Library/Mobile Documents/com~apple~CloudDocs/Archive")))
        XCTAssertNil(QuarantineStore.cloudProviderRoot(of: URL(fileURLWithPath: home + "/Downloads")))
        XCTAssertEqual(Cleaner.recommendedStorage(for: URL(fileURLWithPath: NSTemporaryDirectory())), .plain, "APFS folder → plain")
    }

    func testForbiddenRoots() {
        let home = fm.homeDirectoryForCurrentUser
        for p in ["/", home.path, home.appendingPathComponent("Library").path, "/System", "/Applications"] {
            XCTAssertThrowsError(try Safety.checkRoot(URL(fileURLWithPath: p)), p)
        }
    }

    func testQuarantineFolderIsNeverScanned() throws {
        let q = source.appendingPathComponent("Quarantine")
        try fm.createDirectory(at: q, withIntermediateDirectories: true)
        try write("x.txt", "x")
        XCTAssertEqual(try Scanner().scan(root: source, excluding: [q]).map(\.name), ["x.txt"])
    }

    func testUnmountedVolumeIsRefusedAndNothingCreated() {
        let ghost = "/Volumes/AICleanerNoSuchDisk-\(UUID().uuidString.prefix(6))"
        let store = QuarantineStore(config: Config(quarantineRoot: ghost + "/Quarantine"))
        XCTAssertThrowsError(try store.prepareRoot()) { err in
            guard case CleanerError.volumeNotMounted = err else { return XCTFail("\(err)") }
        }
        XCTAssertFalse(fm.fileExists(atPath: ghost))
    }

    func testWrongDiskIsRefused() throws {
        let store = QuarantineStore(config: Config(quarantineRoot: base.appendingPathComponent("Q").path,
                                                   volumeUUID: "00000000-0000-0000-0000-000000000000"))
        XCTAssertThrowsError(try store.prepareRoot())
    }

    /// Simulates a crash: rewrites the single item's status/crossDisk and puts a file back at the old path.
    func crash(_ store: QuarantineStore, crossDisk: Bool?) throws -> (dir: URL, item: ManifestItem) {
        let (dir, m0) = try store.quarantine(try assessAll().filter { $0.verdict == .quarantine }, sourceRoot: source)
        try write("a.dmg", "a again")
        var m = m0
        m.items[0].status = .moving
        m.items[0].crossDisk = crossDisk
        try AppFiles.save(m, to: dir.appendingPathComponent("manifest.json"))
        XCTAssertEqual(try store.recover().count, 1)
        return (dir, try store.batches().last!.manifest.items[0])
    }

    func testCrashRecoveryCrossDiskRemovesOnlyUnverifiedCopy() throws {
        let store = QuarantineStore(config: Config(quarantineRoot: base.appendingPathComponent("Q").path))
        try write("a.dmg", "a")
        let (dir, after) = try crash(store, crossDisk: true)
        XCTAssertEqual(after.status, .failed)
        XCTAssertFalse(fm.fileExists(atPath: dir.appendingPathComponent(after.storedRelPath).path), "partial copy removed")
        XCTAssertEqual(try String(contentsOf: source.appendingPathComponent("a.dmg")), "a again", "original untouched")
    }

    func testCrashRecoverySameDiskKeepsTheRenamedOriginal() throws {
        let store = QuarantineStore(config: Config(quarantineRoot: base.appendingPathComponent("Q").path))
        try write("a.dmg", "a")
        let (dir, after) = try crash(store, crossDisk: false)
        XCTAssertEqual(after.status, .quarantined)
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent(after.storedRelPath)), "a", "the only original is kept")
        XCTAssertEqual(try String(contentsOf: source.appendingPathComponent("a.dmg")), "a again")
    }

    func testCrashRecoveryUnknownModeDeletesNothing() throws {
        let store = QuarantineStore(config: Config(quarantineRoot: base.appendingPathComponent("Q").path))
        try write("a.dmg", "a")
        let (dir, after) = try crash(store, crossDisk: nil)
        XCTAssertEqual(after.status, .failed)
        XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent(after.storedRelPath).path))
        XCTAssertTrue(fm.fileExists(atPath: source.appendingPathComponent("a.dmg").path))
    }

    func testPurgeOnlyAfterRetentionAndOnlyWithApply() throws {
        let store = QuarantineStore(config: Config(quarantineRoot: base.appendingPathComponent("Q").path, retentionDays: 30))
        try write("a.dmg", "a")
        let (dir, m) = try store.quarantine(try assessAll().filter { $0.verdict == .quarantine }, sourceRoot: source)
        let stored = dir.appendingPathComponent(m.items[0].storedRelPath)
        XCTAssertEqual(try store.purge(now: Date().addingTimeInterval(10 * day), apply: true).count, 0)
        XCTAssertEqual(try store.purge(now: Date().addingTimeInterval(31 * day), apply: false).count, 1)
        XCTAssertTrue(fm.fileExists(atPath: stored.path), "dry run deletes nothing")
        XCTAssertEqual(try store.purge(now: Date().addingTimeInterval(31 * day), apply: true).count, 1)
        XCTAssertFalse(fm.fileExists(atPath: stored.path))
        XCTAssertEqual(try store.batches()[0].manifest.items[0].status, .purged)
    }
}

/// Real cross-disk path: a temporary exFAT disk image, like the external SSD.
final class QuarantineExFATTests: SandboxTestCase {
    var mount: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let image = base.appendingPathComponent("disk.dmg")
        // Mounted under /Volumes like a real external disk (aliases resolve through the volume there).
        let name = "AIC\(UUID().uuidString.prefix(6))"  // exFAT labels: max 11 chars
        try run("/usr/bin/hdiutil", ["create", "-size", "64m", "-fs", "ExFAT", "-volname", name, "-quiet", image.path])
        try run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-quiet", image.path])
        mount = URL(fileURLWithPath: "/Volumes/\(name)")
        guard fm.fileExists(atPath: mount.path) else { throw CleanerError.volumeNotMounted(mount.path) }
        QuarantineStore.spaceMargin = 1_048_576  // the test disk is only 64 MB
    }

    override func tearDownWithError() throws {
        QuarantineStore.spaceMargin = 512 * 1_048_576
        if let mount { try? run("/usr/bin/hdiutil", ["detach", "-force", "-quiet", mount.path]) }
        try super.tearDownWithError()
    }

    func run(_ tool: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        try p.run()
        p.waitUntilExit()
        if p.terminationStatus != 0 { throw CleanerError.invalidState("\(tool) \(args) → \(p.terminationStatus)") }
    }

    func testRoundTripAcrossDisksExFAT() throws {
        XCTAssertFalse(QuarantineStore.sameVolume(source, mount))
        try roundTrip(quarantineRoot: mount.appendingPathComponent("Quarantine"), expectCopy: true)
    }

    func testRealAppleDoubleNamedFilesAreNotSentToExFAT() throws {
        try write("proj/foo", "data")
        setXattr(source.appendingPathComponent("proj/foo"), "com.apple.quarantine", "x")
        try write("proj/._foo", "real user file")
        let store = QuarantineStore(config: Config(quarantineRoot: mount.appendingPathComponent("Q").path))
        let list = try assessAll().filter { $0.verdict != .protected }
        let (_, m) = try store.quarantine(list, sourceRoot: source)
        XCTAssertEqual(m.items.first?.status, .failed)
        XCTAssertEqual(try String(contentsOf: source.appendingPathComponent("proj/._foo")), "real user file")
    }

    func testOffloadToExFATAndRestore() throws {
        try write("Проект/a.txt", "A")
        try write("Проект/sub/b.txt", "B")
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: source.appendingPathComponent("Проект/a.txt").path)
        let store = QuarantineStore(config: Config(quarantineRoot: mount.appendingPathComponent("Q").path))
        let list = try assessAll().filter { $0.verdict != .protected }
        let (dir, m) = try store.quarantine(list, sourceRoot: source, leaveAlias: { _ in true })
        let original = source.appendingPathComponent("Проект")
        let stored = dir.appendingPathComponent(m.items[0].storedRelPath)
        XCTAssertTrue(QuarantineStore.isOurAlias(source.appendingPathComponent("Проект (архив)"), pointingTo: stored), "alias on APFS points into exFAT")
        XCTAssertEqual(try String(contentsOf: original.appendingPathComponent("a.txt")), "A", "symbolic link into exFAT")
        try Data("B2".utf8).write(to: stored.appendingPathComponent("sub/b.txt"))  // edit through the quarantine
        var fb = Feedback()
        _ = try store.restore(batchId: m.batchId, feedback: &fb)
        XCTAssertEqual(try String(contentsOf: original.appendingPathComponent("sub/b.txt")), "B2")
        XCTAssertEqual(try fm.attributesOfItem(atPath: original.appendingPathComponent("a.txt").path)[.posixPermissions] as? Int, 0o644,
                       "permissions come back for linked items too")
        XCTAssertEqual(RawFS.walk(original).filter { ($0 as NSString).lastPathComponent.hasPrefix("._") }, [])
    }

    /// Regression for the 61 GB incident: quarantining many files across disks keeps memory flat.
    func testQuarantineAcrossDisksDoesNotAccumulateMemory() async throws {
        for i in 0..<12 {
            let u = source.appendingPathComponent("video-\(i).dmg")
            FileManager.default.createFile(atPath: u.path, contents: nil)
            let h = try FileHandle(forWritingTo: u)
            for _ in 0..<4 { h.write(Data(repeating: UInt8(i), count: 1 << 20)) }  // 4 MB real data each
            try h.close()
        }
        let list = try assessAll().filter { $0.verdict != .protected }
        let store = QuarantineStore(config: Config(quarantineRoot: mount.appendingPathComponent("Q").path))
        let root = source!
        let before = residentMB()
        let (grew, ok) = try await Task.detached { () -> (Double, Int) in
            let (_, m) = try store.quarantine(list, sourceRoot: root, leaveAlias: { _ in true })
            return (residentMB() - before, m.items.filter { $0.status == .quarantined }.count)
        }.value
        XCTAssertEqual(ok, 12)
        XCTAssertLessThan(grew, 60, "memory grew by \(Int(grew)) MB for 48 MB moved")
    }

    /// The real-world move: archive on exFAT (like the SSD) → APFS sparse bundle, links repointed,
    /// old copies kept until a verified cleanup.
    func testMigrateExFATArchiveIntoAPFSImage() throws {
        // old archive on the exFAT disk, with a folder of many small files and links left in place
        for i in 0..<40 { try write("Проект/src/f\(i).txt", "line \(i)") }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: source.appendingPathComponent("Проект/src/f3.txt").path)
        try write("Видео.dmg", "big video")
        let oldConfig = Config(quarantineRoot: mount.appendingPathComponent("Quarantine").path, retentionDays: 30)
        let old = QuarantineStore(config: oldConfig)
        let list = try assessAll().filter { $0.verdict != .protected }
        let (_, m) = try old.quarantine(list, sourceRoot: source, leaveAlias: { _ in true })
        XCTAssertEqual(m.items.filter { $0.status == .quarantined }.count, 2)

        // new APFS image next to it
        let volName = "AICT\(UUID().uuidString.prefix(5))"
        let image = mount.appendingPathComponent("Archive.sparsebundle")
        try ArchiveImage.create(at: image, volumeName: volName)
        let mp = try ArchiveImage.attach(image)
        defer { try? ArchiveImage.detach(mp) }
        var newConfig = Config(quarantineRoot: mp.appendingPathComponent("Archive").path, retentionDays: 30)
        newConfig.containerImage = image.path
        newConfig.volumeUUID = QuarantineStore.volumeUUID(of: mp)
        let new = QuarantineStore(config: newConfig)

        let report = try ArchiveMigration.migrate(from: old, to: new, newConfig: newConfig)
        XCTAssertEqual(report.problems, [])
        XCTAssertEqual(report.items, 2)
        XCTAssertEqual(report.linksRepointed, 4, "2 aliases + 2 symbolic links")
        let nb = try new.batches()[0]
        for e in nb.manifest.items {
            let stored = nb.dir.appendingPathComponent(e.storedRelPath)
            XCTAssertTrue(QuarantineStore.isOurAlias(URL(fileURLWithPath: e.aliasPath!), pointingTo: stored), "link now points into the image")
            XCTAssertEqual(URL(fileURLWithPath: e.symlinkPath!).resolvingSymlinksInPath().path, stored.resolvingSymlinksInPath().path,
                           "symbolic link now leads into the image (through the anchor)")
        }
        // the per-file permissions travel with the batch (exFAT kept none of them)
        let migrated = try XCTUnwrap(nb.manifest.items.first { $0.name == "Проект" })
        XCTAssertNotNil(QuarantineStore.modesURL(nb.dir, migrated.treeModesFile).map { fm.fileExists(atPath: $0.path) } ?? nil)
        XCTAssertEqual(try fm.attributesOfItem(atPath: nb.dir.appendingPathComponent(migrated.storedRelPath).appendingPathComponent("src/f3.txt").path)[.posixPermissions] as? Int, 0o600)
        // never the live archive itself
        XCTAssertThrowsError(try ArchiveMigration.removeOld(oldRoot: nb.dir.deletingLastPathComponent(), newStore: new, apply: true))
        XCTAssertEqual(try new.batches().count, 1)
        // setup cannot switch back to the stale pre-image copy
        XCTAssertThrowsError(try Cleaner.setup(quarantine: URL(fileURLWithPath: oldConfig.quarantineRoot), retentionDays: 30,
                                               keeping: AppFiles.load(Config.self, from: AppFiles.configURL)))
        XCTAssertTrue(fm.fileExists(atPath: oldConfig.quarantineRoot), "old archive kept until cleanup")
        XCTAssertEqual(AppFiles.load(Config.self, from: AppFiles.configURL)?.containerImage, image.path, "config switched")

        // the image attaches by itself when needed
        try ArchiveImage.detach(mp)
        XCTAssertNoThrow(try new.prepareRoot(create: false))
        XCTAssertTrue(fm.fileExists(atPath: newConfig.quarantineRoot))

        // cleanup refuses when a new copy differs…
        let folder = nb.manifest.items.first { $0.name == "Проект" }!
        let victim = nb.dir.appendingPathComponent(folder.storedRelPath).appendingPathComponent("src/f0.txt")
        try Data("tampered".utf8).write(to: victim)
        XCTAssertThrowsError(try ArchiveMigration.removeOld(oldRoot: URL(fileURLWithPath: oldConfig.quarantineRoot), newStore: new, apply: true))
        XCTAssertTrue(fm.fileExists(atPath: oldConfig.quarantineRoot))
        try Data("line 0".utf8).write(to: victim)
        // …and deletes the old archive once everything matches
        let (checked, _) = try ArchiveMigration.removeOld(oldRoot: URL(fileURLWithPath: oldConfig.quarantineRoot), newStore: new, apply: true)
        XCTAssertEqual(checked, 2)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: oldConfig.quarantineRoot).filter { !$0.hasPrefix(".") }, [])

        // restore from the image puts the real folder back in place of the link
        var fb = Feedback()
        _ = try new.restore(batchId: nb.manifest.batchId, feedback: &fb)
        XCTAssertEqual(try String(contentsOf: source.appendingPathComponent("Проект/src/f7.txt")), "line 7")
        XCTAssertEqual(try String(contentsOf: source.appendingPathComponent("Видео.dmg")), "big video")
        XCTAssertEqual(try fm.attributesOfItem(atPath: source.appendingPathComponent("Проект/src/f3.txt").path)[.posixPermissions] as? Int, 0o600)
    }

    func testFullDiskFailsTheCopyInsteadOfHanging() throws {
        let big = source.appendingPathComponent("big.bin")
        try Data(count: 100 << 20).write(to: big)  // more than the 64 MB test disk
        let started = Date()
        XCTAssertThrowsError(try ParallelCopy.copy(big, to: mount.appendingPathComponent("big.bin")))
        XCTAssertLessThan(Date().timeIntervalSince(started), 60)
        XCTAssertTrue(fm.fileExists(atPath: big.path), "the original is untouched")
    }

    func makeImageStore() throws -> (QuarantineStore, Config, URL) {
        let image = mount.appendingPathComponent("Archive.sparsebundle")
        try ArchiveImage.create(at: image, volumeName: "AICT\(UUID().uuidString.prefix(5))")
        let mp = try ArchiveImage.attach(image)
        var c = Config(quarantineRoot: mp.appendingPathComponent("Archive").path, retentionDays: 30)
        c.containerImage = image.path
        c.volumeUUID = QuarantineStore.volumeUUID(of: mp)
        return (QuarantineStore(config: c), c, mp)
    }

    /// A copy that crash recovery kept "for a manual look" may be the only one: it is migrated too,
    /// and the old folder is not deleted unless that copy is in the image.
    func testMigrationKeepsFailedItemsDataAndCleanupChecksIt() throws {
        try write("a.dmg", "only copy")
        let oldConfig = Config(quarantineRoot: mount.appendingPathComponent("Quarantine").path, retentionDays: 30)
        let old = QuarantineStore(config: oldConfig)
        let (dir, m0) = try old.quarantine(try assessAll(), sourceRoot: source)
        var m = m0
        m.items[0].status = .failed
        m.items[0].note = "копия не совпадает с записанной суммой — ничего не удалено, проверьте вручную"
        try old.saveManifest(m, in: dir)

        let (new, c, mp) = try makeImageStore()
        defer { try? ArchiveImage.detach(mp) }
        XCTAssertEqual(try ArchiveMigration.migrate(from: old, to: new, newConfig: c).problems, [])
        let nb = try new.batches()[0]
        XCTAssertEqual(try String(contentsOf: nb.dir.appendingPathComponent(m.items[0].storedRelPath)), "only copy")
        XCTAssertEqual(nb.manifest.items[0].status, .failed, "status carried over for the manual look")

        // if the image copy goes missing, the old one is not deleted
        try fm.removeItem(at: nb.dir.appendingPathComponent(m.items[0].storedRelPath))
        XCTAssertThrowsError(try ArchiveMigration.removeOld(oldRoot: URL(fileURLWithPath: oldConfig.quarantineRoot), newStore: new, apply: true))
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent(m.items[0].storedRelPath)), "only copy")
    }

    /// A link that cannot be repointed means no switch at all, and every link goes back.
    func testMigrationDoesNotSwitchWhenALinkCannotBeRepointed() throws {
        try write("ok/a.dmg", "a")
        try write("locked/b.dmg", "b")
        let oldConfig = Config(quarantineRoot: mount.appendingPathComponent("Quarantine").path, retentionDays: 30)
        try AppFiles.save(oldConfig, to: AppFiles.configURL)
        let old = QuarantineStore(config: oldConfig)
        let picks = try Scanner().scan(root: source.appendingPathComponent("ok")) + Scanner().scan(root: source.appendingPathComponent("locked"))
        let list = Scorer(now: Date().addingTimeInterval(400 * day)).assess(picks)
        let (dir, m) = try old.quarantine(list, sourceRoot: source, leaveAlias: { _ in true })
        XCTAssertEqual(m.items.filter { $0.aliasPath != nil && $0.symlinkPath != nil }.count, 2)
        let locked = source.appendingPathComponent("locked")
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }

        let (new, c, mp) = try makeImageStore()
        defer { try? ArchiveImage.detach(mp) }
        let r = try ArchiveMigration.migrate(from: old, to: new, newConfig: c)
        XCTAssertFalse(r.problems.isEmpty)
        XCTAssertNil(AppFiles.load(Config.self, from: AppFiles.configURL)?.containerImage, "config not switched")
        for e in m.items {
            let stored = dir.appendingPathComponent(e.storedRelPath)
            XCTAssertTrue(QuarantineStore.isOurAlias(URL(fileURLWithPath: e.aliasPath!), pointingTo: stored), "\(e.name): alias back on the old archive")
            XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: e.symlinkPath!)), e.name == "a.dmg" ? "a" : "b")
        }
    }

    func testImageLeftAttachedWithoutItsVolumeIsReattached() throws {
        // what a pulled-out disk leaves behind: the image's devices stay, its volume is gone
        let host = mount.appendingPathComponent("SSD")
        try fm.createDirectory(at: host, withIntermediateDirectories: true)
        let image = host.appendingPathComponent("stale.sparsebundle")
        try ArchiveImage.create(at: image, volumeName: "AICstale\(UUID().uuidString.prefix(4))")
        let mp = try ArchiveImage.attach(image)
        try Data("kept".utf8).write(to: mp.appendingPathComponent("probe.txt"))
        try run("/usr/sbin/diskutil", ["unmount", "force", mp.path])
        XCTAssertNil(ArchiveImage.mountPoint(of: image))
        let stale = ArchiveImage.staleAttachments(of: image)
        XCTAssertFalse(stale.isEmpty, "devices still attached without a volume")
        let again = try ArchiveImage.attach(image)
        defer { try? ArchiveImage.detach(again) }
        XCTAssertEqual(try String(contentsOf: again.appendingPathComponent("probe.txt"), encoding: .utf8), "kept")
        XCTAssertTrue(ArchiveImage.staleAttachments(of: image).isEmpty)
    }

    func testGitProjectRoundTripThroughAnImageOnAnotherDisk() throws {
        let fresh = mount.appendingPathComponent("SSD")
        try fm.createDirectory(at: fresh, withIntermediateDirectories: true)
        let c = try Cleaner.setup(quarantine: fresh, retentionDays: 30)
        defer { if let mp = ArchiveImage.mountPoint(of: URL(fileURLWithPath: c.containerImage!)) { try? ArchiveImage.detach(mp) } }
        XCTAssertTrue(c.containerImage!.contains(Cleaner.machineID), "per-machine image on a shared disk")
        let repo = try makeGitProject(in: source)
        let before = try GitState(repo)
        let p = try XCTUnwrap(try assessAll().first { $0.item.name == "proj" })
        let store = QuarantineStore(config: c)
        let (_, m) = try store.quarantine([p], sourceRoot: source)
        let e = try XCTUnwrap(m.items.first)
        XCTAssertEqual(e.status, .quarantined, e.note ?? "")
        XCTAssertNotNil(e.contentHash, "copied to another disk and verified byte for byte")
        XCTAssertTrue(try String(contentsOf: repo.appendingPathComponent("AGENTS.md"), encoding: .utf8).contains(c.containerImage!))
        var fb = Feedback()
        _ = try store.restore(batchId: m.batchId, feedback: &fb)
        XCTAssertEqual(try GitState(repo), before)
        XCTAssertEqual(try fm.attributesOfItem(atPath: repo.appendingPathComponent("run.sh").path)[.posixPermissions] as? Int, 0o755)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: repo.appendingPathComponent("main-link").path), "src/main.py")
    }

    func testSetupChoosesImageOnExFATAndKeepsAnExistingArchive() throws {
        // exFAT folder with nothing in it → image
        let fresh = mount.appendingPathComponent("Fresh")
        try fm.createDirectory(at: fresh, withIntermediateDirectories: true)
        XCTAssertEqual(Cleaner.plan(for: fresh).kind, .image)
        let c = try Cleaner.setup(quarantine: fresh, retentionDays: 30)
        defer { if let mp = ArchiveImage.mountPoint(of: URL(fileURLWithPath: c.containerImage!)) { try? ArchiveImage.detach(mp) } }
        XCTAssertEqual(c.containerImage, fresh.appendingPathComponent(Cleaner.imageFileName()).path, "on a shared disk the image is named after this Mac")
        XCTAssertTrue(fm.fileExists(atPath: QuarantineStore(config: c).root.path))

        // exFAT folder that already holds a plain archive → stays plain (nothing orphaned)
        let oldArchive = mount.appendingPathComponent("Old")
        try write("a.dmg", "a")
        _ = try QuarantineStore(config: Config(quarantineRoot: oldArchive.path)).quarantine(try assessAll(), sourceRoot: source)
        let p = Cleaner.plan(for: oldArchive)
        XCTAssertEqual(p.kind, .plain)
        XCTAssertEqual(p.existingPlainBatches, 1)
    }

    /// Two images with the same volume name: the second mounts as "Name 1". Each archive must still
    /// find its own folder — the mount point is looked up, never stored.
    func testImageArchiveFollowsItsMountPointWhateverItIsCalled() throws {
        let name = "AICS\(UUID().uuidString.prefix(5))"
        let imgA = mount.appendingPathComponent("A.sparsebundle"), imgB = mount.appendingPathComponent("B.sparsebundle")
        try ArchiveImage.create(at: imgA, maxSize: "100m", volumeName: name)
        try ArchiveImage.create(at: imgB, maxSize: "100m", volumeName: name)
        let mpA = try ArchiveImage.attach(imgA)
        let mpB = try ArchiveImage.attach(imgB)
        defer { try? ArchiveImage.detach(mpA); try? ArchiveImage.detach(mpB) }
        XCTAssertNotEqual(mpA.path, mpB.path, "same volume name, different mount points")
        var cB = Config(quarantineRoot: "/Volumes/\(name)/Archive")   // stale/legacy path on purpose
        cB.containerImage = imgB.path
        cB.volumeUUID = QuarantineStore.volumeUUID(of: mpB)
        let storeB = QuarantineStore(config: cB)
        XCTAssertEqual(storeB.root.path, mpB.appendingPathComponent("Archive").path, "legacy config: subpath derived")
        try storeB.prepareRoot()
        try write("b.dmg", "b")
        let (dir, _) = try storeB.quarantine(try assessAll(), sourceRoot: source, leaveAlias: { _ in true })
        XCTAssertTrue(dir.path.hasPrefix(mpB.path), "batch went into image B, not into the other volume of the same name")
        // detach both; B comes back alone, so it now gets the plain name instead of "… 1"
        try ArchiveImage.detach(mpB)
        try ArchiveImage.detach(mpA)
        let r = try storeB.prepareRoot(create: false)
        XCTAssertNotEqual(r.deletingLastPathComponent().path, mpB.path, "mounted under another name this time")
        XCTAssertTrue(fm.fileExists(atPath: r.appendingPathComponent(dir.lastPathComponent).path))
        XCTAssertEqual(try String(contentsOf: source.appendingPathComponent("b.dmg")), "b",
                       "the symbolic link left in place follows the image to its new mount point")
        if let now = ArchiveImage.mountPoint(of: imgB) { try? ArchiveImage.detach(now) }
    }

    func testVolumePinning() throws {
        let uuid = QuarantineStore.volumeUUID(of: mount)
        XCTAssertNotNil(uuid)
        let ok = QuarantineStore(config: Config(quarantineRoot: mount.appendingPathComponent("Q").path, volumeUUID: uuid))
        XCTAssertNoThrow(try ok.prepareRoot())
        let other = QuarantineStore(config: Config(quarantineRoot: base.appendingPathComponent("Q").path, volumeUUID: uuid))
        XCTAssertThrowsError(try other.prepareRoot(), "same path name on another disk must be refused")
    }
}


final class DiskMapTests: SandboxTestCase {
    func blob(_ rel: String, mb: Int) throws {
        let u = source.appendingPathComponent(rel)
        try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: mb << 20).write(to: u)
    }

    func testSizesThresholdOtherHardLinksAndSymlinks() throws {
        try blob("Big/a.bin", mb: 6)
        try blob("Big/Inner/b.bin", mb: 5)
        try blob("Small/c.bin", mb: 1)
        try blob("loose.bin", mb: 4)
        try fm.linkItem(at: source.appendingPathComponent("Big/a.bin"), to: source.appendingPathComponent("Big/a-hardlink.bin"))
        try fm.createSymbolicLink(at: source.appendingPathComponent("Big/link-to-base"), withDestinationURL: base)
        let root = DiskMap.scan(root: source, keepThreshold: 3 << 20)
        let mb = { (n: Int64) in Int((Double(n) / 1_048_576).rounded()) }
        XCTAssertEqual(mb(root.size), 16, "6+5+1+4, hard link counted once, symlink not followed")
        let names = root.children.map(\.name)
        XCTAssertEqual(names, ["Big", "loose.bin"], "largest first; Small (1 MB) is below the threshold")
        XCTAssertEqual(mb(root.otherSize), 1)
        let big = root.children[0]
        XCTAssertEqual(mb(big.size), 11)
        XCTAssertEqual(Set(big.children.map(\.name)), ["a.bin", "Inner"])
        XCTAssertTrue(big.parent === root)
    }

    func testUnreadableFolderDoesNotLoseTheRest() throws {
        try blob("A/before.bin", mb: 4)
        try blob("A/Locked/secret.bin", mb: 1)
        try blob("A/Z-after.bin", mb: 5)
        let locked = source.appendingPathComponent("A/Locked")
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        DiskMap.parallelDepth = 0   // one fts walk over everything, like a deep subtree
        defer { DiskMap.parallelDepth = 2 }
        let root = DiskMap.scan(root: source, keepThreshold: 3 << 20)
        XCTAssertEqual(Int((Double(root.size) / 1_048_576).rounded()), 9, "sizes after the unreadable folder still counted")
        XCTAssertEqual(root.unreadable, 1)
        XCTAssertEqual(root.children.first?.name, "A")
    }

    func testGraftedSubtreesAreNotWalkedAgainAndTotalsMatch() throws {
        try blob("A/deep/x.bin", mb: 6)
        try blob("A/deep/y.bin", mb: 2)
        try blob("A/z.bin", mb: 4)
        try blob("B/w.bin", mb: 5)
        DiskMap.parallelDepth = 0
        defer { DiskMap.parallelDepth = 2 }
        let plain = DiskMap.scan(root: source, keepThreshold: 1 << 20)
        let deep = try XCTUnwrap(plain.find(source.appendingPathComponent("A/deep").path))
        // a graft must come back exactly where the walk would have counted it (FTS_SKIP + post-order)
        let fake = deep.copy()
        let grafted = try XCTUnwrap(DiskMap.scanTree(source.path, rootDev: statDev(source),
                                                     keep: 1 << 20, maxChildren: 60, hardLinks: HardLinkSet(),
                                                     progress: DiskScanProgress(), grafts: [fake.path: fake]))
        XCTAssertEqual(grafted.size, plain.size)
        XCTAssertEqual(grafted.find(source.appendingPathComponent("B").path)?.size,
                       plain.find(source.appendingPathComponent("B").path)?.size, "the folders after the graft are not lost")
    }

    func statDev(_ u: URL) -> dev_t { var st = stat(); lstat(u.path, &st); return st.st_dev }

    func testSmartScanRemembersShowsAtOnceStopsAtCoverageAndCompletesExactly() throws {
        try blob("Huge/a.bin", mb: 12)
        try blob("Huge/b.bin", mb: 8)
        try blob("Mid/c.bin", mb: 3)
        for i in 0..<12 { try blob("small\(i)/f.bin", mb: 0) }
        try blob("tiny/t.bin", mb: 1)
        let truth = DiskMap.scan(root: source, keepThreshold: 1 << 20)

        // 1st: nothing remembered — a complete scan, top-level folders appear as they finish
        var updates = 0
        let first = SmartMapScan(root: source, memory: MapMemory(), priorityPaths: [])
        first.keepThreshold = 1 << 20
        first.memoryMinSize = 1 << 20
        first.onUpdate = { _, _ in updates += 1 }
        let (t1, s1) = first.run(deep: false)
        XCTAssertTrue(s1.complete)
        XCTAssertEqual(t1.size, truth.size)
        XCTAssertGreaterThan(updates, 1, "partial maps while scanning")

        // 2nd: remembered — the map is there before anything is measured; the big folder first; stop at 80 %
        let memory = MapMemory.load()
        XCTAssertNotNil(memory.roots[source.standardizedFileURL.path])
        try blob("Huge/new.bin", mb: 4)   // the disk changed meanwhile
        let truth2 = DiskMap.scan(root: source, keepThreshold: 1 << 20)
        let second = SmartMapScan(root: source, memory: memory, priorityPaths: [])
        second.keepThreshold = 1 << 20
        second.memoryMinSize = 1 << 20
        second.unitMin = 10 << 20
        var firstMap: DiskNode?
        second.onUpdate = { t, _ in if firstMap == nil { firstMap = t } }
        let (t2, s2) = second.run(deep: false)
        XCTAssertNotNil(firstMap?.find(source.appendingPathComponent("Huge").path), "shown from memory at once")
        XCTAssertTrue(firstMap?.estimated == true)
        XCTAssertTrue(s2.stoppedAtCoverage, "\(String(describing: s2.coverage))")
        XCTAssertFalse(s2.complete)
        XCTAssertEqual(t2.find(source.appendingPathComponent("Huge").path)?.size,
                       truth2.find(source.appendingPathComponent("Huge").path)?.size, "the big folder is re-measured")
        XCTAssertFalse(t2.find(source.appendingPathComponent("Huge").path)?.estimated ?? true)

        // "Досчитать остальное": exact again, the re-measured part reused
        let (t3, s3) = second.runRest()
        XCTAssertTrue(s3.complete)
        XCTAssertEqual(t3.size, truth2.size)
        XCTAssertEqual(t3.children.map(\.name), truth2.children.map(\.name))
        XCTAssertFalse(t3.estimated)

        // Deep Scan never stops early
        let deep = SmartMapScan(root: source, memory: MapMemory.load(), priorityPaths: [])
        deep.keepThreshold = 1 << 20
        deep.unitMin = 10 << 20
        let (t4, s4) = deep.run(deep: true)
        XCTAssertTrue(s4.complete)
        XCTAssertEqual(t4.size, truth2.size)
    }

    func testMemoryOfNestedPlacesIsSharedBothWays() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        var m = MapMemory()
        // the home folder scanned on its own
        let home = DiskNode.test(path: "/Users/x", size: 1000, children: [
            .test(path: "/Users/x/Projects", size: 800, children: [.test(path: "/Users/x/Projects/big", size: 500)]),
        ])
        m.remember(home, complete: true, minSize: 1, date: t0)
        // whole Mac (firmlinked spelling) gets it as its own part
        let mac = m.tree(for: "/System/Volumes/Data")
        XCTAssertEqual(mac?.find("/System/Volumes/Data/Users/x/Projects/big")?.size, 500)
        XCTAssertEqual(mac?.find("/System/Volumes/Data/Users")?.size, 1000, "parents in between are created")
        // and the whole-Mac scan, once newer, serves the home folder
        let whole = DiskNode.test(path: "/System/Volumes/Data", size: 5000, children: [
            .test(path: "/System/Volumes/Data/Users", size: 1200, children: [
                .test(path: "/System/Volumes/Data/Users/x", size: 1100, children: [
                    .test(path: "/System/Volumes/Data/Users/x/Movies", size: 300)]),
            ]),
        ])
        m.remember(whole, complete: true, minSize: 1, date: t0.addingTimeInterval(60))
        let h = m.entries(for: "/Users/x")
        XCTAssertEqual(h.total, 1100, "newest covering scan wins")
        XCTAssertTrue(h.entries.contains { $0.path == "/Users/x/Movies" })
        XCTAssertFalse(h.entries.contains { $0.path.hasPrefix("/System") })
        XCTAssertEqual(m.tree(for: "/Users/x")?.find("/Users/x/Movies")?.size, 300)
        XCTAssertNil(m.tree(for: "/Volumes/Other"))
        // the whole Mac rescanned from its own memory (with the home folder's inside): no runaway
        let again = m.tree(for: "/System/Volumes/Data")
        XCTAssertEqual(again?.size, 5000)
        XCTAssertNotNil(again?.find("/System/Volumes/Data/Users/x/Movies"))
        XCTAssertNil(again?.find("/System/Volumes/Data/"), "no node for the root with a trailing slash")
        XCTAssertEqual(m.entries(for: "/System/Volumes/Data").entries.filter { $0.path == "/System/Volumes/Data" }.count, 1)
        XCTAssertNotNil(m.tree(for: "/"))
    }

    func testPriorityFoldersComeFirstAndNeverTwice() {
        var m = MapMemory()
        let r = DiskNode.test(path: "/r", size: 100, children: [
            .test(path: "/r/A", size: 60, children: [.test(path: "/r/A/A1", size: 50)]),
            .test(path: "/r/B", size: 30),
        ])
        m.remember(r, complete: true, minSize: 1)
        let s = SmartMapScan(root: URL(fileURLWithPath: "/r"), memory: m, priorityPaths: ["/r/B/cache", "/elsewhere"])
        s.unitMin = 20
        // the fake folders do not exist on disk: only existing ones count
        XCTAssertEqual(s.priorityUnits(), [])
        XCTAssertEqual(m.tree(for: "/r")?.find("/r/A/A1")?.size, 50)
        XCTAssertEqual(m.tree(for: "/r")?.find("/r/A")?.otherSize, 10, "remembered parent keeps the unremembered rest")
    }

    func testCancelStopsEarly() throws {
        for i in 0..<50 { try blob("d\(i)/f.bin", mb: 0) }
        let p = DiskScanProgress()
        p.cancel()
        _ = DiskMap.scan(root: source, progress: p)
        XCTAssertLessThan(p.items, 50)
    }

    func testBubblesDoNotOverlap() {
        let values: [Double] = [900, 400, 300, 120, 80, 80, 40, 20, 10, 5, 5, 2]
        let c = BubblePack.pack(values)
        XCTAssertEqual(c.count, values.count)
        for i in 0..<c.count {
            XCTAssertEqual(c[i].r * c[i].r * .pi, values[i], accuracy: 0.001)
            for j in (i + 1)..<c.count {
                XCTAssertGreaterThanOrEqual(hypot(c[i].x - c[j].x, c[i].y - c[j].y), c[i].r + c[j].r - 1e-6)
            }
        }
    }
}

final class FolderJudgeTests: XCTestCase {
    let now = Date()

    func tempDir() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("fp-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: u) }
        return u
    }

    func write(_ u: URL, _ rel: String) throws {
        let f = u.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: f)
    }

    func testProfileSeesMarkersSiblingsAndSkipsToolFolders() throws {
        let proj = try tempDir()
        try write(proj, "package.json")
        try write(proj, "node_modules/a/index.js")
        try write(proj, "node_modules/a/deep/b.js")
        try write(proj, "node_modules/.env")
        let p = try XCTUnwrap(FolderProfile.build(proj.appendingPathComponent("node_modules"), now: now))
        XCTAssertEqual(p.siblingProjectFiles, ["package.json"])
        XCTAssertEqual(p.topEntries, [".env", "a/"])
        XCTAssertTrue(p.markers.contains(".env"), "secrets are flagged")
        XCTAssertEqual(p.newestChangeDays, 0)

        let whole = try XCTUnwrap(FolderProfile.build(proj, now: now))
        XCTAssertTrue(whole.markers.contains("node_modules/"))
        XCTAssertTrue(whole.markers.contains("package.json"))
        XCTAssertFalse(whole.extensions.contains { $0.hasPrefix("js:") }, "node_modules insides are not walked")
    }

    func testProfileSamplesHugeFolders() throws {
        let d = try tempDir()
        for i in 0..<35 { try write(d, "f\(i).txt") }
        let p = try XCTUnwrap(FolderProfile.build(d, now: now, maxWalk: 10))
        XCTAssertTrue(p.sampled)
        XCTAssertEqual(p.topEntryCount, 35)
        XCTAssertEqual(p.topEntries.count, FolderProfile.maxNames + 1, "names capped with a '… ещё' line")
        XCTAssertNil(FolderProfile.build(d.appendingPathComponent("f1.txt")), "files have no profile")
    }

    func testAIPathHidesAccountName() {
        XCTAssertEqual(aiPath("/Users/u/Projects/a", home: "/Users/u"), "~/Projects/a")
        XCTAssertEqual(aiPath("/Users/u", home: "/Users/u"), "~")
        XCTAssertEqual(aiPath("/Volumes/SSD/x/y/z", home: "/Users/u"), "…/x/y/z")
    }

    func testDecodeToleratesFenceAndOptionalFields() throws {
        let a = try AdvisorPrompt.decode("```json\n{\"items\":[{\"id\":1,\"verdict\":\"quarantine\",\"reason\":\"кэш\",\"regenerable\":true,\"recreate\":\"npm ci\"}]}\n```")
        XCTAssertEqual(a.first?.recreate, "npm ci")
        let b = try AdvisorPrompt.decode(#"{"items":[{"id":2,"verdict":"keep","reason":"нужен"}]}"#)
        XCTAssertNil(b.first?.regenerable)
        XCTAssertThrowsError(try AdvisorPrompt.decode("не JSON"))
    }

    func testClaudeCLIResult() throws {
        let ok = #"{"type":"result","is_error":false,"result":"","structured_output":{"items":[{"id":1,"verdict":"review","reason":"скан","regenerable":false,"recreate":""}]}}"#
        XCTAssertEqual(try CLIAdvisor.parseClaude(ok, status: 0, err: "").first?.verdict, "review")
        let text = #"{"type":"result","is_error":false,"result":"{\"items\":[{\"id\":1,\"verdict\":\"keep\",\"reason\":\"a\"}]}"}"#
        XCTAssertEqual(try CLIAdvisor.parseClaude(text, status: 0, err: "").first?.verdict, "keep")
        let expired = #"{"type":"result","is_error":true,"result":"Failed to authenticate: OAuth session expired"}"#
        XCTAssertThrowsError(try CLIAdvisor.parseClaude(expired, status: 1, err: ""))
        XCTAssertThrowsError(try CLIAdvisor.parseClaude("", status: 127, err: "not found"))
    }

    func testSchemaRequiresEveryField() {
        // strict structured output (Codex) refuses a schema with optional properties
        let items = ((AdvisorPrompt.schema["properties"] as! [String: Any])["items"] as! [String: Any])["items"] as! [String: Any]
        XCTAssertEqual(Set(items["required"] as! [String]), Set((items["properties"] as! [String: Any]).keys))
    }

    func testRecreateHintReachesReason() {
        var list = Scorer(now: now).assess([makeItem("node_modules", idle: 400, size: 1 << 30, dir: true, now: now)])
        let (_, ids) = AdvisorMerge.inputs(for: list, now: now)
        AdvisorMerge.apply([Advice(id: 1, verdict: "quarantine", reason: "зависимости", regenerable: true, recreate: "npm ci в ~/p")],
                           to: &list, ids: ids)
        XCTAssertEqual(list[0].aiVerdict, "quarantine")
        XCTAssertEqual(list[0].aiRecreate, "npm ci в ~/p")
        XCTAssertTrue(list[0].aiReason?.contains("Восстановить: npm ci в ~/p") == true)
        // no hint without regenerable
        var l2 = Scorer(now: now).assess([makeItem("old", idle: 400, dir: true, now: now)])
        AdvisorMerge.apply([Advice(id: 1, verdict: "review", reason: "?", regenerable: false, recreate: "x")], to: &l2, ids: ids)
        XCTAssertNil(l2[0].aiRecreate)
    }

    func testJudgeNeverOffersSystemHomeOrSecrets() {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.resolvingSymlinksInPath().path
        XCTAssertNotNil(Cleaner.systemProtection("/System/Library"))
        XCTAssertNotNil(Cleaner.systemProtection("/Applications/Safari.app"))
        XCTAssertNotNil(Cleaner.systemProtection(home))
        XCTAssertNotNil(Cleaner.systemProtection(home + "/Documents"))
        XCTAssertNotNil(Cleaner.systemProtection(home + "/.ssh"))
        XCTAssertNotNil(Cleaner.systemProtection(home + "/Library/Mail"))
        XCTAssertNil(Cleaner.systemProtection(home + "/Library/Caches/com.x"))
        XCTAssertNil(Cleaner.systemProtection(home + "/Library/Developer/Xcode/DerivedData"))
        XCTAssertNil(Cleaner.systemProtection(home + "/Documents/old"))
        XCTAssertNil(Cleaner.systemProtection(home + "/Projects/a/node_modules"))
    }

    func testOldConfigGetsCodexAccounts() throws {
        let c = try JSONDecoder().decode(Config.self, from: Data(#"{"quarantineRoot":"/tmp/q"}"#.utf8))
        XCTAssertEqual(c.ai.provider, .codex)
        XCTAssertEqual(c.ai.codexHomes, ["~/.codex"])
        let bad = try JSONDecoder().decode(Config.self, from: Data(#"{"quarantineRoot":"/tmp/q","ai":{"provider":"gemini"}}"#.utf8))
        XCTAssertEqual(bad.ai.provider, .codex, "unknown provider falls back, config still loads")
    }

    func testCLIAdvisorTriesNextAccount() throws {
        // a fake "codex" that fails for the first account and answers for the second
        let bin = try tempDir()
        let script = bin.appendingPathComponent("codex")
        try """
        #!/bin/sh
        cat > /dev/null
        if [ "$CODEX_HOME" = "/acc/one" ]; then echo "usage limit reached" >&2; exit 1; fi
        out=""; while [ $# -gt 0 ]; do [ "$1" = "-o" ] && out="$2"; shift; done
        printf '{"items":[{"id":1,"verdict":"keep","reason":"ok","regenerable":false,"recreate":""}]}' > "$out"
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        var s = AISettings()
        s.codexHomes = ["/acc/one", "/acc/two"]
        let adv = CLIAdvisor(settings: s)
        adv.binaryOverride = script.path
        let r = try adv.ask("x")
        XCTAssertEqual(r.first?.verdict, "keep")
        XCTAssertEqual(adv.lastUsed, "codex · /acc/two")
        XCTAssertTrue(adv.skipped.first?.contains("usage limit") == true)
    }

    func testExplainNeverLetsAIArchiveProtected() throws {
        let bin = try tempDir()
        let script = bin.appendingPathComponent("codex")
        try """
        #!/bin/sh
        cat > /dev/null
        out=""; while [ $# -gt 0 ]; do [ "$1" = "-o" ] && out="$2"; shift; done
        printf '{"what":"кэш","lastUsed":"давно","usedBy":"никто","ifArchived":"ничего","answer":"удаляйте","verdict":"delete","recreate":"","confidence":"high"}' > "$out"
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let adv = CLIAdvisor(settings: AISettings())
        adv.binaryOverride = script.path
        let d = try tempDir()
        var e = try XCTUnwrap(FolderEvidence.gather(d, config: nil, lsofTimeout: 5))
        XCTAssertEqual(e.openNow, [])
        XCTAssertNotNil(e.protectedReason, "a folder written to just now is protected")
        e.protectedReason = nil
        XCTAssertEqual(try FolderExplain.ask(e, question: nil, advisor: adv).verdict, "delete")
        e.protectedReason = "системная папка"
        let x = try FolderExplain.ask(e, question: "можно?", advisor: adv)
        XCTAssertEqual(x.verdict, "keep")
        XCTAssertTrue(x.ifArchived.contains("системная папка"))
        XCTAssertTrue(try FolderExplain.message(e, question: "  ").contains("что это за папка"), "empty question gets the default one")
    }

    func testOwningAppFromBundleID() {
        XCTAssertTrue(FolderEvidence.owningApp(for: URL(fileURLWithPath: "/Users/u/Library/Caches/com.apple.Safari"))?.contains("Safari.app") == true)
        XCTAssertNil(FolderEvidence.owningApp(for: URL(fileURLWithPath: "/Users/u/Projects/app")))
    }
}

final class SharedDiskTests: XCTestCase {
    func tempDir() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("ssd-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: u) }
        return u.standardizedFileURL
    }

    func testEveryMacGetsItsOwnArchiveEvenWithTheSameName() throws {
        let ssd = try tempDir()
        let a = Cleaner.plan(for: ssd, machine: "MacBook Pro", id: "AAAA1111", shared: true)
        let b = Cleaner.plan(for: ssd, machine: "MacBook Pro", id: "BBBB2222", shared: true)
        XCTAssertTrue(a.machineScoped)
        XCTAssertEqual(a.folder.lastPathComponent, "MacBook Pro · AAAA1111 — AICleaner Archive")
        XCTAssertEqual(b.folder.lastPathComponent, "MacBook Pro · BBBB2222 — AICleaner Archive")
        XCTAssertNil(a.foreignOwner)
        XCTAssertEqual(a.volumeName, "MacBook Pro · AAAA1111 — AICleaner Archive")
    }

    func testRenamedMacFindsItsArchiveByID() throws {
        let ssd = try tempDir()
        try FileManager.default.createDirectory(at: ssd.appendingPathComponent("Old Name · AAAA1111 — AICleaner Archive"), withIntermediateDirectories: true)
        let p = Cleaner.plan(for: ssd, machine: "New Name", id: "AAAA1111", shared: true)
        XCTAssertEqual(p.folder.lastPathComponent, "Old Name · AAAA1111 — AICleaner Archive")
        let other = Cleaner.plan(for: ssd, machine: "Old Name", id: "CCCC3333", shared: true)
        XCTAssertEqual(other.folder.lastPathComponent, "Old Name · CCCC3333 — AICleaner Archive", "same name, other Mac: its own")
    }

    func testPickedFolderIsUsedAsIsAndForeignIsRefusedByID() throws {
        let ssd = try tempDir()
        let mine = ssd.appendingPathComponent("Mac A · AAAA1111 — AICleaner Archive")
        let p = Cleaner.plan(for: mine, machine: "Renamed", id: "AAAA1111", shared: true)
        XCTAssertEqual(p.folder.path, mine.path, "no nesting of the per-machine folder")
        XCTAssertNil(p.foreignOwner)
        XCTAssertEqual(Cleaner.plan(for: mine, machine: "Mac A", id: "BBBB2222", shared: true).foreignOwner, "Mac A · AAAA1111",
                       "same name, different ID: someone else's")
        XCTAssertEqual(Cleaner.plan(for: ssd.appendingPathComponent("Mac A · AAAA1111 — AICleaner Archive.sparsebundle"),
                                    machine: "Mac B", id: "BBBB2222", shared: true).foreignOwner, "Mac A · AAAA1111")
        let mineImage = Cleaner.plan(for: ssd.appendingPathComponent("Mac A · AAAA1111 — AICleaner Archive.sparsebundle"),
                                     machine: "Mac A", id: "AAAA1111", shared: true)
        XCTAssertEqual(mineImage.kind, .image)
        XCTAssertEqual(mineImage.image?.lastPathComponent, "Mac A · AAAA1111 — AICleaner Archive.sparsebundle")
    }

    func testExistingArchiveKeepsItsLayout() throws {
        let ssd = try tempDir()
        let batch = ssd.appendingPathComponent("20261101-120000")
        try FileManager.default.createDirectory(at: batch, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: batch.appendingPathComponent("manifest.json"))
        let p = Cleaner.plan(for: ssd, machine: "Mac A", id: "AAAA1111", shared: true)
        XCTAssertFalse(p.machineScoped, "an archive already here (this Mac's from before) is never orphaned")
        XCTAssertEqual(p.folder.path, ssd.path)
        XCTAssertEqual(p.existingPlainBatches, 1)
    }

    func testLocalFolderIsNotScoped() throws {
        let d = try tempDir()
        let p = Cleaner.plan(for: d, machine: "Mac A", id: "AAAA1111", shared: false)
        XCTAssertFalse(p.machineScoped)
        XCTAssertEqual(p.folder.path, d.path)
    }

    func testOwnerParsingAndMachineID() throws {
        XCTAssertEqual(Cleaner.archiveOwner("MacBook Pro (2) · 3F9A12BC — AICleaner Archive"),
                       Cleaner.ArchiveOwner(name: "MacBook Pro (2)", id: "3F9A12BC"))
        XCTAssertEqual(Cleaner.archiveOwner("iMac · 0A0B0C0D — AICleaner Archive.sparsebundle")?.id, "0A0B0C0D")
        XCTAssertEqual(Cleaner.archiveOwner("iMac — AICleaner Archive"), Cleaner.ArchiveOwner(name: "iMac", id: nil))
        XCTAssertNil(Cleaner.archiveOwner("AICleaner Archive.sparsebundle"))
        XCTAssertNil(Cleaner.archiveOwner(" — AICleaner Archive"))
        XCTAssertTrue(Cleaner.machineID.range(of: "^[0-9A-F]{8}$", options: .regularExpression) != nil)
        XCTAssertEqual(Cleaner.machineID, Cleaner.machineID, "stable")
        XCTAssertTrue(Cleaner.machineArchiveName().hasPrefix(Cleaner.machineName + " · " + Cleaner.machineID))
        let ssd = try tempDir()
        for n in ["iMac · 0A0B0C0D — AICleaner Archive.sparsebundle", "Mac A · AAAA1111 — AICleaner Archive", "photos"] {
            try FileManager.default.createDirectory(at: ssd.appendingPathComponent(n), withIntermediateDirectories: true)
        }
        XCTAssertEqual(Set(Cleaner.machineArchives(in: ssd).values.compactMap(\.id)), ["0A0B0C0D", "AAAA1111"])
    }

    func testSetupRefusesAnotherMacsArchive() throws {
        let ssd = try tempDir()
        let other = ssd.appendingPathComponent("Some Other Mac · 00000000 — AICleaner Archive")
        XCTAssertThrowsError(try Cleaner.setup(quarantine: other, retentionDays: 30)) { e in
            XCTAssertTrue("\(e)".contains("другого компьютера"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: other.path), "nothing created")
    }

    func testRenamePlanOnlyForImagesWithoutID() {
        var c = Config(quarantineRoot: "/tmp/x")
        XCTAssertThrowsError(try Cleaner.machineRenamePlan(c), "plain archive: nothing to rename")
        c.containerImage = "/Volumes/SSD/Mac A · AAAA1111 — AICleaner Archive.sparsebundle"
        XCTAssertThrowsError(try Cleaner.machineRenamePlan(c), "already has an ID")
    }
}

/// The hash as it was computed before threads came in: stored hashes must keep matching.
func sequentialTreeHash(_ url: URL) throws -> String {
    var lines: [String] = []
    let base = url.standardizedFileURL.path
    let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [])
    while let u = e?.nextObject() as? URL {
        if Hashing.isNoise(u.lastPathComponent) { continue }
        let rel = String(u.standardizedFileURL.path.dropFirst(base.count)).precomposedStringWithCanonicalMapping
        let v = try u.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        if v.isSymbolicLink == true {
            lines.append("L \(rel) \((try? FileManager.default.destinationOfSymbolicLink(atPath: u.path)) ?? "")")
        } else if v.isDirectory == true {
            lines.append("D \(rel)")
        } else {
            let d = try Data(contentsOf: u)
            lines.append("F \(rel) \(SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined())")
        }
    }
    lines.sort()
    return SHA256.hash(data: Data(lines.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
}


final class ParallelTransferTests: SandboxTestCase {
    func sequentialHash(_ url: URL) throws -> String { try sequentialTreeHash(url) }

    func richTree() throws -> URL {
        let root = source.appendingPathComponent("Проект")
        for i in 0..<300 { try write("Проект/many/f\(i).txt", "file \(i)") }
        try write("Проект/a/b/c/deep.txt", "deep")
        try write("Проект/._real", "a real file named like a sidecar")
        let big = root.appendingPathComponent("big.bin")
        try Data((0..<(3 << 20)).map { UInt8($0 & 0xff) }).write(to: big)
        try fm.createDirectory(at: root.appendingPathComponent("empty"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("link").path, withDestinationPath: "a/b/c/deep.txt")
        let ro = try write("Проект/ro.txt", "read only")
        try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: ro.path)
        let exe = try write("Проект/run.sh", "#!/bin/sh")
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
        try write("Проект/locked/inner.txt", "inside a read-only folder")
        setXattr(root.appendingPathComponent("a"), "user.dirnote", "on a folder")
        setXattr(big, "com.apple.quarantine", "0083;5f000000;Safari;")
        chflags(root.appendingPathComponent("a/b/c/deep.txt").path, UInt32(UF_HIDDEN))
        let old = Date(timeIntervalSince1970: 1_600_000_000)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: root.appendingPathComponent("a/b").path)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: ro.path)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.appendingPathComponent("locked").path)
        return root
    }

    func testCopyKeepsContentPermissionsDatesAttributesAndLinks() throws {
        let src = try richTree()
        let dst = base.appendingPathComponent("Copy")
        let mon = TransferMonitor()
        var sawLanes = 0
        mon.onChange = { s in sawLanes = max(sawLanes, s.lanes.count) }
        try ParallelCopy.copy(src, to: dst, monitor: mon)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dst.appendingPathComponent("locked").path) }

        XCTAssertEqual(try Hashing.treeHash(dst), try Hashing.treeHash(src))
        XCTAssertEqual(try Hashing.treeHash(src), try sequentialHash(src), "threaded hash = the one stored before")
        for rel in RawFS.walk(src) {
            var a = stat(), b = stat()
            XCTAssertEqual(lstat(src.path + rel, &a), 0)
            XCTAssertEqual(lstat(dst.path + rel, &b), 0, "missing \(rel)")
            XCTAssertEqual(a.st_mode, b.st_mode, "mode of \(rel)")
            XCTAssertEqual(a.st_flags & UInt32(UF_HIDDEN), b.st_flags & UInt32(UF_HIDDEN), "hidden flag of \(rel)")
            if (a.st_mode & S_IFMT) != S_IFLNK {
                XCTAssertEqual(a.st_mtimespec.tv_sec, b.st_mtimespec.tv_sec, "modified date of \(rel)")
            }
        }
        XCTAssertEqual(getXattr(dst.appendingPathComponent("a"), "user.dirnote"), "on a folder")
        XCTAssertEqual(getXattr(dst.appendingPathComponent("big.bin"), "com.apple.quarantine"), "0083;5f000000;Safari;")
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: dst.appendingPathComponent("link").path), "a/b/c/deep.txt")
        XCTAssertEqual(try String(contentsOf: dst.appendingPathComponent("._real")), "a real file named like a sidecar")
        XCTAssertGreaterThan(sawLanes, 0, "threads are shown while copying")
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: src.appendingPathComponent("locked").path)
    }

    func testSocketsAreLeftOutOnBothSides() throws {
        try write("svc/data.txt", "x")
        // bind with a short relative name: temp paths are longer than a socket address allows
        let cwd = fm.currentDirectoryPath
        fm.changeCurrentDirectoryPath(source.appendingPathComponent("svc").path)
        defer { fm.changeCurrentDirectoryPath(cwd) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        _ = withUnsafeMutableBytes(of: &addr.sun_path) { p in "daemon.sock".utf8CString.withUnsafeBytes { p.copyMemory(from: $0) } }
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        XCTAssertEqual(bound, 0)
        var st = stat()
        XCTAssertEqual(lstat(source.appendingPathComponent("svc/daemon.sock").path, &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFSOCK)
        let dst = base.appendingPathComponent("Copy")
        let left = try ParallelCopy.copy(source.appendingPathComponent("svc"), to: dst)
        XCTAssertEqual(left, ["daemon.sock"])
        XCTAssertEqual(try Hashing.treeHash(dst), try Hashing.treeHash(source.appendingPathComponent("svc")))
    }

    func testModesPathFromAManifestStaysInsideTheBatch() {
        let dir = base.appendingPathComponent("batch")
        XCTAssertEqual(QuarantineStore.modesURL(dir, "modes/3.json")?.path, dir.appendingPathComponent("modes/3.json").path)
        XCTAssertNil(QuarantineStore.modesURL(dir, "../../Documents"))
        XCTAssertNil(QuarantineStore.modesURL(dir, "modes/../../x"))
        XCTAssertNil(QuarantineStore.modesURL(dir, "/etc/passwd"))
        XCTAssertNil(QuarantineStore.modesURL(dir, nil))
    }

    func testFailureStopsAndReportsTheFile() throws {
        try write("p/one.txt", "1")
        let dst = base.appendingPathComponent("Copy")
        try fm.createDirectory(at: dst, withIntermediateDirectories: true)  // destination taken: never overwritten
        XCTAssertThrowsError(try ParallelCopy.copy(source.appendingPathComponent("p"), to: dst))
    }

    func testStopFinishesCurrentObjectAndStartsNoOther() throws {
        let image = base.appendingPathComponent("disk.dmg")
        let name = "AIC\(UUID().uuidString.prefix(6))"
        for args in [["create", "-size", "64m", "-fs", "APFS", "-volname", name, "-quiet", image.path],
                     ["attach", "-nobrowse", "-quiet", image.path]] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            p.arguments = args
            try p.run(); p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, "hdiutil \(args[0])")
        }
        let mount = URL(fileURLWithPath: "/Volumes/\(name)")
        defer {  // Spotlight may still hold the fresh volume for a moment: retry
            for attempt in 0..<5 {
                let d = Process()
                d.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                d.arguments = ["detach", "-force", "-quiet", mount.path]
                try? d.run(); d.waitUntilExit()
                if d.terminationStatus == 0 || !FileManager.default.fileExists(atPath: mount.path) { break }
                Thread.sleep(forTimeInterval: Double(attempt + 1) * 0.5)
            }
        }
        try XCTSkipUnless(fm.fileExists(atPath: mount.path), "could not attach a test disk")
        QuarantineStore.spaceMargin = 1_048_576
        defer { QuarantineStore.spaceMargin = 512 * 1_048_576 }

        for n in ["A", "B", "C"] { try write("\(n).dmg", String(repeating: n, count: 2000)) }
        let mon = TransferMonitor()
        var stages: [TransferMonitor.Stage] = []
        mon.onChange = { s in
            if let st = s.stage, stages.last != st { stages.append(st) }
            if s.rows.first?.result == .active(.verify) { mon.requestStop() }
        }
        var store = QuarantineStore(config: Config(quarantineRoot: mount.appendingPathComponent("Q").path))
        store.monitor = mon
        let list = try assessAll().filter { $0.verdict != .protected }.sorted { $0.item.name < $1.item.name }
        XCTAssertEqual(list.count, 3)
        let (_, m) = try store.quarantine(list, sourceRoot: source)
        XCTAssertEqual(m.items.count, 1, "only the object already moving is finished")
        XCTAssertEqual(m.items.first?.status, .quarantined)
        XCTAssertNotNil(m.items.first?.contentHash)
        XCTAssertTrue(fm.fileExists(atPath: source.appendingPathComponent("B.dmg").path))
        XCTAssertTrue(fm.fileExists(atPath: source.appendingPathComponent("C.dmg").path))
        let rows = mon.snapshot().rows
        XCTAssertEqual(rows[0].result, .done)
        XCTAssertEqual(rows[1].result, .skipped("не начато — перенос остановлен"))
        XCTAssertEqual(Array(stages.prefix(5)), [.check, .copy, .flush, .verify, .remove])
    }
}

/// Old way vs new way on a real folder and a real disk. Runs only when asked:
/// AICLEANER_BENCH_SRC=<folder> AICLEANER_BENCH_DST=<folder on the archive disk> swift test --filter TransferBenchmark
final class TransferBenchmark: XCTestCase {
    func testOldVersusNew() throws {
        let env = ProcessInfo.processInfo.environment
        guard let s = env["AICLEANER_BENCH_SRC"], let d = env["AICLEANER_BENCH_DST"] else { throw XCTSkip("benchmark not requested") }
        let src = URL(fileURLWithPath: s)
        func timed(_ f: () throws -> Void) rethrows -> Double { let t = Date(); try f(); return Date().timeIntervalSince(t) }
        func fresh() -> URL { URL(fileURLWithPath: d).appendingPathComponent(".aicleaner-bench-\(UUID().uuidString)") }

        func runNew() throws -> String {
            let n = fresh()
            var nc = 0.0, nf = 0.0, nv = 0.0
            nc = try timed { try ParallelCopy.copy(src, to: n) }
            nf = timed { Durable.flushTree(n) }
            var a = "", b = ""
            nv = timed {
                DispatchQueue.concurrentPerform(iterations: 2) { k in
                    let h = (try? Hashing.treeHash(k == 0 ? n : src, workers: 3)) ?? "?"
                    if k == 0 { a = h } else { b = h }
                }
            }
            XCTAssertEqual(a, b)
            try? FileManager.default.removeItem(at: n)
            return String(format: "new: copy %.1fs flush %.1fs verify %.1fs = %.1fs", nc, nf, nv, nc + nf + nv)
        }
        if env["AICLEANER_BENCH_MODE"] == "e2e" {
            // Every subfolder of SRC goes to a throw-away archive on DST and comes back.
            Safety.recentlyWritten = 0
            defer { Safety.recentlyWritten = 3 * 3600 }
            let q = fresh()
            let config = Config(quarantineRoot: q.path)
            let paths = try FileManager.default.contentsOfDirectory(atPath: src.path).filter { !$0.hasPrefix(".") }.sorted().map { src.appendingPathComponent($0) }
            let judged = try awaitResult { try await Cleaner.judge(paths: paths, config: config, now: Date(), advisor: nil) }
            let list = judged.assessments.filter { $0.verdict != .protected }
            XCTAssertEqual(list.count, paths.count, judged.assessments.compactMap { $0.item.protectedReason }.joined(separator: "; "))
            var store = QuarantineStore(config: config)
            let mon = TransferMonitor()
            var lastPrint = Date.distantPast
            var maxLanes = 0
            var stageTime: [String: Double] = [:]
            var stageAt = Date()
            var lastStage = "start"
            mon.onChange = { t in
                let st = t.stage?.rawValue ?? "между объектами"
                if st != lastStage { stageTime[lastStage, default: 0] += Date().timeIntervalSince(stageAt); stageAt = Date(); lastStage = st }
                maxLanes = max(maxLanes, t.lanes.count)
                guard Date().timeIntervalSince(lastPrint) > 3 else { return }
                lastPrint = Date()
                print(String(format: "  … %d/%d %.1f/%.1f GB %.0f MB/s %@ lanes %d limit %d/%d", t.processed, t.rows.count,
                             Double(t.bytesDone) / 1e9, Double(t.bytesTotal) / 1e9, t.rate / 1e6, t.stage?.rawValue ?? "-",
                             t.lanes.count, t.workerLimit, t.workerMax))
            }
            store.monitor = mon
            var m: Manifest!
            let tq = try timed { m = try store.quarantine(list, sourceRoot: src).manifest }
            XCTAssertEqual(m.items.filter { $0.status == .quarantined }.count, list.count, m.items.compactMap(\.note).joined(separator: "; "))
            stageTime[lastStage, default: 0] += Date().timeIntervalSince(stageAt)
            mon.onChange = nil
            print("BENCH stages: " + stageTime.sorted { $0.value > $1.value }.map { String(format: "%@ %.1fs", $0.key, $0.value) }.joined(separator: ", "))
            let gb = Double(list.reduce(0) { $0 + $1.item.size }) / 1e9
            let manifestKB = ((try? FileManager.default.attributesOfItem(atPath: q.appendingPathComponent(m.batchId).appendingPathComponent("manifest.json").path)[.size] as? Int) ?? 0) / 1024
            var fb = Feedback()
            let tr = try timed { _ = try store.restore(batchId: m.batchId, feedback: &fb) }
            try? FileManager.default.removeItem(at: q)
            print(String(format: "BENCH e2e: %d objects %.1f GB → archive %.1fs (%.0f MB/s), back %.1fs; manifest %d KB; up to %d threads seen",
                         list.count, gb, tq, gb * 1000 / tq, tr, manifestKB, maxLanes))
            return
        }
        if let mode = env["AICLEANER_BENCH_MODE"] {
            let n = fresh()
            let t = try timed {
                switch mode {
                case "fm": try FileManager.default.copyItem(at: src, to: n)
                case "recursive": XCTAssertEqual(copyfile(src.path, n.path, nil, copyfile_flags_t(0x000E_000F | (1 << 15))), 0)
                case "recursive-data": XCTAssertEqual(copyfile(src.path, n.path, nil, copyfile_flags_t((1 << 3) | (1 << 15))), 0)
                default: try ParallelCopy.copy(src, to: n)
                }
            }
            try? FileManager.default.removeItem(at: n)
            print(String(format: "BENCH mode=%@ %.1fs", mode, t))
            return
        }
        if env["AICLEANER_BENCH_COPY_ONLY"] != nil {
            let n = fresh()
            let t = try timed { try ParallelCopy.copy(src, to: n) }
            try? FileManager.default.removeItem(at: n)
            print(String(format: "BENCH copy threads=%@ %.1fs", env["AICLEANER_COPY_THREADS"] ?? "auto", t))
            return
        }
        let first = try runNew()
        let o = fresh()
        var oc = 0.0, of = 0.0, ov = 0.0
        oc = try timed { try FileManager.default.copyItem(at: src, to: o) }
        of = timed {
            for rel in RawFS.walk(o) {
                var st = stat()
                if lstat(o.path + rel, &st) == 0, (st.st_mode & S_IFMT) != S_IFLNK { Durable.flush(o.path + rel) }
            }
        }
        ov = try timed { XCTAssertEqual(try sequentialTreeHash(o), try sequentialTreeHash(src)) }
        try? FileManager.default.removeItem(at: o)
        let second = try runNew()  // same cache state as the old way had
        print("BENCH " + first + " | " + String(format: "old: copy %.1fs flush %.1fs verify %.1fs = %.1fs", oc, of, ov, oc + of + ov) + " | warm " + second)
    }
}

/// Runs an async throwing call from a synchronous test.
func awaitResult<T>(_ f: @escaping () async throws -> T) throws -> T {
    let sem = DispatchSemaphore(value: 0)
    var result: Result<T, Error>!
    Task {
        do { result = .success(try await f()) } catch { result = .failure(error) }
        sem.signal()
    }
    sem.wait()
    return try result.get()
}
