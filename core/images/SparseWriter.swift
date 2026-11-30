import Foundation

/// Writes a file, leaving all-zero chunks as holes so raw disk images stay sparse.
final class SparseWriter {
    private var fd: Int32
    private var offset: off_t = 0
    /// Bytes written since free space was last checked.
    private var sinceCheck = 0
    private let path: String
    private let zeros = [UInt8](repeating: 0, count: 1 << 20)

    init(_ url: URL) throws {
        path = url.path
        fd = open(url.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { throw CLIError.failure("cannot create \(url.path): \(String(cString: strerror(errno)))") }
    }

    /// Writes a chunk of any size, leaving each all-zero megabyte of it as a hole.
    func write(_ chunk: Data) throws {
        var start = chunk.startIndex
        while start < chunk.endIndex {
            let end = min(start + zeros.count, chunk.endIndex)
            try writeSlice(chunk[start..<end])
            start = end
        }
    }

    /// Leaves a stretch of zeros as a hole.
    func skip(_ count: UInt64) {
        offset += off_t(count)
    }

    private func writeSlice(_ slice: Data) throws {
        let isHole = slice.withUnsafeBytes { memcmp($0.baseAddress!, zeros, slice.count) == 0 }
        if isHole {
            offset += off_t(slice.count)
            return
        }
        try slice.withUnsafeBytes { raw in
            var done = 0
            while done < raw.count {
                let n = pwrite(fd, raw.baseAddress! + done, raw.count - done, offset + off_t(done))
                guard n > 0 else { throw CLIError.failure("write failed: \(String(cString: strerror(errno)))") }
                done += n
            }
        }
        offset += off_t(slice.count)
        sinceCheck += slice.count
        if sinceCheck >= Self.checkEvery {
            sinceCheck = 0
            try checkSpace()
        }
    }

    /// How often free space is checked, and how much must stay free: a small compressed image can expand to fill the
    /// volume (a qcow2's tables can point every cluster at one), and the Mac must not be left without space.
    nonisolated(unsafe) static var checkEvery = 256 << 20
    nonisolated(unsafe) static var keepFree: UInt64 = 2 << 30

    private func checkSpace() throws {
        var stats = statfs()
        guard fstatfs(fd, &stats) == 0 else { return }
        let free = UInt64(stats.f_bavail) * UInt64(stats.f_bsize)
        guard free >= Self.keepFree else {
            throw CLIError.failure("the image grew to \(offset >> 20) MiB, leaving less than \(Self.keepFree >> 30) GiB free on the volume of \(path); free some space or pull a smaller image")
        }
    }

    /// A writer given up on (a damaged source) closes its file here, so the file's space is freed once it is removed.
    deinit { if fd >= 0 { close(fd) } }

    func finish() throws {
        defer { close(fd); fd = -1 }
        guard ftruncate(fd, offset) == 0 else { throw CLIError.failure("truncate failed: \(String(cString: strerror(errno)))") }
    }
}
