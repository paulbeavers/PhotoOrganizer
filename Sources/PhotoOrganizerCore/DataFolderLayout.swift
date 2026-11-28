import Foundation

/// The data folder's layout:
///
/// ```
/// <data folder>/
///   Settings/Settings.json   shared by every project: sidebar folders, editors, appearance, import options
///   Main/                one folder per project; sync `Settings` and whole projects
///     Metadata/          Project.json, Collections/, Imports/, Keywords.txt
///     2025/ 2026/ …      the photos, one folder per year (see `ImportLayout`)
///   Birds/
///     Metadata/
///     2026/ …
/// ```
///
/// A project is self-contained (its photos, collections, imports and keyword list), so a sync app
/// can sync `Settings` and some projects to a laptop, and all of them to a desktop. One project is
/// open at a time.
public enum DataFolderLayout {
    public static let metadataFolderName = "Metadata"
    /// The folder holding the settings shared by every project (a folder, not a loose file, so
    /// sync apps that choose folders can sync it without every project).
    public static let settingsFolderName = "Settings"
    /// What a project's `Metadata/` holds (ImportHistory.json only in projects from older versions).
    public static let metadataItems = [ProjectInfo.fileName, "Collections", "Imports", "Keywords.txt", "ImportHistory.json"]
    /// The project an older data folder's photos and metadata are moved into.
    public static let defaultProjectName = "Main"

    public enum ProjectError: Error, LocalizedError, Equatable {
        case invalidName, exists

        public var errorDescription: String? {
            switch self {
            case .invalidName: "That name can't be used for a project. Use letters and numbers (not a year, “Metadata” or “Settings”)."
            case .exists: "There is already a project with that name."
            }
        }
    }

    /// Where `Settings.json` lives in the data folder.
    public static func settingsFolder(in dataFolder: URL) -> URL {
        dataFolder.appendingPathComponent(settingsFolderName, isDirectory: true)
    }

    public static func metadata(in project: URL) -> URL {
        project.appendingPathComponent(metadataFolderName, isDirectory: true)
    }

    /// Whether `folder` is a project's `Metadata` folder (the sidebar doesn't list it).
    public static func isMetadataFolder(_ folder: URL) -> Bool {
        folder.lastPathComponent == metadataFolderName
            && (metadataItems + ["Settings.json"]).contains { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
    }

    /// Whether `folder` is a project: it has a `Metadata` folder or year folders.
    public static func isProject(_ folder: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return (FileManager.default.fileExists(atPath: metadata(in: folder).path, isDirectory: &isDirectory) && isDirectory.boolValue)
            || !ImportLayout.yearFolders(in: folder).isEmpty
    }

    /// The projects in the data folder, by name.
    public static func projects(in dataFolder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(at: dataFolder, includingPropertiesForKeys: [.isDirectoryKey],
                                                       options: [.skipsHiddenFiles])) ?? [])
            .filter { isValidProjectName($0.lastPathComponent) && isProject($0) }
            .map(\.lastPathComponent)
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// A name that can't be mistaken for part of an older layout (a year folder, `Metadata`, `images`).
    static func isValidProjectName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !name.contains(":")
            && !ImportLayout.isYearFolder(name) && lower != metadataFolderName.lowercased() && lower != "images"
            && lower != settingsFolderName.lowercased()
            && !metadataItems.contains { $0.lowercased() == lower } && lower != "settings.json"
    }

    /// Makes an empty project (spaces in the name become "_"). Returns its folder name.
    @discardableResult
    public static func createProject(named rawName: String, in dataFolder: URL) throws -> String {
        let name = ImportLayout.noSpaces(rawName.trimmingCharacters(in: .whitespacesAndNewlines))
        guard isValidProjectName(name) else { throw ProjectError.invalidName }
        let folder = dataFolder.appendingPathComponent(name, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: folder.path) else { throw ProjectError.exists }
        try ProjectInfo().save(in: folder)
        return name
    }

    /// The total size of the files in `folder` (everything in it, sidecars and metadata included):
    /// roughly what syncing it moves. Checks `isCancelled` as it goes.
    public static func size(of folder: URL, isCancelled: () -> Bool = { false }) -> Int64 {
        let keys: [URLResourceKey] = [.fileSizeKey, .isRegularFileKey]
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else { return 0 }
        var total: Int64 = 0
        while let url = enumerator.nextObject() as? URL {
            if isCancelled() { break }
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }

    // MARK: - Older layouts

    /// Brings a data folder from an older version up to date: `Settings.json` (at the top or in
    /// `Metadata/`) moves into `Settings/`; photos and metadata kept directly in the data folder
    /// (year folders, an `images` folder, `Metadata/`, or `Collections`/`Imports`/`Keywords.txt`/
    /// `ImportHistory.json` at the top) move into the project `Main`. The paths stored in the
    /// metadata and settings follow. Items whose new place is taken are left where they are.
    /// Returns the moves (old → new).
    @discardableResult
    public static func upgrade(_ dataFolder: URL) -> [URL: URL] {
        let fm = FileManager.default
        func exists(_ url: URL) -> Bool { fm.fileExists(atPath: url.path) }
        var moves: [URL: URL] = [:]
        func move(_ from: URL, to: URL) {
            guard exists(from), !exists(to) else { return }
            do {
                try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: from, to: to)
                moves[from] = to
            } catch {}
        }
        let oldMetadata = metadata(in: dataFolder)
        // Settings are shared by every project: into their own folder at the top.
        let settingsFile = settingsFolder(in: dataFolder).appendingPathComponent("Settings.json")
        move(dataFolder.appendingPathComponent("Settings.json"), to: settingsFile)
        move(oldMetadata.appendingPathComponent("Settings.json"), to: settingsFile)

        let topItems = ((try? fm.contentsOfDirectory(at: dataFolder, includingPropertiesForKeys: nil,
                                                     options: [.skipsHiddenFiles])) ?? [])
        // Built from `dataFolder`, not the listing: it may spell the path differently (/var vs /private/var).
        let photoFolders = topItems.map(\.lastPathComponent)
            .filter { ImportLayout.isYearFolder($0) || $0.lowercased() == "images" }
            .map { dataFolder.appendingPathComponent($0, isDirectory: true) }
        let looseMetadata = metadataItems.map { dataFolder.appendingPathComponent($0) }.filter(exists)
        guard exists(oldMetadata) || !photoFolders.isEmpty || !looseMetadata.isEmpty else { return moves }

        let project = dataFolder.appendingPathComponent(defaultProjectName, isDirectory: true)
        let projectMetadata = metadata(in: project)
        for name in metadataItems {
            move(oldMetadata.appendingPathComponent(name), to: projectMetadata.appendingPathComponent(name))
            move(dataFolder.appendingPathComponent(name), to: projectMetadata.appendingPathComponent(name))
        }
        if exists(oldMetadata), DataFolderMove.isEmpty(oldMetadata) { try? fm.removeItem(at: oldMetadata) }
        if ProjectInfo.load(from: project) == nil { try? ProjectInfo().save(in: project) }
        for folder in photoFolders {
            move(folder, to: project.appendingPathComponent(folder.lastPathComponent, isDirectory: true))
        }

        // Stored paths: photos moved into the project; the data folder itself is no longer a sidebar
        // folder (the open project is always shown).
        let photoMoves = photoFolders.compactMap { folder in moves[folder].map { (PortablePath.string(folder), PortablePath.string($0)) } }
        let root = PortablePath.string(dataFolder)
        DataFolderMove.rewriteStoredPaths(in: dataFolder) { path in
            for (old, new) in photoMoves {
                if let rebased = DataFolderMove.rebase(path, from: old, to: new) { return rebased }
            }
            return path
        }
        let settingsStore = SharedSettingsStore(folder: settingsFolder(in: dataFolder))
        if var settings = settingsStore.load() {
            let before = settings.sidebarFolders
            settings.sidebarFolders.removeAll { $0.caseInsensitiveCompare(root) == .orderedSame }
            if settings.sidebarFolders != before { try? settingsStore.save(settings) }
        }
        return moves
    }
}

/// `Metadata/Project.json`: what the project itself records (the folder name is its name). Marks
/// the folder as a project, and is where project-wide settings go.
public struct ProjectInfo: Codable, Equatable, Sendable {
    public static let fileName = "Project.json"

    public var id: UUID
    public var created: Date
    /// Free text, e.g. what the project is for.
    public var description: String

    public init(id: UUID = UUID(), created: Date = Date(), description: String = "") {
        self.id = id
        // Whole seconds, so the value survives an ISO-8601 round trip unchanged.
        self.created = Date(timeIntervalSince1970: created.timeIntervalSince1970.rounded(.down))
        self.description = description
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        created = try c.decodeIfPresent(Date.self, forKey: .created) ?? Date(timeIntervalSince1970: 0)
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
    }

    public static func url(in project: URL) -> URL {
        DataFolderLayout.metadata(in: project).appendingPathComponent(fileName)
    }

    public static func load(from project: URL) -> ProjectInfo? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: url(in: project)) else { return nil }
        return try? decoder.decode(ProjectInfo.self, from: data)
    }

    public func save(in project: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: DataFolderLayout.metadata(in: project), withIntermediateDirectories: true)
        try encoder.encode(self).write(to: Self.url(in: project), options: .atomic)
    }
}
