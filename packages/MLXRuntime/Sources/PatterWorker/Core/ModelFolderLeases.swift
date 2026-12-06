import Darwin
import Foundation

/// While a worker can still page in a model, the library must retain its directory.
final class ModelFolderLeases {
    private var descriptors: [URL: Int32] = [:]

    func hold(_ directory: URL) throws {
        if descriptors[directory] != nil { return }
        let descriptor = open(directory.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
        var held = stat(), current = stat()
        guard flock(descriptor, LOCK_SH | LOCK_NB) == 0, fstat(descriptor, &held) == 0,
              stat(directory.path, &current) == 0, held.st_dev == current.st_dev, held.st_ino == current.st_ino else {
            close(descriptor)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EAGAIN))
        }
        descriptors[directory] = descriptor
    }

    func release(_ directory: URL) {
        if let descriptor = descriptors.removeValue(forKey: directory) {
            close(descriptor)
        }
    }

    deinit { for descriptor in descriptors.values { close(descriptor) } }
}
