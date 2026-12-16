import Darwin
import Foundation

/// What earlier disk-map scans found: the big folders of each scanned place, so the next scan can show
/// the map at once and re-measure the big ones first (by Pareto, a few folders hold most of the bytes).
public struct MapMemory: Codable, Sendable {
    public struct Entry: Codable, Sendable {
        public let path: String
        public let size: Int64
        public let files: Int
        public let isDirectory: Bool
    }

    public struct Snapshot: Codable, Sendable {
        public let date: Date
        public let total: Int64
        public let files: Int
        public let entries: [Entry]   // parents before children
        public let complete: Bool     // every folder was measured (not stopped at the coverage target)
    }

    public var roots: [String: Snapshot] = [:]

    public init() {}

    public static var url: URL { AppFiles.supportDir.appendingPathComponent("disk-map-memory.json") }
    public static func load() -> MapMemory { AppFiles.load(MapMemory.self, from: url) ?? MapMemory() }
    public func save() { try? AppFiles.save(self, to: Self.url) }

    /// Remember the kept nodes of `tree` that are at least `minSize` (a few thousand at most).
    public mutating func remember(_ tree: DiskNode, complete: Bool, minSize: Int64 = 64 * 1_048_576,
                                  maxEntries: Int = 20_000, date: Date = Date()) {
        var out: [Entry] = []
        var queue: [DiskNode] = [tree]
        while !queue.isEmpty && out.count < maxEntries {
            let n = queue.removeFirst()
            out.append(Entry(path: n.path, size: n.size, files: n.fileCount, isDirectory: n.isDirectory))
            queue += n.children.filter { $0.size >= minSize }
        }
        roots[tree.path] = Snapshot(date: date, total: tree.size, files: tree.fileCount, entries: out, complete: complete)
    }

    /// "/System/Volumes/Data/Users/x" and "/Users/x" are the same folder (APFS firmlinks).
    static func canon(_ p: String) -> String {
        let data = "/System/Volumes/Data"
        if p == data { return "/" }
        return p.hasPrefix(data + "/") ? String(p.dropFirst(data.count)) : p
    }

    static func within(_ p: String, _ root: String) -> Bool {
        root == "/" ? p.hasPrefix("/") : (p == root || p.hasPrefix(root + "/"))
    }

    /// Everything remembered about `root`, from any scan: of `root` itself, of a place containing it
    /// (whole Mac → home) or of places inside it (home → whole Mac); the newest wins where they overlap.
    /// Paths come back under `root`'s own spelling. `total` is known only if `root` itself was covered.
    public func entries(for root: String) -> (entries: [Entry], total: Int64?, date: Date?) {
        let cr = Self.canon(root)
        func reroot(_ p: String) -> String {
            let c = Self.canon(p)
            var rest = String(c.dropFirst(cr == "/" ? 0 : cr.count))
            if rest == "/" { rest = "" }               // the root itself, in any spelling
            return root == "/" ? (rest.isEmpty ? "/" : rest) : root + rest
        }
        var base: (Snapshot, String)?
        var inner: [(Snapshot, String)] = []
        for (k, s) in roots {
            let ck = Self.canon(k)
            if ck == cr || Self.within(cr, ck) {
                if base == nil || base!.0.date < s.date { base = (s, ck) }
            } else if Self.within(ck, cr) {
                inner.append((s, ck))
            }
        }
        var byPath: [String: Entry] = [:]
        var total: Int64?
        var date: Date?
        if let (s, _) = base {
            for e in s.entries where Self.within(Self.canon(e.path), cr) {
                let p = reroot(e.path)
                byPath[p] = Entry(path: p, size: e.size, files: e.files, isDirectory: e.isDirectory)
            }
            total = byPath[root]?.size
            date = s.date
        }
        for (s, ck) in inner.sorted(by: { $0.0.date < $1.0.date }) where base == nil || s.date > base!.0.date {
            let top = reroot(ck == "/" ? "/" : ck)
            for k in byPath.keys where k == top || k.hasPrefix(top + "/") { byPath.removeValue(forKey: k) }
            for e in s.entries {
                let p = reroot(e.path)
                byPath[p] = Entry(path: p, size: e.size, files: e.files, isDirectory: e.isDirectory)
            }
            date = max(date ?? s.date, s.date)
        }
        let sorted = byPath.values.sorted { $0.path.count < $1.path.count }
        return (sorted, total, date)
    }

    /// The remembered map of `root` as a tree: sizes as last measured, all marked estimated.
    /// Folders between `root` and a remembered inner place are created as needed.
    public func tree(for root: String) -> DiskNode? {
        let (entries, total, _) = self.entries(for: root)
        guard !entries.isEmpty else { return nil }
        let top = DiskNode(path: root, name: DiskMap.displayName(root), isDirectory: true)
        top.estimated = true
        var byPath: [String: DiskNode] = [root: top]
        func node(_ p: String, dir: Bool) -> DiskNode {
            if let n = byPath[p] { return n }
            // never climb above the root (a path outside it would otherwise never end)
            guard p != "/", MapMemory.within(p, root), p != root else { return top }
            let parent = node((p as NSString).deletingLastPathComponent, dir: true)
            let n = DiskNode(path: p, name: (p as NSString).lastPathComponent, isDirectory: dir)
            n.estimated = true
            n.parent = parent
            parent.children.append(n)
            byPath[p] = n
            return n
        }
        for e in entries where e.path == root || MapMemory.within(e.path, root) {
            let n = e.path == root ? top : node(e.path, dir: e.isDirectory)
            n.size = e.size
            n.fileCount = e.files
        }
        // folders created only as parents get at least the sum of what is known inside them
        func settle(_ n: DiskNode) {
            for c in n.children { settle(c) }
            let kept = n.children.reduce(Int64(0)) { $0 + $1.size }
            if n.size < kept { n.size = kept; n.fileCount = max(n.fileCount, n.children.reduce(0) { $0 + $1.fileCount }) }
            n.otherSize = n.size - kept
            n.children.sort { $0.size > $1.size }
        }
        settle(top)
        if let total, total > top.size { top.otherSize += total - top.size; top.size = total }
        return top
    }
}

/// The disk map, fastest useful result first:
/// 1. at once: the map from the last scan (marked "по прошлому скану");
/// 2. re-measured first: caches and folders cleaned before, then the biggest remembered folders, largest first;
/// 3. the rest ("мелочь") only with Deep Scan, or when the re-measured part is under the coverage target
///    (80 % of the expected total) — otherwise the scan stops and offers to go deeper, without blocking.
/// Without a memory of the place the first scan is complete, its top-level folders appear as they finish.
public final class SmartMapScan: @unchecked Sendable {
    public enum Phase: String, Sendable { case recall, priority, rest, done }

    public struct Status: Sendable {
        public var phase: Phase
        public var unitsDone = 0
        public var unitsTotal = 0
        /// Bytes re-measured in this run / the expected total (nil if no estimate).
        public var coverage: Double?
        public var expectedTotal: Int64?
        /// The date of the scan whose sizes fill in what was not re-measured.
        public var rememberedFrom: Date?
        /// Every folder was measured in this run.
        public var complete = false
        /// Stopped at the coverage target: "Досчитать остальное?" can follow.
        public var stoppedAtCoverage = false
        public var current = ""
    }

    public let root: String
    public let progress: DiskScanProgress
    public var coverageTarget = 0.8
    /// Folders measured first because cleaning happens there (caches, folders cleaned before).
    public var priorityPaths: [String]
    /// Remembered folders at least this big become their own re-measure units.
    public var unitMin: Int64 = 64 * 1_048_576
    public var keepThreshold: Int64 = 20 * 1_048_576
    /// Folders at least this big are remembered for the next scan.
    public var memoryMinSize: Int64 = 64 * 1_048_576
    /// Called (from the scanning thread) with a fresh copy of the map after each step.
    public var onUpdate: ((DiskNode, Status) -> Void)?

    let memory: MapMemory
    /// What any earlier scan knows about this place (see `MapMemory.entries`).
    var remembered: [MapMemory.Entry]?
    lazy var rememberedSize: [String: Int64] = Dictionary((remembered ?? []).map { ($0.path, $0.size) }, uniquingKeysWith: { a, _ in a })
    /// Folders this big (by memory) are split over cores like the top levels.
    public var splitMin: Int64 = 4 << 30
    let lock = NSLock()
    var live: DiskNode
    var fresh: [String: DiskNode] = [:]   // subtrees measured in this run
    public internal(set) var status: Status
    var rootDev: dev_t = 0

    public init(root: URL, memory: MapMemory = MapMemory.load(), priorityPaths: [String] = SmartMapScan.defaultPriorityPaths(),
                progress: DiskScanProgress = DiskScanProgress()) {
        self.root = root.standardizedFileURL.path
        self.memory = memory
        self.progress = progress
        self.priorityPaths = priorityPaths
        let rememberedTree = memory.tree(for: self.root)
        self.live = rememberedTree ?? DiskNode(path: self.root, name: DiskMap.displayName(self.root), isDirectory: true)
        self.status = Status(phase: rememberedTree == nil ? .rest : .recall)
        let known = memory.entries(for: self.root)
        self.remembered = known.entries.isEmpty ? nil : known.entries
        self.status.rememberedFrom = remembered == nil ? nil : known.date
        self.status.expectedTotal = Self.volumeUsed(self.root) ?? known.total
        var st = stat()
        if lstat(self.root, &st) == 0 { rootDev = st.st_dev }
    }

    /// Caches every Mac has (cleaned most often).
    public static func defaultPriorityPaths() -> [String] {
        let h = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(h)/Library/Caches", "\(h)/.cache", "\(h)/.npm", "\(h)/Library/Developer/Xcode/DerivedData",
                "\(h)/Library/Developer/CoreSimulator/Caches", "\(h)/Downloads"]
    }

    /// Folders the archive was filled from before (where cleaning pays off), plus the usual caches.
    public static func priorityPaths(archive: Config?) -> [String] {
        var out = defaultPriorityPaths()
        if let archive, let batches = try? QuarantineStore(config: archive).batches() {
            for (_, m) in batches {
                let p = URL(fileURLWithPath: m.sourceRoot).standardizedFileURL.path
                if !out.contains(p) { out.append(p) }
            }
        }
        return out
    }

    /// For the root of a disk the expected total is exact: the bytes in use.
    static func volumeUsed(_ path: String) -> Int64? {
        let u = URL(fileURLWithPath: path)
        guard let v = try? u.resourceValues(forKeys: [.volumeURLKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey]),
              let vol = v.volume, let t = v.volumeTotalCapacity, let f = v.volumeAvailableCapacity else { return nil }
        let isRoot = vol.standardizedFileURL.path == path || path == DiskMap.wholeMacRoot.path
        return isRoot ? Int64(t - f) : nil
    }

    public var hasMemory: Bool { !(remembered ?? []).isEmpty }

    // MARK: running

    /// Runs until done, the coverage target (unless `deep`), or cancel. Returns the final map.
    @discardableResult
    public func run(deep: Bool) -> (DiskNode, Status) {
        emit()
        if hasMemory {
            status.phase = .priority
            let units = priorityUnits()
            status.unitsTotal = units.count
            emit()
            // the priority folders first and in order, then the rest of the units on all cores
            let width = max(2, ProcessInfo.processInfo.activeProcessorCount)
            let sem = DispatchSemaphore(value: width)
            let group = DispatchGroup()
            let q = DispatchQueue(label: "aicleaner.map.units", attributes: .concurrent)
            for u in units {
                if progress.isCancelled { break }
                sem.wait()
                group.enter()
                q.async {
                    defer { sem.signal(); group.leave() }
                    if self.progress.isCancelled { return }
                    self.lock.withLock { self.status.current = u }
                    self.measure(u)
                    self.lock.withLock { self.status.unitsDone += 1 }
                    self.emit(throttled: true)
                }
            }
            group.wait()
            emit()
            if !deep && !progress.isCancelled, let c = status.coverage, c >= coverageTarget {
                status.stoppedAtCoverage = true
                status.phase = .done
                emit()
                saveMemory(complete: false)
                return snapshot()
            }
        }
        return runRest()
    }

    /// "Досчитать остальное": everything not measured yet; measured parts are reused.
    @discardableResult
    public func runRest() -> (DiskNode, Status) {
        status.phase = .rest
        status.stoppedAtCoverage = false
        emit()
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
        let grafts = lock.withLock { fresh.mapValues { $0.copy() } }
        // biggest remembered first, unknown after; each top-level entry shows up when it is done
        let order = entries.map { (root == "/" ? "" : root) + "/" + $0 }
            .sorted { (live.find($0)?.size ?? 0) > (live.find($1)?.size ?? 0) }
        status.unitsTotal = order.count
        status.unitsDone = 0
        let hardLinks = HardLinkSet()
        let width = max(2, ProcessInfo.processInfo.activeProcessorCount)
        let sem = DispatchSemaphore(value: width)
        let group = DispatchGroup()
        let q = DispatchQueue(label: "aicleaner.map.rest", attributes: .concurrent)
        var measured: [DiskNode] = []
        for path in order {
            if progress.isCancelled { break }
            sem.wait()
            group.enter()
            q.async {
                defer { sem.signal(); group.leave() }
                if self.progress.isCancelled { return }
                let node = autoreleasepool {
                    // depth 0: each top-level folder is itself spread over cores two levels deep
                    // (whole Mac → Users → your home), not walked by one thread
                    DiskMap.scanParallel(path, rootDev: self.rootDev, depth: 0, keep: self.keepThreshold, maxChildren: 60,
                                         hardLinks: hardLinks, progress: self.progress, grafts: grafts,
                                         split: self.splitHint, onDone: self.partial)
                }
                self.lock.withLock {
                    if let node { self.graftLocked(node, freshNode: true); measured.append(node.copy()) }
                    self.status.unitsDone += 1
                    self.status.current = path
                }
                self.emit(throttled: true)
            }
        }
        group.wait()
        if !progress.isCancelled {
            // everything measured: the root is rebuilt from this run alone (exact, nothing remembered left)
            lock.withLock {
                let top = DiskNode(path: root, name: DiskMap.displayName(root), isDirectory: true)
                for n in measured {
                    top.size += n.size
                    top.fileCount += n.fileCount
                    top.unreadable += n.unreadable
                    if n.size >= keepThreshold { n.parent = top; top.children.append(n) }
                    else { top.otherSize += n.size; top.otherCount += max(1, n.fileCount) }
                }
                DiskMap.finalize(top, maxChildren: 60)
                live = top
            }
            status.complete = true
            status.phase = .done
            status.coverage = 1
            emit()
            saveMemory(complete: true)
        }
        return snapshot()
    }

    /// What to re-measure first. Scan time grows with the number of files, not bytes, so after the
    /// priority folders (caches, folders cleaned before) come the remembered folders with the most bytes
    /// per file — VM images, models, videos, archives — until they cover the coverage target (+5 %).
    func priorityUnits() -> [String] {
        let fm = FileManager.default
        let inRoot = { (p: String) in p != self.root && p.hasPrefix(self.root == "/" ? "/" : self.root + "/") }
        var units = priorityPaths.filter { inRoot($0) && fm.fileExists(atPath: $0) }
        units = units.filter { u in !units.contains { $0 != u && u.hasPrefix($0 + "/") } }
        guard let entries = remembered, let total = status.expectedTotal ?? entries.first(where: { $0.path == root })?.size,
              total > 0 else { return units }
        let sizeOf = rememberedSize
        func overlaps(_ p: String) -> Bool { units.contains { p == $0 || p.hasPrefix($0 + "/") || $0.hasPrefix(p + "/") } }
        var covered = units.reduce(Int64(0)) { $0 + (sizeOf[$1] ?? 0) }
        let goal = Int64(Double(total) * min(1, coverageTarget + 0.05))
        let candidates = entries
            .filter { $0.isDirectory && inRoot($0.path) && $0.files > 0 && $0.size >= unitMin }
            .sorted { Double($0.size) / Double($0.files) > Double($1.size) / Double($1.files) }
        for c in candidates where covered < goal {
            guard !overlaps(c.path), fm.fileExists(atPath: c.path) else { continue }
            units.append(c.path)
            covered += c.size
        }
        return units
    }

    /// Split a folder over cores if memory says it is big (unknown ones: only the first levels).
    var splitHint: (String, Int) -> Bool {
        { [weak self] path, depth in
            guard let self else { return false }
            return depth < 3 && (self.rememberedSize[path] ?? 0) >= self.splitMin
        }
    }

    /// A finished part of a folder still being measured: onto the map right away.
    var partial: (DiskNode) -> Void {
        { [weak self] node in
            guard let self else { return }
            self.lock.withLock { self.graftLocked(node, freshNode: true) }
            self.emit(throttled: true)
        }
    }

    func measure(_ path: String) {
        let node = autoreleasepool {
            DiskMap.scanParallel(path, rootDev: rootDev, depth: 0, keep: keepThreshold, maxChildren: 60,
                                 hardLinks: HardLinkSet(), progress: progress, split: splitHint, onDone: partial)
        }
        guard let node, !progress.isCancelled else { return }
        lock.withLock { graftLocked(node, freshNode: true) }
    }

    /// Put a freshly measured subtree into the live map, creating missing parents and fixing sizes above it.
    func graftLocked(_ node: DiskNode, freshNode: Bool) {
        node.name = node.path == root ? DiskMap.displayName(root) : (node.path as NSString).lastPathComponent
        if freshNode { fresh[node.path] = node.copy() }
        if node.path == root { live = node; return }
        // walk down from the root, creating folders the memory did not keep
        let rel = node.path.dropFirst(root == "/" ? 1 : root.count + 1).split(separator: "/").map(String.init)
        var parent = live
        var chain: [DiskNode] = [live]
        for name in rel.dropLast() {
            let p = (parent.path == "/" ? "" : parent.path) + "/" + name
            if let c = parent.children.first(where: { $0.path == p }) { parent = c }
            else {
                let c = DiskNode(path: p, name: name, isDirectory: true)
                c.estimated = true
                c.parent = parent
                parent.children.append(c)
                parent = c
            }
            chain.append(parent)
        }
        let old = parent.children.firstIndex { $0.path == node.path }
        let oldSize = old.map { parent.children[$0].size } ?? 0
        let oldFiles = old.map { parent.children[$0].fileCount } ?? 0
        if let old { parent.children.remove(at: old) }
        node.parent = parent
        parent.children.append(node)
        // a folder the memory did not keep was counted in "other" of its parent
        var delta = node.size - oldSize
        if old == nil {
            let take = min(parent.otherSize, node.size)
            parent.otherSize -= take
            delta = node.size - take
        }
        let filesDelta = node.fileCount - oldFiles
        for n in chain.reversed() {
            n.size = max(n.size + delta, n.children.reduce(0) { $0 + $1.size })
            n.fileCount = max(0, n.fileCount + filesDelta)
            n.children.sort { $0.size > $1.size }
        }
        status.coverage = status.expectedTotal.map { total in
            total > 0 ? min(1, Double(fresh.values.filter { f in !fresh.keys.contains { f.path.hasPrefix($0 + "/") } }
                .reduce(Int64(0)) { $0 + $1.size }) / Double(total)) : 1
        }
    }

    func snapshot() -> (DiskNode, Status) {
        lock.withLock { (live.copy(), status) }
    }

    var lastEmit = Date.distantPast

    func emit(throttled: Bool = false) {
        guard let onUpdate else { return }
        if throttled {
            let due = lock.withLock { () -> Bool in
                guard Date().timeIntervalSince(lastEmit) >= 0.3 else { return false }
                lastEmit = Date()
                return true
            }
            guard due else { return }
        }
        let (t, s) = snapshot()
        onUpdate(t, s)
    }

    func saveMemory(complete: Bool) {
        var m = MapMemory.load()
        let t = lock.withLock { live.copy() }
        m.remember(t, complete: complete, minSize: memoryMinSize)
        m.save()
    }
}
