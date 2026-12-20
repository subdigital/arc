import Darwin
import Foundation

/// Resolves only regular files under this database's attachment directory, never a stored absolute URL.
enum AttachmentFiles {
    static func components(_ relativePath: String) -> [String]? {
        let components = relativePath.components(separatedBy: "/")
        guard !relativePath.utf8.contains(0), components.allSatisfy({ !["", ".", ".."].contains($0) }) else {
            return nil
        }
        return components
    }

    static func regularFile(_ relativePath: String, in root: URL) -> URL? {
        location(relativePath, in: root, allowingMissing: false)
    }

    /// Missing paths are usable as known identities, but existing components must not be symlinks.
    static func location(_ relativePath: String, in root: URL, allowingMissing: Bool) -> URL? {
        guard let components = components(relativePath) else { return nil }
        var url = root
        var info = stat()
        if lstat(url.path, &info) != 0 {
            guard allowingMissing, errno == ENOENT else { return nil }
        } else if info.st_mode & S_IFMT != S_IFDIR {
            return nil
        }
        for (index, component) in components.enumerated() {
            url.appendPathComponent(component, isDirectory: index < components.count - 1)
            if lstat(url.path, &info) != 0 {
                guard allowingMissing, errno == ENOENT else { return nil }
            } else if info.st_mode & S_IFMT != (index == components.count - 1 ? S_IFREG : S_IFDIR) {
                return nil
            }
        }
        return url
    }

    static func read(_ relativePath: String, in root: URL) throws -> Data {
        guard let components = components(relativePath), let filename = components.last else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        var directory = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
        defer { close(directory) }
        for component in components.dropLast() {
            let next = openat(directory, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
            close(directory)
            directory = next
        }
        let descriptor = openat(directory, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return try handle.readToEnd() ?? Data()
    }

    @discardableResult
    static func store(_ data: Data, at relativePath: String, in root: URL) throws -> URL {
        guard let file = location(relativePath, in: root, allowingMissing: true) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        guard location(relativePath, in: root, allowingMissing: true) != nil else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        try data.write(to: file, options: .atomic)
        let handle = try FileHandle(forWritingTo: file)
        try handle.synchronize()
        return file
    }
}

extension Attachment {
    var migratedFilename: String {
        if let ownedPath, let name = AttachmentFiles.components(ownedPath)?.last {
            let prefix = name.hasPrefix("\(id)-") ? id : String(id.prefix(8))
            return ArcStore.safeFilename(String(name.dropFirst(prefix.count + 1)))
        }
        return ArcStore.safeFilename(path.flatMap { AttachmentFiles.components($0)?.last } ?? title)
    }

    var ownedPath: String? {
        guard let path, let components = AttachmentFiles.components(path), components.count == 2,
            components[0] == ticketId, UUID(uuidString: ticketId) != nil, UUID(uuidString: id) != nil,
            components[1].hasPrefix("\(id)-") || components[1].hasPrefix("\(id.prefix(8))-")
        else { return nil }
        return path
    }

    var cachedPath: String? {
        guard let assetDigest, TrackerSyncAsset.isDigest(assetDigest), UUID(uuidString: id) != nil else { return nil }
        return "synced/\(id)/\(assetDigest)/\(ArcStore.safeFilename(filename ?? title))"
    }
}
