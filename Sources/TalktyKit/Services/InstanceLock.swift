import Darwin
import Foundation

/// One process may own the hotkey, model and history for each user. The kernel
/// releases the lock on exit, even after a crash. Never unlink the lock file:
/// doing so while it is held would let another process lock a different inode.
public final class InstanceLock {
    private let descriptor: Int32

    public init?(at url: URL = AppPaths.supportDir.appendingPathComponent(".running")) throws {
        let flags = O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK
        let fd = open(url.path, flags, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            let code = errno
            if code == EWOULDBLOCK { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        descriptor = fd
    }

    deinit { close(descriptor) }
}
