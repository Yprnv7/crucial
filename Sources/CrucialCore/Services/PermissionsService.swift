import AppKit
import Foundation
import Observation

@Observable
@MainActor
public final class PermissionsService {
    public static let shared = PermissionsService()

    private static let bookmarksKey = "crucial.authorizedFolderBookmarks"

    public var hasFullDiskAccess: Bool = false
    public var userAuthorizedFolders: [URL] = []

    private var activationObserver: NSObjectProtocol?

    private init() {
        restoreAuthorizedFolders()
        checkPermissions()
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.checkPermissions()
            }
        }
    }

    public func checkPermissions() {
        let tccDB = URL.homeDirectory.appending(path: "Library/Application Support/com.apple.TCC/TCC.db")
        if let fileHandle = try? FileHandle(forReadingFrom: tccDB) {
            try? fileHandle.close()
            hasFullDiskAccess = true
        } else {
            hasFullDiskAccess = false
        }
    }

    public func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    public func requestFolderAccess() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Grant Access"
        panel.message = "Select a folder (such as Developer projects or Downloads) for Crucial to inspect."

        guard panel.runModal() == .OK, let selectedURL = panel.url else {
            return nil
        }

        if !userAuthorizedFolders.contains(selectedURL) {
            userAuthorizedFolders.append(selectedURL)
            persistAuthorizedFolders()
        }
        return selectedURL
    }

    public func removeAuthorizedFolder(_ url: URL) {
        userAuthorizedFolders.removeAll { $0 == url }
        persistAuthorizedFolders()
    }

    private func persistAuthorizedFolders() {
        let bookmarks: [Data] = userAuthorizedFolders.compactMap { url in
            try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        }
        UserDefaults.standard.set(bookmarks, forKey: Self.bookmarksKey)
    }

    private func restoreAuthorizedFolders() {
        guard let bookmarks = UserDefaults.standard.array(forKey: Self.bookmarksKey) as? [Data] else { return }
        var restored: [URL] = []
        for data in bookmarks {
            var isStale = false
            if let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &isStale),
               FileManager.default.fileExists(atPath: url.path) {
                if !restored.contains(url) {
                    restored.append(url)
                }
            }
        }
        userAuthorizedFolders = restored
    }
}
