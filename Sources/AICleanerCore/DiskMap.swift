import Darwin
import Foundation

/// One folder (or large file) in the disk map. Only items above the keep threshold are stored,
/// so even a 50-million-file disk stays at a few megabytes of memory; everything smaller is
/// summed into `otherSize` / `otherCount` of its parent.
public final class DiskNode: Identifiable, @unchecked Sendable {
    public let path: String
    public internal(set) var name: String
    public let isDirectory: Bool
    public internal(set) var size: Int64 = 0          // allocated bytes on disk
    public internal(set) var fileCount: Int = 0
    public internal(set) var children: [DiskNode] = [] // largest first
    public internal(set) var otherSize: Int64 = 0      // items too small to keep, summed
    public internal(set) var otherCount: Int = 0
    public internal(set) var unreadable: Int = 0       // folders we had no permission to read
    public weak var parent: DiskNode?

    public var id: String { path }
    /// Part of this size comes from the previous scan and was not re-measured this time.
    public internal(set) var estimated = false

    init(path: String, name: String, isDirectory: Bool) {
        self.path = path
        self.name = name
        self.isDirectory = isDirectory
    }

    /// A deep copy (the UI gets copies; scans keep mutating their own tree).
    public func copy() -> DiskNode {
        let n = DiskNode(path: path, name: name, isDirectory: isDirectory)
        n.size = size; n.fileCount = fileCount; n.otherSize = otherSize; n.otherCount = otherCount
        n.unreadable = unreadable; n.estimated = estimated
        n.children = children.map { c in let x = c.copy(); x.parent = n; return x }
        return n
    }

    /// Test helper: a node with a given size and children.
    static func test(path: String, size: Int64, children: [DiskNode] = []) -> DiskNode {
        let n = DiskNode(path: path, name: (path as NSString).lastPathComponent, isDirectory: true)
        n.size = size
        n.children = children
        for c in children { c.parent = n }
        n.otherSize = size - children.reduce(0) { $0 + $1.size }
        return n
    }

    /// The node at `path` in this tree, if kept.
    public func find(_ path: String) -> DiskNode? {
        if self.path == path { return self }
        guard path.hasPrefix(self.path == "/" ? "/" : self.path + "/") else { return nil }
        for c in children { if let f = c.find(path) { return f } }
        return nil
    }
}

/// Live counters for the UI while a scan runs (polled, not pushed).
public final class DiskScanProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var _items = 0
    private var _bytes: Int64 = 0
    private var _current = ""
    private var _cancelled = false

    public init() {}

    public var items: Int { lock.lock(); defer { lock.unlock() }; return _items }
    public var bytes: Int64 { lock.lock(); defer { lock.unlock() }; return _bytes }
    public var current: String { lock.lock(); defer { lock.unlock() }; return _current }
    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return _cancelled }
    public func cancel() { lock.lock(); _cancelled = true; lock.unlock() }

    func add(items: Int, bytes: Int64, current: String?) {
        lock.lock()
        _items += items
        _bytes += bytes
        if let current { _current = current }
        lock.unlock()
    }
}

public enum DiskMap {
    /// Where "the whole Mac" lives on APFS: the data volume (the system volume is sealed and
    /// read-only; /Users etc. are firmlinks into this one).
    public static var wholeMacRoot: URL {
        let data = URL(fileURLWithPath: "/System/Volumes/Data")
        return FileManager.default.fileExists(atPath: data.path) ? data : URL(fileURLWithPath: "/")
    }

    public struct Volume: Identifiable, Sendable {
        public let url: URL
        public let name: String
        public let total: Int64
        public let free: Int64
        public let isRemovable: Bool
        public var id: String { url.path }
    }

    /// Mounted disks other than the system one (external SSDs, cards, network shares).
    public static func externalVolumes() -> [Volume] {
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
                                      .volumeIsRemovableKey, .volumeIsInternalKey, .volumeIsRootFileSystemKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        return urls.compactMap { u in
            guard let v = try? u.resourceValues(forKeys: Set(keys)), v.volumeIsRootFileSystem != true,
                  u.path.hasPrefix("/Volumes/") else { return nil }
            return Volume(url: u, name: v.volumeName ?? u.lastPathComponent,
                          total: Int64(v.volumeTotalCapacity ?? 0), free: Int64(v.volumeAvailableCapacity ?? 0),
                          isRemovable: v.volumeIsRemovable ?? false)
        }
    }

    /// Recursively sizes everything under `root` (one volume only, symlinks not followed,
    /// hard links counted once). Top-level children are scanned in parallel.
    public static func scan(root: URL, keepThreshold: Int64 = 20 * 1_048_576, maxChildren: Int = 60,
                            progress: DiskScanProgress = DiskScanProgress()) -> DiskNode {
        let rootPath = root.standardizedFileURL.path
        var rootStat = stat()
        guard lstat(rootPath, &rootStat) == 0 else {
            return DiskNode(path: rootPath, name: displayName(rootPath), isDirectory: true)
        }
        let node = scanParallel(rootPath, rootDev: rootStat.st_dev, depth: 0, keep: keepThreshold,
                                maxChildren: maxChildren, hardLinks: HardLinkSet(), progress: progress)
        let rootNode = node ?? DiskNode(path: rootPath, name: displayName(rootPath), isDirectory: true)
        return rootNode
    }

    /// The first `parallelDepth` levels are split across cores (so one huge folder such as
    /// ~/Projects does not run on a single thread); below that each subtree is one fts walk.
    nonisolated(unsafe) public static var parallelDepth = 2

    /// `split(path, depth)`: also spread this folder's children over cores (big folders from memory);
    /// `onDone`: every finished subtree as soon as it is final, for a map that fills in while scanning.
    static func scanParallel(_ path: String, rootDev: dev_t, depth: Int, keep: Int64, maxChildren: Int,
                             hardLinks: HardLinkSet, progress: DiskScanProgress,
                             grafts: [String: DiskNode] = [:],
                             split: ((String, Int) -> Bool)? = nil,
                             onDone: ((DiskNode) -> Void)? = nil) -> DiskNode? {
        if let g = grafts[path] { return g.copy() }   // measured already in this run
        var st = stat()
        guard lstat(path, &st) == 0, st.st_dev == rootDev else { return nil }
        let wide = depth < parallelDepth || (split?(path, depth) ?? false)
        guard wide, (st.st_mode & S_IFMT) == S_IFDIR else {
            let n = autoreleasepool {
                scanTree(path, rootDev: rootDev, keep: keep, maxChildren: maxChildren, hardLinks: hardLinks,
                         progress: progress, grafts: grafts)
            }
            if let n, depth > 0, !progress.isCancelled, (st.st_mode & S_IFMT) == S_IFDIR { onDone?(n.copy()) }
            return n
        }
        let node = DiskNode(path: path, name: depth == 0 ? displayName(path) : (path as NSString).lastPathComponent,
                            isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: path) else {
            node.unreadable = 1
            return node
        }
        var results = [DiskNode?](repeating: nil, count: entries.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: entries.count) { i in
            if progress.isCancelled { return }
            let child = (path == "/" ? "" : path) + "/" + entries[i]
            let r = scanParallel(child, rootDev: rootDev, depth: depth + 1, keep: keep, maxChildren: maxChildren,
                                 hardLinks: hardLinks, progress: progress, grafts: grafts, split: split, onDone: onDone)
            lock.lock(); results[i] = r; lock.unlock()
        }
        for case let child? in results {
            node.size += child.size
            node.fileCount += child.fileCount
            node.unreadable += child.unreadable
            if child.size >= keep {
                child.parent = node
                node.children.append(child)
            } else {
                node.otherSize += child.size
                node.otherCount += max(1, child.fileCount)
            }
        }
        finalize(node, maxChildren: maxChildren)
        if depth > 0 && !progress.isCancelled { onDone?(node.copy()) }
        return node
    }

    static func displayName(_ path: String) -> String {
        if path == "/" || path == "/System/Volumes/Data" { return "Macintosh HD" }
        return (path as NSString).lastPathComponent
    }

    /// One subtree with fts(3): post-order sizes, keeping only nodes above the threshold.
    static func scanTree(_ path: String, rootDev: dev_t, keep: Int64, maxChildren: Int,
                         hardLinks: HardLinkSet, progress: DiskScanProgress,
                         grafts: [String: DiskNode] = [:]) -> DiskNode? {
        if let g = grafts[path] { return g.copy() }
        var st = stat()
        guard lstat(path, &st) == 0, st.st_dev == rootDev else { return nil }  // other volume: skip
        let name = (path as NSString).lastPathComponent
        if (st.st_mode & S_IFMT) != S_IFDIR {
            let size = allocated(st, hardLinks)
            progress.add(items: 1, bytes: size, current: nil)
            let n = DiskNode(path: path, name: name, isDirectory: false)
            n.size = size
            n.fileCount = 1
            return n
        }

        var cPath = strdup(path)
        defer { free(cPath) }
        var argv: [UnsafeMutablePointer<CChar>?] = [cPath, nil]
        guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR, nil) else { return nil }
        defer { fts_close(fts) }

        var stack: [DiskNode] = []
        var top: DiskNode?
        var pendingItems = 0
        var pendingBytes: Int64 = 0

        func flush(_ current: String?) {
            progress.add(items: pendingItems, bytes: pendingBytes, current: current)
            pendingItems = 0
            pendingBytes = 0
        }

        while let ent = fts_read(fts) {
            let info = Int32(ent.pointee.fts_info)
            switch info {
            case FTS_D:
                let p = String(cString: ent.pointee.fts_path)
                if let g = grafts[p], let parent = stack.last {
                    // measured already in this run: take that result, do not walk it again
                    fts_set(fts, ent, FTS_SKIP)
                    let n = g.copy()
                    parent.size += n.size
                    parent.fileCount += n.fileCount
                    parent.unreadable += n.unreadable
                    if n.size >= keep { n.parent = parent; parent.children.append(n) }
                    else { parent.otherSize += n.size; parent.otherCount += 1 }
                    break
                }
                stack.append(DiskNode(path: p, name: (p as NSString).lastPathComponent, isDirectory: true))
            case FTS_DP, FTS_DNR:
                // FTS_DNR ("cannot read this directory") comes in post-order instead of FTS_DP,
                // so it must close the directory too, or the whole stack goes out of step.
                // A directory skipped with FTS_SKIP (grafted) also comes back here: it was never pushed.
                if info == FTS_DP, let last = stack.last, last.path != String(cString: ent.pointee.fts_path) { break }
                guard let node = stack.popLast() else { break }
                if info == FTS_DNR { node.unreadable += 1 }
                finalize(node, maxChildren: maxChildren)
                if let parent = stack.last {
                    parent.size += node.size
                    parent.fileCount += node.fileCount
                    parent.unreadable += node.unreadable
                    if node.size >= keep {
                        node.parent = parent
                        parent.children.append(node)
                    } else {
                        parent.otherSize += node.size
                        parent.otherCount += 1
                    }
                } else {
                    top = node
                }
            case FTS_ERR:
                stack.last?.unreadable += 1
            case FTS_DC:
                break  // directory cycle
            default:
                // files, symlinks (not followed), special files
                guard let sp = ent.pointee.fts_statp else { break }
                let size = allocated(sp.pointee, hardLinks)
                guard let parent = stack.last else { break }
                parent.size += size
                parent.fileCount += 1
                if size >= keep {
                    let p = String(cString: ent.pointee.fts_path)
                    let n = DiskNode(path: p, name: (p as NSString).lastPathComponent, isDirectory: false)
                    n.size = size
                    n.fileCount = 1
                    n.parent = parent
                    parent.children.append(n)
                } else {
                    parent.otherSize += size
                    parent.otherCount += 1
                }
                pendingItems += 1
                pendingBytes += size
                if pendingItems >= 2000 {
                    flush(String(cString: ent.pointee.fts_path))
                    if progress.isCancelled { return top ?? stack.first }
                }
            }
        }
        flush(nil)
        // Safety net: if anything left the stack open, fold it up instead of losing the result.
        while let node = stack.popLast() {
            finalize(node, maxChildren: maxChildren)
            if let parent = stack.last {
                parent.size += node.size
                parent.fileCount += node.fileCount
                parent.unreadable += node.unreadable
                if node.size >= keep { node.parent = parent; parent.children.append(node) }
                else { parent.otherSize += node.size; parent.otherCount += 1 }
            } else {
                top = node
            }
        }
        return top
    }

    static func finalize(_ node: DiskNode, maxChildren: Int) {
        node.children.sort { $0.size > $1.size }
        if node.children.count > maxChildren {
            for extra in node.children[maxChildren...] {
                node.otherSize += extra.size
                node.otherCount += 1
            }
            node.children.removeSubrange(maxChildren...)
        }
    }

    /// Bytes actually used on disk (sparse and cloud-only files count as what they occupy).
    static func allocated(_ st: stat, _ hardLinks: HardLinkSet) -> Int64 {
        if st.st_nlink > 1 && (st.st_mode & S_IFMT) == S_IFREG && !hardLinks.insert(dev: st.st_dev, ino: st.st_ino) {
            return 0  // another name of a file already counted
        }
        return Int64(st.st_blocks) * 512
    }
}

final class HardLinkSet: @unchecked Sendable {
    private var seen = Set<UInt64>()
    private let lock = NSLock()

    /// True if this (dev, inode) is new.
    func insert(dev: dev_t, ino: ino_t) -> Bool {
        let key = (UInt64(UInt32(bitPattern: dev)) << 40) ^ UInt64(ino)
        lock.lock(); defer { lock.unlock() }
        return seen.insert(key).inserted
    }
}

/// Lays out circles of the given areas without overlap, largest in the middle (front-chain greedy).
/// Returns centres and radii in an abstract space; the view scales them to fit.
public enum BubblePack {
    public struct Circle: Sendable {
        public var x: Double
        public var y: Double
        public var r: Double
        public init(x: Double, y: Double, r: Double) { self.x = x; self.y = y; self.r = r }
    }

    public static func pack(_ values: [Double]) -> [Circle] {
        var placed: [Circle] = []
        for v in values {
            let r = max(sqrt(max(v, 0) / .pi), 0.0001)
            if placed.isEmpty { placed.append(Circle(x: 0, y: 0, r: r)); continue }
            if placed.count == 1 { placed.append(Circle(x: placed[0].r + r, y: 0, r: r)); continue }
            // Candidate spots: tangent to every pair of placed circles; pick the one closest to the origin.
            var best: Circle?
            var bestDist = Double.infinity
            for i in 0..<placed.count {
                for j in (i + 1)..<placed.count {
                    for c in tangent(placed[i], placed[j], r) where !overlaps(c, placed) {
                        let d = c.x * c.x + c.y * c.y
                        if d < bestDist { bestDist = d; best = c }
                    }
                }
            }
            if best == nil {  // fallback: put it outside everything
                let far = placed.map { hypot($0.x, $0.y) + $0.r }.max() ?? 0
                best = Circle(x: far + r, y: 0, r: r)
            }
            placed.append(best!)
        }
        return placed
    }

    static func overlaps(_ c: Circle, _ all: [Circle]) -> Bool {
        all.contains { hypot($0.x - c.x, $0.y - c.y) < $0.r + c.r - 1e-9 * max($0.r, c.r) * 1e3 }
    }

    /// The two positions of a circle of radius r touching both a and b.
    static func tangent(_ a: Circle, _ b: Circle, _ r: Double) -> [Circle] {
        let ra = a.r + r, rb = b.r + r
        let dx = b.x - a.x, dy = b.y - a.y
        let d = hypot(dx, dy)
        guard d > 0, d <= ra + rb, d >= abs(ra - rb) else { return [] }
        let l = (ra * ra - rb * rb + d * d) / (2 * d)
        let h = sqrt(max(ra * ra - l * l, 0))
        let mx = a.x + dx * l / d, my = a.y + dy * l / d
        return [Circle(x: mx + h * dy / d, y: my - h * dx / d, r: r),
                Circle(x: mx - h * dy / d, y: my + h * dx / d, r: r)]
    }
}
