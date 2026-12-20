import Darwin
import Foundation

/// Disposable sync stores are restricted to private, non-symlink directories under the user's temporary directory.
package struct TrackerSyncScratchDirectory {
    package static var root: URL {
        FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL
    }

    package let directory: URL
    package var path: String { directory.appendingPathComponent("tracker.sqlite").path }

    package init(directory: URL) throws {
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
            info.st_uid == geteuid(), info.st_mode & 0o077 == 0
        else {
            throw ArcError.invalidArgument(
                "Create a private, non-symlink disposable directory first: \(directory.path)")
        }
        self.directory = directory
    }

    package func requireFreshDirectory() throws {
        guard try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty else {
            throw ArcError.invalidArgument("Tracker verification setup requires an empty disposable directory.")
        }
    }

    package func createFreshStore() throws -> ArcStore {
        try requireFreshDirectory()
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            throw ArcError.invalidArgument("Could not create a fresh disposable database (errno \(errno)).")
        }
        close(descriptor)
        return try ArcStore(path: path)
    }
}
