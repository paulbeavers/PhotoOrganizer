import Foundation

/// The data folder's layout:
///
/// ```
/// <data folder>/
///   Metadata/            Settings.json, Collections/, Imports/, Keywords.txt
///   2025/ 2026/ …        the photos, one folder per year (see `ImportLayout`)
/// ```
///
/// Everything the app writes about the photos is in `Metadata/`, apart from the year folders, so a sync
/// app can sync `Metadata/` to every Mac and only some years (for example, recent years on a laptop).
public enum DataFolderLayout {
    public static let metadataFolderName = "Metadata"
    /// What `Metadata/` holds (ImportHistory.json only in data folders from older versions).
    public static let metadataItems = ["Settings.json", "Collections", "Imports", "Keywords.txt", "ImportHistory.json"]

    public static func metadata(in dataFolder: URL) -> URL {
        dataFolder.appendingPathComponent(metadataFolderName, isDirectory: true)
    }

    /// Whether `folder` is a data folder's `Metadata` folder (the sidebar doesn't list it).
    public static func isMetadataFolder(_ folder: URL) -> Bool {
        folder.lastPathComponent == metadataFolderName
            && metadataItems.contains { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
    }

    /// Data folders from before `Metadata/` kept these items at the top: move them in (renames
    /// within the folder; nothing they store changes). An item already in `Metadata/` is left alone.
    /// Returns the items moved.
    @discardableResult
    public static func moveMetadataIntoPlace(in dataFolder: URL) -> [String] {
        let fm = FileManager.default
        let metadata = metadata(in: dataFolder)
        var moved: [String] = []
        for name in metadataItems {
            let old = dataFolder.appendingPathComponent(name), new = metadata.appendingPathComponent(name)
            guard fm.fileExists(atPath: old.path), !fm.fileExists(atPath: new.path) else { continue }
            do {
                try fm.createDirectory(at: metadata, withIntermediateDirectories: true)
                try fm.moveItem(at: old, to: new)
                moved.append(name)
            } catch {
                continue
            }
        }
        return moved
    }
}
