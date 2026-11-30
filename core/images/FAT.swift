import Foundation

/// Reads files from the root directory of a FAT16 or FAT32 volume in a raw disk image (on its own, or as the first
/// partition of a GPT or MBR disk), in-process, so a disk a guest wrote is never mounted or attached: the host's file
/// system drivers never see it, and nothing in it (a symlink, another file system) is followed. Every offset and cluster
/// chain is checked against the image, and a chain is cut at the volume's cluster count, so a loop ends.
struct FATVolume {
    private let handle: FileHandle
    private let fileSize: UInt64
    private let base: UInt64
    private let bytesPerSector: UInt64
    private let bytesPerCluster: UInt64
    private let fatOffset: UInt64
    let fat32: Bool
    private let rootRegion: (offset: UInt64, length: UInt64)?
    private let rootCluster: UInt32
    private let dataOffset: UInt64
    private let clusterCount: UInt32

    enum Failure: Error { case notFAT }

    init(image: URL) throws {
        let handle = try FileHandle(forReadingFrom: image)
        let fileSize = try handle.seekToEnd()
        self.handle = handle
        self.fileSize = fileSize
        func read(_ offset: UInt64, _ count: Int) throws -> [UInt8] { try Self.read(handle, fileSize, offset, count) }
        let first = try read(0, 1024)
        if Array(first[512..<520]) == Array("EFI PART".utf8) {
            let entries = Self.u64(first, 512 + 72)
            guard entries < fileSize / 512 else { throw Failure.notFAT }
            base = Self.u64(try read(entries * 512, 48), 32) * 512
        } else if first[510] == 0x55, first[511] == 0xAA, first[446 + 4] != 0, !Self.isBootSector(first) {
            base = UInt64(Self.u32(first, 446 + 8)) * 512
        } else {
            base = 0
        }
        let boot = try read(base, 512)
        guard Self.isBootSector(boot) else { throw Failure.notFAT }
        bytesPerSector = UInt64(Self.u16(boot, 11))
        let sectorsPerCluster = UInt64(boot[13])
        let reserved = UInt64(Self.u16(boot, 14))
        let fats = UInt64(boot[16])
        let rootEntries = UInt64(Self.u16(boot, 17))
        let fatSectors = Self.u16(boot, 22) != 0 ? UInt64(Self.u16(boot, 22)) : UInt64(Self.u32(boot, 36))
        let totalSectors = Self.u16(boot, 19) != 0 ? UInt64(Self.u16(boot, 19)) : UInt64(Self.u32(boot, 32))
        guard [512, 1024, 2048, 4096].contains(bytesPerSector), (1...128).contains(sectorsPerCluster),
              sectorsPerCluster & (sectorsPerCluster - 1) == 0, reserved > 0, (1...2).contains(fats), fatSectors > 0 else {
            throw Failure.notFAT
        }
        bytesPerCluster = bytesPerSector * sectorsPerCluster
        let rootSectors = (rootEntries * 32 + bytesPerSector - 1) / bytesPerSector
        let dataSector = reserved + fats * fatSectors + rootSectors
        guard totalSectors > dataSector, base + totalSectors * bytesPerSector <= fileSize else { throw Failure.notFAT }
        let clusters = (totalSectors - dataSector) / sectorsPerCluster
        // FAT12 (under 4085 clusters) is not read; a recipe's volume is never that small.
        guard clusters >= 4085, clusters < 0x0FFF_FFF5 else { throw Failure.notFAT }
        clusterCount = UInt32(clusters)
        fat32 = clusters >= 65525
        fatOffset = base + reserved * bytesPerSector
        dataOffset = base + dataSector * bytesPerSector
        if fat32 {
            rootRegion = nil
            rootCluster = Self.u32(boot, 44) & 0x0FFF_FFFF
        } else {
            rootRegion = (fatOffset + fats * fatSectors * bytesPerSector, rootEntries * 32)
            rootCluster = 0
        }
    }

    /// The contents of the root directory's file NAME (an 8.3 name, any case), at most `limit` bytes of it; nil when
    /// there is none.
    func file(_ name: String, limit: Int = 1 << 20) throws -> Data? {
        guard let target = Self.shortName(name) else { return nil }
        let directory: [UInt8] = if let rootRegion {
            try read(rootRegion.offset, Int(rootRegion.length))
        } else {
            try chainBytes(from: rootCluster, limit: 4 << 20)
        }
        var offset = 0
        while offset + 32 <= directory.count {
            let entry = Array(directory[offset..<offset + 32])
            offset += 32
            if entry[0] == 0 { break }
            // Deleted, a long name's part, a volume label, or a directory.
            if entry[0] == 0xE5 || entry[11] == 0x0F || entry[11] & 0x18 != 0 { continue }
            guard Array(entry[0..<11]) == target else { continue }
            let start = (UInt32(Self.u16(entry, 20)) << 16 | UInt32(Self.u16(entry, 26))) & 0x0FFF_FFFF
            let size = Int(Self.u32(entry, 28))
            guard size > 0 else { return Data() }
            return Data(try chainBytes(from: start, limit: min(size, limit)))
        }
        return nil
    }

    /// The bytes of a cluster chain, up to `limit`.
    private func chainBytes(from start: UInt32, limit: Int) throws -> [UInt8] {
        var bytes: [UInt8] = []
        var cluster = start
        var steps: UInt32 = 0
        while bytes.count < limit {
            guard cluster >= 2, cluster < clusterCount + 2 else { throw Failure.notFAT }
            steps += 1
            guard steps <= clusterCount else { throw Failure.notFAT }
            let take = min(Int(bytesPerCluster), limit - bytes.count)
            bytes += try read(dataOffset + UInt64(cluster - 2) * bytesPerCluster, take)
            let next = try nextCluster(cluster)
            if next >= (fat32 ? 0x0FFF_FFF8 : 0xFFF8) { break }
            cluster = next
        }
        return bytes
    }

    private func nextCluster(_ cluster: UInt32) throws -> UInt32 {
        if fat32 { return Self.u32(try read(fatOffset + UInt64(cluster) * 4, 4), 0) & 0x0FFF_FFFF }
        return UInt32(Self.u16(try read(fatOffset + UInt64(cluster) * 2, 2), 0))
    }

    private func read(_ offset: UInt64, _ count: Int) throws -> [UInt8] { try Self.read(handle, fileSize, offset, count) }

    private static func read(_ handle: FileHandle, _ fileSize: UInt64, _ offset: UInt64, _ count: Int) throws -> [UInt8] {
        guard count >= 0, offset <= fileSize, UInt64(count) <= fileSize - offset else { throw Failure.notFAT }
        try handle.seek(toOffset: offset)
        let data = [UInt8](try handle.read(upToCount: count) ?? Data())
        guard data.count == count else { throw Failure.notFAT }
        return data
    }

    /// NAME as a directory entry's 11 bytes (`INSTALL OK `), or nil when it is not an 8.3 name.
    static func shortName(_ name: String) -> [UInt8]? {
        let parts = name.uppercased().split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), (1...8).contains(parts[0].count), (parts.count == 1 || parts[1].count <= 3),
              name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "_-.".contains($0)) }) else { return nil }
        func padded(_ text: Substring, _ width: Int) -> [UInt8] { Array(text.utf8) + Array(repeating: 0x20, count: width - text.count) }
        return padded(parts[0], 8) + padded(parts.count == 2 ? parts[1] : "", 3)
    }

    private static func isBootSector(_ bytes: [UInt8]) -> Bool {
        bytes.count >= 512 && bytes[510] == 0x55 && bytes[511] == 0xAA && (bytes[0] == 0xEB || bytes[0] == 0xE9)
    }
    private static func u16(_ b: [UInt8], _ i: Int) -> UInt16 { UInt16(b[i]) | UInt16(b[i + 1]) << 8 }
    private static func u32(_ b: [UInt8], _ i: Int) -> UInt32 { UInt32(u16(b, i)) | UInt32(u16(b, i + 2)) << 16 }
    private static func u64(_ b: [UInt8], _ i: Int) -> UInt64 { UInt64(u32(b, i)) | UInt64(u32(b, i + 4)) << 32 }
}
