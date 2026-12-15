import Foundation

/// 目录名、Build/Logs 等内容都不能单独证明归属。仅在新建目录时写入标记，
/// 遇到同名的旧目录、外部目录或符号链接一律不接管。
enum ManagedDerivedData {
    static let namespace = "XcodeControl-DerivedData"
    private static let marker = ".xcc-project-v1"

    static func root(in parent: URL) -> URL {
        parent.appendingPathComponent(namespace, isDirectory: true)
    }

    static func isDirectory(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeDirectory
    }

    static func owner(of directory: URL) -> String? {
        let root = directory.deletingLastPathComponent()
        let file = directory.appendingPathComponent(marker)
        guard root.lastPathComponent == namespace, isDirectory(root), isDirectory(directory),
              (try? FileManager.default.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType) == .typeRegular,
              let path = try? String(contentsOf: file, encoding: .utf8), path.hasPrefix("/"),
              ProjectService.derivedDataPath(for: URL(fileURLWithPath: path), root: root)
                .lastPathComponent == directory.lastPathComponent else { return nil }
        return path
    }

    static func prepare(_ directory: URL?, project: URL) throws {
        guard let directory else { return }
        let root = directory.deletingLastPathComponent()
        let fm = FileManager.default
        guard root.lastPathComponent == namespace,
              ProjectService.derivedDataPath(for: project, root: root).path == directory.path
        else { throw CocoaError(.fileWriteInvalidFileName) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        guard isDirectory(root) else { throw CocoaError(.fileWriteNoPermission) }
        if owner(of: directory) == project.path { return }
        guard !fm.fileExists(atPath: directory.path) else { throw CocoaError(.fileWriteFileExists) }
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data(project.path.utf8).write(to: directory.appendingPathComponent(marker), options: .withoutOverwriting)
    }

    @concurrent
    static func clear(in root: URL) async throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return }
        guard root.lastPathComponent == namespace, isDirectory(root) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        for child in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            try Task.checkCancellation()
            guard owner(of: child) != nil else { continue }
            try fm.removeItem(at: child)
        }
    }
}
