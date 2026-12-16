import CryptoKit
import Foundation

/// Raw directory walk via readdir. Foundation's enumerators silently hide "._*" (AppleDouble) names,
/// so anything that must see every real file uses this instead. Symlinks are listed, never followed.
enum RawFS {
    static func walk(_ root: URL) -> [String] {
        var out: [String] = []
        func visit(_ dir: String, _ rel: String) {
            guard let d = opendir(dir) else { return }
            defer { closedir(d) }
            while let ent = readdir(d) {
                let name = withUnsafeBytes(of: ent.pointee.d_name) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
                if name == "." || name == ".." { continue }
                let full = dir + "/" + name
                let r = rel + "/" + name
                out.append(r)
                var st = stat()
                if lstat(full, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR { visit(full, r) }
            }
        }
        visit(root.standardizedFileURL.path, "")
        return out
    }
}

/// Forces data to the physical medium. exFAT has no journal: without this, a verified copy can
/// still be lost if the disk is unplugged or power fails right after the original is deleted.
enum Durable {
    static func flush(_ path: String) {
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return }
        defer { close(fd) }
        if fcntl(fd, F_FULLFSYNC) != 0 { fsync(fd) }
    }

    /// Every file and directory of a tree (including "._*" sidecars) is pushed to the disk with
    /// `fsync`, several at a time; then one `F_FULLFSYNC` makes the disk write out its own cache —
    /// which holds everything sent before it. Same guarantee as a full flush per file, without
    /// thousands of cache flushes on a USB disk.
    static func flushTree(_ url: URL) {
        let base = url.standardizedFileURL.path
        let paths = RawFS.walk(url).map { base + $0 }
        let next = Counter()
        DispatchQueue.concurrentPerform(iterations: min(8, max(1, paths.count))) { _ in
            while true {
                let i = next.take()
                guard i < paths.count else { return }
                var st = stat()
                guard lstat(paths[i], &st) == 0, (st.st_mode & S_IFMT) == S_IFREG || (st.st_mode & S_IFMT) == S_IFDIR else { continue }
                let fd = open(paths[i], O_RDONLY | O_NOFOLLOW)
                if fd >= 0 { fsync(fd); close(fd) }
            }
        }
        flush(base)
        flush(url.deletingLastPathComponent().path)
    }

    /// Atomic and durable: temp file → full flush → rename → flush directory.
    static func write(_ data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        try data.write(to: tmp)
        flush(tmp.path)
        guard rename(tmp.path, url.path) == 0 else {
            let err = errno
            try? FileManager.default.removeItem(at: tmp)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        flush(dir.path)
    }
}

enum Hashing {
    /// Names the OS or this app's exFAT copies may add; they never take part in a comparison.
    static func isNoise(_ name: String) -> Bool { name == ".DS_Store" || name.hasPrefix("._") }

    static func sha256(file url: URL) throws -> String { try sha256(path: url.path, onBytes: nil) }

    /// Reads with the page cache off (`F_NOCACHE`): a check of a 90 GB folder does not push
    /// everything else out of memory, and the copy is read back from the disk as far as macOS allows.
    static func sha256(path: String, onBytes: ((Int64) -> Void)?) throws -> String {
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw ParallelCopy.posix(errno, path) }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)
        var hasher = SHA256()
        let size = 4 << 20
        let buf = UnsafeMutableRawBufferPointer.allocate(byteCount: size, alignment: 16 << 10)
        defer { buf.deallocate() }
        while true {
            let n = read(fd, buf.baseAddress, size)
            if n < 0 {
                if errno == EINTR { continue }
                throw ParallelCopy.posix(errno, path)
            }
            if n == 0 { break }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buf[0..<n]))
            onBytes?(Int64(n))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Content hash of a file, or of a whole tree (relative paths + file hashes + symlink targets).
    /// Files are hashed by several threads; the result is the same as hashing them one by one.
    /// Sockets and pipes hold no data and take no part.
    static func treeHash(_ url: URL, monitor: TransferMonitor? = nil, task: String = tr("сверка", "verifying"), workers: Int = 4) throws -> String {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw CleanerError.notFound(url.path)
        }
        if !isDir.boolValue { return try hashOne(url.path, name: url.lastPathComponent, monitor: monitor, task: task) }
        var lines: [String] = []
        var files: [(rel: String, path: String)] = []
        let base = url.standardizedFileURL.path
        let e = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey], options: [])
        while let u = e?.nextObject() as? URL {
            if isNoise(u.lastPathComponent) { continue }
            // exFAT and APFS may hand back different Unicode forms of the same name (й, ё…)
            let rel = String(u.standardizedFileURL.path.dropFirst(base.count)).precomposedStringWithCanonicalMapping
            let v = try u.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey])
            if v.isSymbolicLink == true {
                lines.append("L \(rel) \((try? FileManager.default.destinationOfSymbolicLink(atPath: u.path)) ?? "")")
            } else if v.isDirectory == true {
                lines.append("D \(rel)")
            } else if v.isRegularFile == true {
                files.append((rel, u.path))
            }
        }
        let hashes = UnsafeMutableBufferPointer<String?>.allocate(capacity: files.count)
        hashes.initialize(repeating: nil)
        defer { hashes.deinitialize(); hashes.deallocate() }
        let failure = FirstError()
        let next = Counter()
        let out = hashes  // each index is written by exactly one thread
        DispatchQueue.concurrentPerform(iterations: max(1, min(workers, files.count))) { _ in
            while !failure.isSet {
                let i = next.take()
                guard i < files.count else { return }
                do {
                    out[i] = try hashOne(files[i].path, name: String(files[i].rel.dropFirst()), monitor: monitor, task: task)
                } catch { failure.set(error) }
            }
        }
        if let error = failure.error { throw error }
        for (i, f) in files.enumerated() { lines.append("F \(f.rel) \(hashes[i]!)") }
        lines.sort()
        let digest = SHA256.hash(data: Data(lines.joined(separator: "\n").utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func hashOne(_ path: String, name: String, monitor: TransferMonitor?, task: String) throws -> String {
        guard let monitor else { return try sha256(path: path, onBytes: nil) }
        var st = stat()
        let size = lstat(path, &st) == 0 ? Int64(st.st_size) : 0
        let lane = monitor.laneBegin(task, name, total: size)
        defer { monitor.laneEnd(lane) }
        return try sha256(path: path) { monitor.verified($0, lane: lane) }
    }
}
