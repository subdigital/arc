import CryptoKit
import Foundation

/// Downloads Linear-hosted uploads into a folder, remembering each by URL so a re-run reuses what is already there.
enum FileDownloader {
    struct Result: Sendable {
        struct StagedFile: Sendable {
            let file: URL
            let destination: URL
            let prefetched: Bool
        }

        var staged: [String: StagedFile] = [:]
        var files: [String: URL] = [:]
        var downloaded = 0
        var cached = 0
        var failed: [String] = []

        /// Publish only after the import transaction has checked enrollment under the writer lock.
        mutating func publish() {
            let manager = FileManager.default
            for (url, item) in staged {
                do {
                    if manager.fileExists(atPath: item.destination.path) {
                        cached += 1
                    } else {
                        try manager.createDirectory(
                            at: item.destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try manager.moveItem(at: item.file, to: item.destination)
                        if item.prefetched { cached += 1 } else { downloaded += 1 }
                    }
                    files[url] = item.destination
                } catch {
                    failed.append(url)
                }
            }
        }
    }

    /// The cache key for a hosted upload: its URL without the query (signed links carry a changing token).
    static func key(for urlString: String) -> String {
        let stable =
            urlString.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init)
            ?? urlString
        return SHA256.hash(data: Data(stable.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16).description
    }

    /// `prefetched` may contain files laid out like `cache` (`<key>/<filename>`) that were saved while a signed link was still valid.
    static func download(urls: [String], names: [String: String], into staging: URL, cache: URL, prefetched: URL) async
        -> Result
    {
        var result = Result()
        let fm = FileManager.default
        var pending: [(url: String, item: Result.StagedFile)] = []
        for urlString in urls {
            guard let url = URL(string: urlString) else {
                result.failed.append(urlString)
                continue
            }
            let digest = key(for: urlString)
            let urlName = ArcStore.safeFilename(url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent)
            // Prefer the file's real name (from the embed that mentions it) so it keeps its extension.
            let name = names[urlString].map(ArcStore.safeFilename) ?? urlName
            let destination = cache.appendingPathComponent(digest).appendingPathComponent(name)
            if fm.fileExists(atPath: destination.path) {
                result.files[urlString] = destination
                result.cached += 1
                continue
            }
            let file = staging.appendingPathComponent(digest).appendingPathComponent(name)
            let saved = prefetched.appendingPathComponent(digest).appendingPathComponent(urlName)
            if fm.fileExists(atPath: saved.path) {
                do {
                    if !fm.fileExists(atPath: file.path) {
                        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try fm.copyItem(at: saved, to: file)
                    }
                    result.staged[urlString] = .init(file: file, destination: destination, prefetched: true)
                    continue
                } catch {
                    // Try the hosted upload if its prefetched copy is unreadable.
                }
            }
            pending.append((urlString, .init(file: file, destination: destination, prefetched: false)))
        }
        // A few at a time keeps the server happy.
        let batchSize = 4
        var index = 0
        while index < pending.count {
            let batch = Array(pending[index..<min(index + batchSize, pending.count)])
            index += batchSize
            await withTaskGroup(of: (String, Result.StagedFile?).self) { group in
                for (url, item) in batch {
                    group.addTask { (url, await fetch(url, to: item.file) == nil ? nil : item) }
                }
                for await (url, item) in group {
                    if let item {
                        result.staged[url] = item
                    } else {
                        result.failed.append(url)
                    }
                }
            }
        }
        return result
    }

    private static func fetch(_ urlString: String, to destination: URL) async -> URL? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        for attempt in 0..<2 {
            if let (data, response) = try? await URLSession.shared.data(for: request),
                let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode)
            {
                do {
                    try FileManager.default.createDirectory(
                        at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: destination, options: .atomic)
                    return destination
                } catch { return nil }
            }
            if attempt == 0 { try? await Task.sleep(for: .seconds(1)) }
        }
        return nil
    }
}
