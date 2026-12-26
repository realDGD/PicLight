import Foundation

/// Finder stores a folder's view options under its name in the parent's
/// .DS_Store. Only use an exact folder record and a recognized sort column.
struct FinderOrder: Equatable, Sendable {
    var key: ImageSortKey
    var direction: SortDirection

    static func read(_ folder: URL) async -> Self? {
        await Task.detached(priority: .userInitiated) {
            let finder = UserDefaults.standard.persistentDomain(forName: "com.apple.finder") ?? [:]
            let data = readStore(for: folder)
            return resolve(data, folder: folder.lastPathComponent, finder: finder)
        }.value
    }

    private static func readStore(for folder: URL) -> Data? {
        let url = folder.deletingLastPathComponent().appendingPathComponent(".DS_Store")
        // Bound the work and never follow a metadata symlink or block on a pipe.
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= 8 * 1024 * 1024,
              let data = try? handle.read(upToCount: Int(info.st_size)) else { return nil }
        return data
    }

    static func resolve(_ data: Data?, folder: String, finder: [String: Any]) -> Self? {
        if let data, let local = parse(data, folder: folder, finder: finder) { return local }
        // Finder often stores no per-folder record when using the shared view.
        let standard = finder["StandardViewSettings"] as? [String: Any]
        switch finder["FXPreferredViewStyle"] as? String {
        case "clmv": return columnOrder(finder)
        case "Nlsv", "lsvw":
            let list = standard?["ExtendedListViewSettingsV2"] ?? standard?["ListViewSettings"]
            return listOrder(list as? [String: Any])
        case "icnv":
            guard let icon = standard?["IconViewSettings"] as? [String: Any],
                  let column = icon["arrangeBy"] as? String else { return nil }
            return order(column, ascending: nil)
        default: return nil
        }
    }

    private static func columnOrder(_ finder: [String: Any]) -> Self? {
        let standard = finder["StandardViewOptions"] as? [String: Any]
        let columns = standard?["ColumnViewOptions"] as? [String: Any]
        guard let arrangement = columns?["ArrangeBy"] as? String else { return nil }
        return order(arrangement == "dnam" ? "name" : arrangement, ascending: nil)
    }

    static func parse(_ data: Data, folder: String, finder: [String: Any] = [:]) -> Self? {
        guard data.starts(with: [0, 0, 0, 1, 66, 117, 100, 49]) else { return nil }
        var name = Data()
        for spelling in [folder, folder.decomposedStringWithCanonicalMapping,
                         folder.precomposedStringWithCanonicalMapping] {
            var length = UInt32(spelling.utf16.count).bigEndian
            name = withUnsafeBytes(of: &length) { Data($0) }
            name.append(contentsOf: spelling.utf16.flatMap { [UInt8($0 >> 8), UInt8(truncatingIfNeeded: $0)] })
            if data.range(of: name) != nil { break }
        }
        func offset(_ tag: String) -> Int? {
            data.range(of: name + Data(tag.utf8))?.upperBound
        }
        func options(_ tag: String) -> [String: Any]? {
            guard let start = offset(tag + "blob"), start + 4 <= data.count else { return nil }
            let count = data[start..<(start + 4)].reduce(0) { $0 * 256 + Int($1) }
            guard count > 0, count <= 65536, start + 4 + count <= data.count else { return nil }
            let bytes = data.subdata(in: (start + 4)..<(start + 4 + count))
            guard bytes.starts(with: "bplist00".utf8) else { return nil }
            return try? PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any]
        }
        let style = offset("vstltype").map { String(decoding: data.dropFirst($0).prefix(4), as: UTF8.self) }
        if style == "clmv" { return columnOrder(finder) }
        let list = options("lsvC") ?? options("lsvp")
        if style == "icnv" || (style == nil && list == nil) {
            guard let column = options("icvp")?["arrangeBy"] as? String else { return nil }
            return order(column, ascending: nil)
        }
        return listOrder(list)
    }

    private static func listOrder(_ list: [String: Any]?) -> Self? {
        guard let list, let column = list["sortColumn"] as? String else { return nil }
        let columns = list["columns"]
        let selected = (columns as? [[String: Any]])?.first { $0["identifier"] as? String == column }
            ?? (columns as? [String: [String: Any]])?[column]
        return order(column, ascending: selected?["ascending"] as? Bool)
    }

    private static func order(_ column: String, ascending: Bool?) -> Self? {
        let key: ImageSortKey
        switch column {
        case "name": key = .filename
        case "dateModified", "modificationDate": key = .modificationDate
        case "dateCreated", "creationDate": key = .creationDate
        case "dateAdded": key = .dateAdded
        case "size": key = .fileSize
        case "kind": key = .kind
        default: return nil
        }
        let up = ascending ?? (key == .filename || key == .kind)
        return Self(key: key, direction: up ? .ascending : .descending)
    }
}
