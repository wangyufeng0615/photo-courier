import Foundation

protocol ExportWorkspaceProviding: Sendable {
    func currentSessionDirectory() throws -> URL
    func beginSession() throws
    func endSession()
    func consume(_ url: URL)
}

enum EphemeralExportError: LocalizedError, Equatable {
    case sessionNotActive
    case staleCleanupFailed
    case sessionCreationFailed

    var errorDescription: String? {
        switch self {
        case .sessionNotActive: "The foreground export session is not active."
        case .staleCleanupFailed: "Photo Courier could not remove stale temporary exports."
        case .sessionCreationFailed: "Photo Courier could not create a protected temporary workspace."
        }
    }
}

final class EphemeralExportManager: ExportWorkspaceProviding, @unchecked Sendable {
    static let shared = EphemeralExportManager()

    private let lock = NSLock()
    private let fileManager: FileManager
    private let rootDirectory: URL
    private var sessionDirectory: URL?

    init(fileManager: FileManager = .default, rootDirectory: URL? = nil) {
        self.fileManager = fileManager
        self.rootDirectory = rootDirectory ?? fileManager.temporaryDirectory
            .appendingPathComponent("PhotoCourierExports", isDirectory: true)
    }

    func beginSession() throws {
        lock.lock()
        defer { lock.unlock() }
        if sessionDirectory != nil { return }

        do {
            if fileManager.fileExists(atPath: rootDirectory.path) {
                try fileManager.removeItem(at: rootDirectory)
            }
            try fileManager.createDirectory(
                at: rootDirectory,
                withIntermediateDirectories: true,
                attributes: protectionAttributes
            )
        } catch {
            throw EphemeralExportError.staleCleanupFailed
        }

        let directory = rootDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: false,
                attributes: protectionAttributes
            )
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutableDirectory = directory
            try mutableDirectory.setResourceValues(values)
            sessionDirectory = directory
        } catch {
            try? fileManager.removeItem(at: rootDirectory)
            throw EphemeralExportError.sessionCreationFailed
        }
    }

    func currentSessionDirectory() throws -> URL {
        lock.lock()
        defer { lock.unlock() }
        guard let directory = sessionDirectory,
              fileManager.fileExists(atPath: directory.path)
        else {
            throw EphemeralExportError.sessionNotActive
        }
        return directory
    }

    func endSession() {
        lock.lock()
        let directory = sessionDirectory
        sessionDirectory = nil
        lock.unlock()

        if let directory {
            try? fileManager.removeItem(at: directory)
        } else if fileManager.fileExists(atPath: rootDirectory.path) {
            // A previous process may have terminated before it could clear its
            // session. Purge that stale workspace even when Photos access has
            // since been revoked and a new session cannot begin.
            try? fileManager.removeItem(at: rootDirectory)
        }
        try? removeRootIfEmpty()
    }

    func consume(_ url: URL) {
        lock.lock()
        let activeSession = sessionDirectory?.standardizedFileURL
        lock.unlock()
        guard let activeSession, isManagedURL(url, inside: activeSession) else { return }
        try? fileManager.removeItem(at: url)
        removeEmptyAncestors(
            startingAt: url.deletingLastPathComponent(),
            stoppingAt: activeSession
        )
    }

    private func isManagedURL(_ url: URL, inside session: URL) -> Bool {
        let sessionPath = session.standardizedFileURL.path + "/"
        return url.standardizedFileURL.path.hasPrefix(sessionPath)
    }

    private func removeEmptyAncestors(startingAt directory: URL, stoppingAt session: URL) {
        guard isManagedURL(directory, inside: session) else { return }
        var current = directory
        while current.standardizedFileURL.path != session.standardizedFileURL.path {
            guard let contents = try? fileManager.contentsOfDirectory(atPath: current.path), contents.isEmpty else { break }
            try? fileManager.removeItem(at: current)
            current.deleteLastPathComponent()
        }
    }

    private func removeRootIfEmpty() throws {
        guard fileManager.fileExists(atPath: rootDirectory.path),
              let contents = try? fileManager.contentsOfDirectory(atPath: rootDirectory.path),
              contents.isEmpty
        else { return }
        try fileManager.removeItem(at: rootDirectory)
    }

    private var protectionAttributes: [FileAttributeKey: Any]? {
#if os(iOS)
        [.protectionKey: FileProtectionType.complete]
#else
        nil
#endif
    }
}
