import Darwin
import Foundation

/// `(inode, mtime, size)` fingerprint from `stat(2)`, used by periodic
/// activity monitors to skip re-opening unchanged SQLite databases and
/// re-reading unchanged transcript or plugin files on every tick (#661).
struct FileStamp: Equatable, Sendable {
    let inode: UInt64
    let mtimeSec: Int
    let mtimeNsec: Int
    let size: Int64

    static func ofFile(atPath path: String) -> FileStamp? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return FileStamp(stat: info)
    }

    init(inode: UInt64, mtimeSec: Int, mtimeNsec: Int, size: Int64) {
        self.inode = inode
        self.mtimeSec = mtimeSec
        self.mtimeNsec = mtimeNsec
        self.size = size
    }

    init(stat info: stat) {
        self.inode = UInt64(info.st_ino)
        self.mtimeSec = info.st_mtimespec.tv_sec
        self.mtimeNsec = info.st_mtimespec.tv_nsec
        self.size = info.st_size
    }

    /// Combined fingerprint of a SQLite database and its `-wal` sidecar, since
    /// writes in WAL mode move `-wal` without touching the main file.
    struct Database: Equatable, Sendable {
        let main: FileStamp?
        let wal: FileStamp?

        var exists: Bool { main != nil || wal != nil }
    }

    static func ofDatabase(at url: URL) -> Database {
        Database(
            main: ofFile(atPath: url.path),
            wal: ofFile(atPath: url.path + "-wal")
        )
    }
}
