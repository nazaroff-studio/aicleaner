import Darwin
import Foundation

// MARK: - Live state of a transfer

/// What a transfer is doing right now, shared between the copying threads and whoever shows it.
/// All mutation goes through one lock; `onChange` gets a snapshot at most ~6 times a second.
public final class TransferMonitor: @unchecked Sendable {
    public enum Stage: String, Sendable, CaseIterable {
        case check, copy, flush, verify, remove, links
        /// What people see.
        public var title: String {
            switch self {
            case .check: return tr("Проверка", "Check")
            case .copy: return tr("Копирование", "Copy")
            case .flush: return tr("Запись на диск", "Write to disk")
            case .verify: return tr("Сверка", "Verify")
            case .remove: return tr("Удаление оригинала", "Remove original")
            case .links: return tr("Ссылки и заглушка", "Links and stub")
            }
        }
    }
    public enum Result: Sendable, Equatable {
        case pending, active(Stage), done, skipped(String), failed(String)
        public var finished: Bool {
            switch self { case .pending, .active: return false; default: return true }
        }
    }
    public struct Row: Sendable, Identifiable {
        public let id: Int
        public let name: String
        public let size: Int64
        public var result: Result
    }
    /// One working thread: what it does (copy, check of the copy, check of the original) and on which file.
    public struct Lane: Sendable, Identifiable {
        public let id: Int  // slot number, stable while the thread works: «поток 3»
        public var task: String
        public var file: String
        public var done: Int64
        public var total: Int64
    }
    public struct Snapshot: Sendable {
        public var rows: [Row]
        public var current: Int?
        public var stage: Stage?
        public var bytesTotal: Int64
        public var bytesDone: Int64     // finished items + what of the current one is copied
        public var itemSize: Int64
        public var itemCopied: Int64
        public var itemVerified: Int64  // both sides read back
        public var rate: Double         // bytes/s written, last few seconds
        public var lanes: [Lane]
        public var workerLimit: Int
        public var workerMax: Int
        public var elapsed: TimeInterval
        public var eta: TimeInterval?
        public var stopping: Bool
        public var processed: Int { rows.filter { $0.result.finished }.count }
    }

    private let lock = NSLock()
    private var rows: [Row] = []
    private var current: Int?
    private var stage: Stage?
    private var finishedBytes: Int64 = 0
    private var itemCopied: Int64 = 0
    private var itemVerified: Int64 = 0
    private var lanes: [Int: Lane] = [:]
    private var limit = 0
    private var maxLimit = 0
    private var started = Date()
    private var stopFlag = false
    private var written: Int64 = 0
    private var samples: [(Date, Int64)] = []
    private var lastEmit = Date.distantPast
    public var onChange: ((Snapshot) -> Void)?

    public init() {}

    public var stopRequested: Bool { lock.withLock { stopFlag } }
    /// Finishes the object being moved and starts no other one. Nothing is cut in half.
    public func requestStop() {
        let first: Bool = lock.withLock { defer { stopFlag = true }; return !stopFlag }
        if first { emit(force: true) }  // pressing twice (or from inside onChange) changes nothing
    }

    func begin(_ items: [(name: String, size: Int64)]) {
        lock.withLock {
            rows = items.enumerated().map { Row(id: $0.offset, name: $0.element.name, size: $0.element.size, result: .pending) }
            started = Date()
            finishedBytes = 0
        }
        emit(force: true)
    }

    func start(_ i: Int) {
        lock.withLock {
            current = i
            stage = .check
            itemCopied = 0
            itemVerified = 0
            lanes = [:]
            if rows.indices.contains(i) { rows[i].result = .active(.check) }
        }
        emit(force: true)
    }

    func setStage(_ s: Stage) {
        lock.withLock {
            stage = s
            if let c = current, rows.indices.contains(c) { rows[c].result = .active(s) }
        }
        emit(force: true)
    }

    func finish(_ i: Int, _ r: Result) {
        lock.withLock {
            guard rows.indices.contains(i), !rows[i].result.finished else { return }
            rows[i].result = r
            finishedBytes += rows[i].size
            if current == i { current = nil; stage = nil; itemCopied = 0; itemVerified = 0; lanes = [:] }
        }
        emit(force: true)
    }

    func setWorkers(limit l: Int, max m: Int) { lock.withLock { limit = l; maxLimit = m } }

    func laneBegin(_ task: String, _ file: String, total: Int64) -> Int {
        let slot: Int = lock.withLock {
            var s = 1
            while lanes[s] != nil { s += 1 }
            lanes[s] = Lane(id: s, task: task, file: file, done: 0, total: total)
            return s
        }
        emit()
        return slot
    }

    func laneEnd(_ slot: Int) {
        let empty: Bool = lock.withLock { lanes.removeValue(forKey: slot); return lanes.isEmpty }
        emit(force: empty)  // the last thread done: show it, not a stale picture
    }

    /// All data written: the bar shows the whole object as copied (rounding and files grown meanwhile aside).
    func copyDone() {
        lock.withLock { if let c = current, rows.indices.contains(c) { itemCopied = max(itemCopied, rows[c].size) } }
        emit(force: true)
    }

    func copied(_ n: Int64, lane: Int?) {
        guard n > 0 else { return }
        lock.withLock {
            itemCopied += n
            written += n
            if let lane { lanes[lane]?.done += n }
        }
        emit()
    }

    func verified(_ n: Int64, lane: Int?) {
        guard n > 0 else { return }
        lock.withLock {
            itemVerified += n
            if let lane { lanes[lane]?.done += n }
        }
        emit()
    }

    public func snapshot() -> Snapshot { lock.withLock { snapshotLocked() } }

    private func snapshotLocked() -> Snapshot {
        let now = Date()
        samples.append((now, written))
        samples.removeAll { now.timeIntervalSince($0.0) > 5 }
        var rate = 0.0
        if let first = samples.first, now.timeIntervalSince(first.0) > 0.5 {
            rate = Double(written - first.1) / now.timeIntervalSince(first.0)
        }
        let total = rows.reduce(Int64(0)) { $0 + $1.size }
        let itemSize = current.flatMap { rows.indices.contains($0) ? rows[$0].size : nil } ?? 0
        let done = finishedBytes + min(itemCopied, itemSize)
        let elapsed = now.timeIntervalSince(started)
        // Still to move: objects not started yet and the rest of the current one. Skipped objects and
        // same-disk renames are not in it, and the speed is what was really written per second so far.
        var left = rows.reduce(Int64(0)) { if case .pending = $1.result { return $0 + $1.size }; return $0 }
        left += max(0, itemSize - itemCopied)
        var eta: TimeInterval?
        if elapsed > 3, written > 0, left > 0 { eta = Double(left) / (Double(written) / elapsed) }
        return Snapshot(rows: rows, current: current, stage: stage, bytesTotal: total, bytesDone: done,
                        itemSize: itemSize, itemCopied: itemCopied, itemVerified: itemVerified, rate: rate,
                        lanes: lanes.values.sorted { $0.id < $1.id }, workerLimit: limit, workerMax: maxLimit,
                        elapsed: elapsed, eta: eta, stopping: stopFlag)
    }

    private func emit(force: Bool = false) {
        guard let cb = onChange else { return }
        let snap: Snapshot? = lock.withLock {
            let now = Date()
            guard force || now.timeIntervalSince(lastEmit) >= 0.16 else { return nil }
            lastEmit = now
            return snapshotLocked()
        }
        if let snap { cb(snap) }
    }
}

// MARK: - How many threads the disk takes

/// Lets threads work only up to `limit` at a time and moves the limit with the disk: one more while
/// the throughput still grows, one less when it drops — so a slow USB disk is not flooded.
final class AdaptiveGate: @unchecked Sendable {
    private let cond = NSCondition()
    private var active = 0
    private(set) var limit: Int
    let maxLimit: Int
    private var work: Int64 = 0
    private var lastWork: Int64 = 0
    private var lastRate = 0.0
    private var lastTune = Date()
    var onLimit: ((Int) -> Void)?

    init(start: Int, max: Int) {
        maxLimit = Swift.max(1, max)
        limit = Swift.min(Swift.max(1, start), maxLimit)
    }

    func acquire() {
        cond.lock()
        while active >= limit { cond.wait() }
        active += 1
        cond.unlock()
    }

    func release() {
        cond.lock()
        active -= 1
        cond.broadcast()
        cond.unlock()
    }

    /// Work done: bytes, plus a fixed cost per file so thousands of tiny files count as work too.
    func add(_ n: Int64) {
        cond.lock()
        work += n
        let now = Date()
        let dt = now.timeIntervalSince(lastTune)
        var changed: Int?
        if dt >= 1.5 {
            let rate = Double(work - lastWork) / dt
            if rate > lastRate * 1.05, limit < maxLimit { limit += 1; changed = limit }
            else if rate < lastRate * 0.8, limit > 1 { limit -= 1; changed = limit }
            lastRate = rate
            lastWork = work
            lastTune = now
            cond.broadcast()
        }
        cond.unlock()
        if let changed { onLimit?(changed) }
    }

    /// Up to this many threads: fewer for external disks (USB, images on them), more for internal ones.
    static func maxWorkers(for url: URL) -> Int {
        var u = url
        while !FileManager.default.fileExists(atPath: u.path), u.path != "/" { u.deleteLastPathComponent() }
        let internalDisk = (try? u.resourceValues(forKeys: [.volumeIsInternalKey]))?.volumeIsInternal ?? false
        return internalDisk ? 12 : 6
    }
}

// MARK: - Copy

/// Copies a file or a whole tree with several threads. Each file goes through `copyfile(3)` (data,
/// permissions, dates, ACL, extended attributes — what Finder and FileManager use); the caller
/// flushes the whole tree to the disk afterwards (`Durable.flushTree`). Folders are created first, their own metadata (dates, permissions) set last,
/// deepest first, so adding files does not change them. Sockets and pipes hold no data and are not
/// copied (the tree hash ignores them too). The first error stops all threads and is thrown;
/// the caller removes the partial copy.
enum ParallelCopy {
    // ACL | STAT | XATTR | DATA | EXCL | NOFOLLOW_SRC | NOFOLLOW_DST
    static let fileFlags: copyfile_flags_t = 0x000E_000F
    // ACL | STAT | XATTR | NOFOLLOW_SRC | NOFOLLOW_DST
    static let metaFlags: copyfile_flags_t = 0x000C_0007
    static let perFileCost: Int64 = 64 << 10

    struct Entry {
        enum Kind { case dir, file, link, special }
        let rel: String
        let kind: Kind
        let size: Int64
    }

    /// Everything under `root`, parents before children. Names come straight from readdir, so
    /// "._name" files are listed too. Fails on a name that is not valid UTF-8 rather than mangle it.
    static func list(_ root: String) throws -> [Entry] {
        var out: [Entry] = []
        var dirs = [""]
        while let rel = dirs.popLast() {
            let dir = root + rel
            guard let d = opendir(dir) else { throw posix(errno, dir) }
            defer { closedir(d) }
            while let ent = readdir(d) {
                let raw: [UInt8] = withUnsafeBytes(of: ent.pointee.d_name) { Array($0.prefix(Int(ent.pointee.d_namlen))) }
                guard let name = String(bytes: raw, encoding: .utf8) else {
                    throw CleanerError.invalidState(tr("имя файла не в UTF-8 в \(dir) — оставлено на месте", "a file name in \(dir) is not UTF-8 — left in place"))
                }
                if name == "." || name == ".." { continue }
                let r = rel + "/" + name
                var st = stat()
                guard lstat(root + r, &st) == 0 else { throw posix(errno, root + r) }
                switch st.st_mode & S_IFMT {
                case S_IFDIR: out.append(Entry(rel: r, kind: .dir, size: 0)); dirs.append(r)
                case S_IFREG: out.append(Entry(rel: r, kind: .file, size: Int64(st.st_size)))
                case S_IFLNK: out.append(Entry(rel: r, kind: .link, size: 0))
                default: out.append(Entry(rel: r, kind: .special, size: 0))
                }
            }
        }
        return out
    }

    /// Returns the relative paths of sockets/pipes that were left out.
    @discardableResult
    static func copy(_ src: URL, to dest: URL, monitor: TransferMonitor? = nil) throws -> [String] {
        let s = src.standardizedFileURL.path
        let d = dest.standardizedFileURL.path
        var st = stat()
        guard lstat(s, &st) == 0 else { throw posix(errno, s) }
        let forced = ProcessInfo.processInfo.environment["AICLEANER_COPY_THREADS"].flatMap(Int.init)  // measurements only
        let gate = AdaptiveGate(start: forced ?? 4, max: forced ?? AdaptiveGate.maxWorkers(for: dest))
        monitor?.setWorkers(limit: gate.limit, max: gate.maxLimit)
        gate.onLimit = { [weak monitor] l in monitor?.setWorkers(limit: l, max: gate.maxLimit) }

        if (st.st_mode & S_IFMT) != S_IFDIR {
            try copyOne(s, d, size: Int64(st.st_size), name: src.lastPathComponent, monitor: monitor, gate: gate)
            return []
        }
        let entries = try list(s)
        guard mkdir(d, 0o700) == 0 else { throw posix(errno, d) }
        for e in entries where e.kind == .dir {
            guard mkdir(d + e.rel, 0o700) == 0 else { throw posix(errno, d + e.rel) }
        }
        // Folder by folder, as listed: a disk (and a disk image above all) writes neighbours far faster
        // than files scattered over the whole tree.
        let jobs = entries.filter { $0.kind == .file || $0.kind == .link }
        let failure = FirstError()
        let next = Counter()
        let threads = gate.maxLimit
        DispatchQueue.concurrentPerform(iterations: threads) { _ in
            while !failure.isSet {
                let i = next.take()
                guard i < jobs.count else { return }
                let e = jobs[i]
                gate.acquire()
                defer { gate.release() }
                do {
                    try autoreleasepool {
                        try copyOne(s + e.rel, d + e.rel, size: e.size, name: String(e.rel.dropFirst()),
                                    monitor: monitor, gate: gate, failure: failure)
                    }
                } catch { failure.set(error) }
            }
        }
        if let error = failure.error { throw error }
        monitor?.copyDone()
        // Folder metadata last, deepest first (setting a child's would touch the parent's dates).
        let dirs = entries.filter { $0.kind == .dir }.map(\.rel).sorted { $0.count > $1.count } + [""]
        for rel in dirs {
            guard copyfile(s + rel, d + rel, nil, metaFlags) == 0 else { throw posix(errno, d + rel) }
        }
        return entries.filter { $0.kind == .special }.map { String($0.rel.dropFirst()) }
    }

    private static func copyOne(_ s: String, _ d: String, size: Int64, name: String, monitor: TransferMonitor?,
                                gate: AdaptiveGate, failure: FirstError? = nil) throws {
        let lane = monitor?.laneBegin(tr("копия", "copying"), name, total: size)
        defer { if let lane { monitor?.laneEnd(lane) } }
        let ctx = Progress(monitor: monitor, lane: lane, gate: gate, failure: failure)
        let state = copyfile_state_alloc()
        defer { copyfile_state_free(state) }
        if size >= 1 << 20 {
            let cb: copyfile_callback_t = { what, stage, state, _, _, ctx in
                // An error must end the copy: CONTINUE here would make copyfile retry a failed write
                // forever (disk full, disk pulled out) or drop a failed extended attribute silently.
                if stage == COPYFILE_ERR { return COPYFILE_QUIT }
                guard let ctx else { return COPYFILE_CONTINUE }
                let p = Unmanaged<Progress>.fromOpaque(ctx).takeUnretainedValue()
                if p.failure?.isSet == true { return COPYFILE_QUIT }  // another thread failed: the copy is void anyway
                if what == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS, let state {
                    var n: off_t = 0
                    if copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &n) == 0 { p.reached(Int64(n)) }
                }
                return COPYFILE_CONTINUE
            }
            copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(cb, to: UnsafeRawPointer.self))
            copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(ctx).toOpaque())
        }
        let rc = withExtendedLifetime(ctx) { copyfile(s, d, state, fileFlags) }
        guard rc == 0 else { throw posix(errno, d) }
        ctx.reached(size)
        gate.add(perFileCost)
        // Pushed to the disk afterwards by Durable.flushTree, before the copy is trusted.
    }

    final class Progress {
        let monitor: TransferMonitor?
        let lane: Int?
        let gate: AdaptiveGate
        let failure: FirstError?
        private var seen: Int64 = 0
        init(monitor: TransferMonitor?, lane: Int?, gate: AdaptiveGate, failure: FirstError?) {
            self.monitor = monitor
            self.lane = lane
            self.gate = gate
            self.failure = failure
        }
        /// Called from one copying thread only.
        func reached(_ n: Int64) {
            let delta = n - seen
            guard delta > 0 else { return }
            seen = n
            monitor?.copied(delta, lane: lane)
            gate.add(delta)
        }
    }

    static func posix(_ code: Int32, _ path: String) -> Error {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                userInfo: [NSLocalizedDescriptionKey: "\(String(cString: strerror(code))): \(path)"])
    }
}

final class FirstError: @unchecked Sendable {
    private let lock = NSLock()
    private var e: Error?
    var isSet: Bool { lock.withLock { e != nil } }
    var error: Error? { lock.withLock { e } }
    func set(_ err: Error) { lock.withLock { if e == nil { e = err } } }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func take() -> Int { lock.withLock { defer { n += 1 }; return n } }
}
