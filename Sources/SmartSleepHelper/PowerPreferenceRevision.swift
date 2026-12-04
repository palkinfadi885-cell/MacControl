import CryptoKit
import Darwin
import Foundation
import SmartSleepKit

// SleepDisabled has no owner ID. A revision detects changes to the backing preference file,
// including a replacement containing identical bytes. It is not an atomic compare-and-set.
enum PowerPreferenceRevision {
    static func read(disabled: Bool) -> String? {
        let path = "/Library/Preferences/com.apple.PowerManagement.plist"
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }

        var first = stat()
        guard fstat(fd, &first) == 0, first.st_uid == 0, first.st_mode & S_IFMT == S_IFREG,
              first.st_mode & 0o022 == 0, first.st_size > 0, first.st_size <= 64 * 1024 else { return nil }
        guard let data = try? handle.read(upToCount: Int(first.st_size)), data.count == first.st_size,
              (try? PowerStateReader.configuredFlag(in: data)) == disabled else { return nil }

        var current = stat()
        guard lstat(path, &current) == 0, metadata(first) == metadata(current) else { return nil }
        var evidence = Data(metadata(first).utf8)
        evidence.append(data)
        return SHA256.hash(data: evidence).map { String(format: "%02x", $0) }.joined()
    }

    private static func metadata(_ info: stat) -> String {
        "\(info.st_dev):\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)"
    }
}
