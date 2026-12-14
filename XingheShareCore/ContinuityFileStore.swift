import Foundation
import UniformTypeIdentifiers

struct ContinuityStoredFile: Sendable {
    let filename: String
    let mime: String
    let size: Int
}

/// Small-file staging for direct LAN retrieval.
///
/// Files live under `<App Group>/Continuity/files/<record-id>/<filename>`, and
/// the LAN endpoint accepts only a UUID id, never an arbitrary path. Files
/// larger than 8 MB stay outside this store; callers send metadata only and
/// point the user to FileBridge.
enum ContinuityFileStore {
    static let maxInlineBytes = 8 * 1024 * 1024

    static func sanitizedFilename(
        _ raw: String,
        fallbackExtension: String?
    ) -> String {
        var name = (raw as NSString).lastPathComponent
        name = name
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "\0", with: "_")
        if name.isEmpty || name == "." || name == ".." {
            name = "shared-file"
        }
        if (name as NSString).pathExtension.isEmpty,
           let fallbackExtension,
           !fallbackExtension.isEmpty {
            name += ".\(fallbackExtension)"
        }
        return String(name.prefix(120))
    }

    static func mime(for filename: String) -> String {
        let ext = (filename as NSString).pathExtension
        if !ext.isEmpty,
           let type = UTType(filenameExtension: ext),
           let mime = type.preferredMIMEType {
            return mime
        }
        return "application/octet-stream"
    }

    static func store(
        data: Data,
        id: String,
        filename: String
    ) -> ContinuityStoredFile? {
        guard ContinuityShared.hasAppGroup,
              data.count <= maxInlineBytes,
              let directory = directory(for: id, create: true) else {
            return nil
        }
        let name = sanitizedFilename(filename, fallbackExtension: nil)
        let destination = directory.appendingPathComponent(name)
        do {
            try data.write(to: destination, options: .atomic)
        } catch {
            return nil
        }
        return ContinuityStoredFile(
            filename: name,
            mime: mime(for: name),
            size: data.count
        )
    }

    static func store(
        fileAt source: URL,
        id: String,
        filename: String
    ) -> ContinuityStoredFile? {
        let access = source.startAccessingSecurityScopedResource()
        defer {
            if access {
                source.stopAccessingSecurityScopedResource()
            }
        }
        guard ContinuityShared.hasAppGroup,
              let values = try? source.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize,
              size > 0,
              size <= maxInlineBytes,
              let directory = directory(for: id, create: true) else {
            return nil
        }
        let name = sanitizedFilename(
            filename,
            fallbackExtension: source.pathExtension
        )
        let destination = directory.appendingPathComponent(name)
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.copyItem(at: source, to: destination)
        } catch {
            return nil
        }
        return ContinuityStoredFile(
            filename: name,
            mime: mime(for: name),
            size: size
        )
    }

    /// Returns the first regular file under the validated record-id directory.
    static func fileURL(id: String) -> URL? {
        guard let directory = directory(for: id, create: false),
              let items = try? FileManager.default.contentsOfDirectory(
                  at: directory,
                  includingPropertiesForKeys: [.isRegularFileKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return nil
        }
        return items.first { item in
            guard let values = try? item.resourceValues(
                forKeys: [.isRegularFileKey]
            ) else {
                return false
            }
            return values.isRegularFile == true
        }
    }

    static func remove(id: String) {
        guard let directory = directory(for: id, create: false) else {
            return
        }
        try? FileManager.default.removeItem(at: directory)
    }

    private static func directory(
        for id: String,
        create: Bool
    ) -> URL? {
        guard UUID(uuidString: id) != nil,
              let root = ContinuityShared.storageDirectory() else {
            return nil
        }
        let normalizedID = id.lowercased()
        let directory = root
            .appendingPathComponent("files", isDirectory: true)
            .appendingPathComponent(normalizedID, isDirectory: true)
        if create {
            try? FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        } else {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(
                atPath: directory.path,
                isDirectory: &isDirectory
            ), isDirectory.boolValue else {
                return nil
            }
        }
        return directory
    }
}
