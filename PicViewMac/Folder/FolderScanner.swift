import Foundation
import ImageIO

/// Enumerates the current folder only (never subdirectories) and can fill in
/// image dimensions lazily when dimension sorting is requested.
protocol FolderDirectoryScanning: Sendable {
    func scan(directory: URL, excludingExtensions: Set<String>, includingURL: URL?) async throws -> [FolderItem]
}

public struct FolderScanner: Sendable, FolderDirectoryScanning {
    public init() {}

    public static let resourceKeys: [URLResourceKey] = [
        .isDirectoryKey, .isPackageKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey
    ]

    public func scan(containing fileURL: URL) async throws -> [FolderItem] {
        try await Task.detached(priority: .userInitiated) {
            try Self.scanSynchronously(directory: fileURL.deletingLastPathComponent())
        }.value
    }

    public func scan(directory: URL, excludingExtensions: Set<String> = [],
                     includingURL: URL? = nil) async throws -> [FolderItem] {
        try await Task.detached(priority: .userInitiated) {
            try Self.scanSynchronously(directory: directory, excludingExtensions: excludingExtensions,
                                       includingURL: includingURL)
        }.value
    }

    static func scanSynchronously(directory: URL, excludingExtensions: Set<String> = [],
                                  includingURL: URL? = nil) throws -> [FolderItem] {
        var contents = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: resourceKeys,
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        )
        // Directory enumeration can expand /var to /private/var. Keep one spelling for
        // every cell and the early decode, even if a different file is opened next.
        let alignParent = contents.first.map { $0.deletingLastPathComponent().path != directory.path } ?? false
        // Read fresh attributes: a URL from a previous scan may cache a removed file.
        var requested: URL?
        if let file = includingURL, SupportedImageTypes.isCandidate(file),
           file.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path {
            let fresh = URL(fileURLWithPath: file.path)
            if let values = try? fresh.resourceValues(forKeys: [.isRegularFileKey, .nameKey]),
               values.isRegularFile == true {
                requested = directory.appendingPathComponent(values.name ?? file.lastPathComponent)
                if let requested, !contents.contains(where: { $0.lastPathComponent == requested.lastPathComponent }) {
                    // Ordinary browsing skips hidden entries. An explicit open includes just this one.
                    contents.append(requested)
                }
            }
        }
        var items: [FolderItem] = []
        items.reserveCapacity(contents.count)
        for url in contents where SupportedImageTypes.isCandidate(url) {
            let explicit = url.lastPathComponent == requested?.lastPathComponent
            if !explicit && excludingExtensions.contains(url.pathExtension.lowercased()) { continue }
            let values = try? url.resourceValues(forKeys: Set(resourceKeys))
            if values?.isDirectory == true || values?.isPackage == true { continue }
            let itemURL = alignParent ? directory.appendingPathComponent(url.lastPathComponent, isDirectory: false) : url
            items.append(FolderItem(
                url: itemURL,
                id: Self.identity(for: itemURL),
                byteSize: values?.fileSize.map(Int64.init),
                creationDate: values?.creationDate,
                modificationDate: values?.contentModificationDate
            ))
        }
        return items
    }

    static func identity(for url: URL) -> FileIdentity {
        var inode: UInt64?
        var volume: UInt64?
        if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) {
            inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
            volume = (attributes[.systemNumber] as? NSNumber)?.uint64Value
        }
        return FileIdentity(url: url, inode: inode, volumeIdentifier: volume)
    }

    /// Reads only the header of each file; used exclusively by dimension sorting.
    public static func fillDimensions(_ items: [FolderItem]) async -> [FolderItem] {
        await Task.detached(priority: .utility) {
            items.map { item in
                guard item.pixelSize == nil else { return item }
                var copy = item
                copy.pixelSize = pixelSize(of: item.url)
                return copy
            }
        }.value
    }

    /// Header-only probe; the implementation lives in the imaging layer so the
    /// drawer's oversized decision and dimension sorting can never disagree.
    static func pixelSize(of url: URL) -> CGSize? {
        ImageHeaderProbe.pixelSize(of: url)
    }
}
