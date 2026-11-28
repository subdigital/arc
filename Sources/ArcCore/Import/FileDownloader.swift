import CryptoKit
import Foundation

/// Downloads Linear-hosted uploads into a folder, remembering each by URL so a re-run reuses what is already there.
enum FileDownloader {
    struct Result {
        var files: [String: URL] = [:]
        var downloaded = 0
        var cached = 0
        var failed: [String] = []
    }

    /// The cache key for a hosted upload: its URL without the query (signed links carry a changing token).
    static func key(for urlString: String) -> String {
        let stable = urlString.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? urlString
        return SHA256.hash(data: Data(stable.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16).description
    }

    /// `prefetched` is an optional folder laid out like `directory` (`<key>/<filename>`), holding files that were
    /// saved while a signed link was still valid (see scripts/fetch-linear-upload.sh).
    static func download(urls: [String], names: [String: String] = [:], into directory: URL, prefetched: URL? = nil) async -> Result {
        var result = Result()
        let fm = FileManager.default
        var pending: [(url: String, destination: URL)] = []
        for urlString in urls {
            guard let url = URL(string: urlString) else { result.failed.append(urlString); continue }
            let digest = key(for: urlString)
            let urlName = ArcStore.safeFilename(url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent)
            // Prefer the file's real name (from the embed that mentions it) so it keeps its extension.
            let name = names[urlString].map(ArcStore.safeFilename) ?? urlName
            let destination = directory.appendingPathComponent(digest).appendingPathComponent(name)
            if !fm.fileExists(atPath: destination.path), let prefetched {
                let saved = prefetched.appendingPathComponent(digest).appendingPathComponent(urlName)
                if fm.fileExists(atPath: saved.path) {
                    try? fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? fm.copyItem(at: saved, to: destination)
                }
            }
            if fm.fileExists(atPath: destination.path) {
                result.files[urlString] = destination
                result.cached += 1
            } else {
                pending.append((urlString, destination))
            }
        }
        // A few at a time keeps the server happy.
        let batchSize = 4
        var index = 0
        while index < pending.count {
            let batch = Array(pending[index..<min(index + batchSize, pending.count)])
            index += batchSize
            await withTaskGroup(of: (String, URL?).self) { group in
                for item in batch {
                    group.addTask { (item.url, await fetch(item.url, to: item.destination)) }
                }
                for await (url, file) in group {
                    if let file {
                        result.files[url] = file
                        result.downloaded += 1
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
               let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                do {
                    try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: destination, options: .atomic)
                    return destination
                } catch { return nil }
            }
            if attempt == 0 { try? await Task.sleep(for: .seconds(1)) }
        }
        return nil
    }
}
