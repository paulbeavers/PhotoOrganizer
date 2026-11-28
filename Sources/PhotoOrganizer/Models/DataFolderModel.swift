import AppKit
import Observation
import PhotoOrganizerCore
import UniformTypeIdentifiers

/// The data folder: a plain folder of files holding what the app creates beyond per-photo sidecars.
/// It is not a database or catalog. Every file is readable on its own and can be copied, synced or
/// edited by hand.
///
/// ```
/// Photo Organizer/
///   Settings/Settings.json             sidebar folders, external editors, preferences (all projects)
///   <Project>/Metadata/Project.json    one folder per project (see `DataFolderLayout`):
///   <Project>/Metadata/Collections/    manual and smart collections
///   <Project>/Metadata/Imports/        one file per import
///   <Project>/Metadata/Keywords.txt    keyword list (Lightroom / Bridge tab-indented format)
///   <Project>/2026/Nov/2026-11-19/…    the photos
/// ```
/// One project is open at a time; collections, imports and keywords are the open project's.
/// Point it at a synced folder (iCloud Drive, Dropbox, a NAS) to share everything between Macs.
/// Only the data folder's own location, the open project, sandbox access grants, view state and
/// caches stay local.
@MainActor
@Observable
final class DataFolderModel {
    private enum Keys {
        static let bookmark = "dataFolderBookmark"
        static let legacyBookmark = "libraryFolderBookmark"  // v0.2
        static let project = "openProject"
    }

    private(set) var url: URL
    /// The open project (a folder in the data folder), and every project there.
    private(set) var project = DataFolderLayout.defaultProjectName
    private(set) var projects: [String] = []
    /// The open project's size on disk (nil while it's being measured), for the window subtitle.
    private(set) var projectSize: Int64?
    @ObservationIgnored private var sizeTask: Task<Void, Never>?
    /// Called after another project is opened (the browser shows it).
    @ObservationIgnored var onProjectChanged: (() -> Void)?
    private(set) var collections: [PhotoCollection] = [] {
        didSet { refreshPhotoCounts() }
    }
    /// How many photos each manual collection shows (existing files, stacks once), for the sidebar.
    private(set) var photoCounts: [UUID: Int] = [:]
    private(set) var keywords = KeywordList()
    private(set) var settings = SharedSettings()
    /// Every import, newest first (one file each in `Imports/`).
    private(set) var importSessions: [ImportSession] = []
    /// While the data folder is being moved to a new location.
    private(set) var moveProgress: DataFolderMove.Progress?
    @ObservationIgnored private var moveCancel: CancelFlag?
    /// Called after a move with the old and new location (the browser reopens what it showed).
    @ObservationIgnored var onMoved: ((URL, URL) -> Void)?
    var errorMessage: String?
    @ObservationIgnored private var hasLoadedSettings = false

    init() {
        let defaults = UserDefaults.standard
        let stored = defaults.data(forKey: Keys.bookmark) ?? defaults.data(forKey: Keys.legacyBookmark)
        if let stored, let resolved = FolderAccess.resolve(stored) {
            url = resolved.url
            defaults.set(resolved.refreshed ?? stored, forKey: Keys.bookmark)
        } else {
            url = Self.defaultURL
            Self.migrateLegacyDefaultFolder()
        }
        defaults.removeObject(forKey: Keys.legacyBookmark)
        project = defaults.string(forKey: Keys.project) ?? DataFolderLayout.defaultProjectName
        reload()
    }

    static var defaultURL: URL {
        PortablePath.homeDirectory.appendingPathComponent("Pictures/Photo Organizer", isDirectory: true)
    }

    /// v0.2 used "~/Pictures/Photo Organizer Library". Rename it if it exists and the new one doesn't.
    private static func migrateLegacyDefaultFolder() {
        let legacy = PortablePath.homeDirectory.appendingPathComponent("Pictures/Photo Organizer Library", isDirectory: true)
        let fm = FileManager.default
        guard fm.fileExists(atPath: legacy.path), !fm.fileExists(atPath: defaultURL.path) else { return }
        try? fm.moveItem(at: legacy, to: defaultURL)
    }

    /// The open project's folder: its year folders and `Metadata` (see `DataFolderLayout`).
    var projectURL: URL { projectURL(project) }
    func projectURL(_ name: String) -> URL { url.appendingPathComponent(name, isDirectory: true) }
    /// The open project's collections, keywords and import records.
    var metadataURL: URL { DataFolderLayout.metadata(in: projectURL) }
    var collectionsFolder: URL { metadataURL.appendingPathComponent("Collections", isDirectory: true) }
    /// Where imports go: `YYYY/Mon/yyyy-MM-dd/Imported/` in the open project (see `ImportLayout`,
    /// `CullFolders`).
    var imagesURL: URL { projectURL }
    var keywordsFile: URL { metadataURL.appendingPathComponent("Keywords.txt") }
    var settingsFile: URL { settingsStore.fileURL }
    private var store: CollectionStore { CollectionStore(folder: collectionsFolder) }
    private var settingsStore: SharedSettingsStore { SharedSettingsStore(folder: DataFolderLayout.settingsFolder(in: url)) }

    /// Re-reads everything from disk. Called at launch, when the data folder changes, and whenever
    /// the app becomes active (to pick up changes synced from another Mac).
    func reload() {
        DataFolderLayout.upgrade(url)   // data folders from before projects
        loadProjects()
        loadSettings()
        let loadedCollections = store.loadAll()
        if loadedCollections != collections { collections = loadedCollections } else { refreshPhotoCounts() }
        let text = (try? String(contentsOf: keywordsFile, encoding: .utf8)) ?? ""
        let loadedKeywords = KeywordList(text: text)
        if loadedKeywords != keywords { keywords = loadedKeywords }
        loadImportSessions()
        refreshProjectSize()
    }

    /// Measures the open project in the background. Called on reload (launch, switching projects,
    /// returning to the app) and after imports and file operations.
    func refreshProjectSize() {
        let folder = projectURL, name = project
        sizeTask?.cancel()
        sizeTask = Task {
            let size = await Task.detached(priority: .utility) {
                DataFolderLayout.size(of: folder, isCancelled: { Task.isCancelled })
            }.value
            guard !Task.isCancelled, name == project else { return }
            if size != projectSize { projectSize = size }
        }
    }

    // MARK: - Projects

    /// Finds the projects; makes `Main` in an empty data folder. If the open project is gone (e.g.
    /// deleted on another Mac), opens another.
    private func loadProjects() {
        var found = DataFolderLayout.projects(in: url)
        if found.isEmpty, (try? DataFolderLayout.createProject(named: DataFolderLayout.defaultProjectName, in: url)) != nil {
            found = [DataFolderLayout.defaultProjectName]
        }
        if found != projects { projects = found }
        if !found.contains(project), let other = found.first(where: { $0 == DataFolderLayout.defaultProjectName }) ?? found.first {
            setProject(other)
            onProjectChanged?()
        }
    }

    private func setProject(_ name: String) {
        project = name
        UserDefaults.standard.set(name, forKey: Keys.project)
        projectSize = nil
        collections = []
        keywords = KeywordList()
        importSessions = []
    }

    /// Opens another project: its folders, collections, imports and keywords.
    func openProject(_ name: String) {
        guard name != project, projects.contains(name), moveProgress == nil else { return }
        setProject(name)
        reload()
        onProjectChanged?()
    }

    /// Makes a new, empty project and opens it.
    func createProject(named name: String) {
        do {
            let created = try DataFolderLayout.createProject(named: name, in: url)
            projects = DataFolderLayout.projects(in: url)
            openProject(created)
        } catch {
            errorMessage = "Couldn't create the project: \(error.localizedDescription)"
        }
    }

    /// Asks, then moves a project's folder (its photos, collections, imports and keywords) to the
    /// Trash. The last project can't be deleted.
    func deleteProjectInteractively(_ name: String) {
        guard projects.count > 1, projects.contains(name), moveProgress == nil else { return }
        let folder = projectURL(name)
        let photoCount = (try? FolderScanner.photos(in: folder, recursive: true).count) ?? 0
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete the project “\(name)”?"
        alert.informativeText = """
            Its folder, with \(photoCount == 1 ? "1 photo" : "\(photoCount) photos") and all its \
            collections, imports and keywords, is moved to the Trash. Other Macs that sync this \
            project will lose it too.
            """
        let delete = alert.addButton(withTitle: "Move to Trash")
        delete.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            try FileManager.default.trashItem(at: folder, resultingItemURL: nil)
        } catch {
            errorMessage = "Couldn't move the project to the Trash: \(error.localizedDescription)"
            return
        }
        projects = DataFolderLayout.projects(in: url)
        if name == project, let other = projects.first {
            setProject(other)
            reload()
            onProjectChanged?()
        }
    }

    // MARK: - Imports

    private var importLog: ImportLog { ImportLog(project: projectURL) }

    /// Every shot imported into any project on this Mac (the import window greys them out).
    func importedShotsInAllProjects() -> Set<String> {
        projects.reduce(into: Set<String>()) { $0.formUnion(ImportHistory(project: projectURL($1)).importedShots()) }
    }

    private func loadImportSessions() {
        let log = importLog
        let history = ImportHistory(project: projectURL)
        // Imports made before the log existed: rebuild them once from ImportHistory.json.
        if !FileManager.default.fileExists(atPath: log.folder.path) {
            let legacy = history.loadLegacy()
            if !legacy.isEmpty {
                for session in ImportLog.reconstruct(history: legacy) { try? log.save(session) }
            }
        }
        // Then hand the old shared history to the import files (once; see `ImportHistory`).
        history.moveIntoImportLog()
        let loaded = log.loadAll()
        if loaded != importSessions { importSessions = loaded }
    }

    func importSession(_ id: UUID) -> ImportSession? {
        importSessions.first { $0.id == id }
    }

    func saveImportSession(_ session: ImportSession) {
        do {
            try importLog.save(session)
            loadImportSessions()
        } catch {
            errorMessage = "Couldn't record the import: \(error.localizedDescription)"
        }
    }

    /// Removes an import from the list (the photos themselves stay).
    func removeImportSession(_ session: ImportSession) {
        try? importLog.delete(session)
        loadImportSessions()
    }

    // MARK: - Settings.json

    /// Applies the Light / Dark / System choice to every window (including Settings).
    func applyAppearance() {
        let appearance: NSAppearance? = switch settings.appearance {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
        if NSApplication.shared.appearance != appearance { NSApplication.shared.appearance = appearance }
    }

    /// Changes settings and saves `Settings.json` immediately.
    func updateSettings(_ change: (inout SharedSettings) -> Void) {
        var updated = settings
        change(&updated)
        guard updated != settings else { return }
        settings = updated
        do {
            try settingsStore.save(updated)
        } catch {
            errorMessage = "Couldn't save Settings.json: \(error.localizedDescription)"
        }
    }

    private func loadSettings() {
        let store = settingsStore
        if let loaded = store.load() {
            if loaded != settings { settings = loaded }
            hasLoadedSettings = true
            return
        }
        if store.exists {
            // Don't overwrite a file we can't parse (e.g. a sync conflict); keep what we have.
            errorMessage = "Settings.json in the data folder couldn't be read, so it was left unchanged. Fix or delete it to save settings again."
            if !hasLoadedSettings { settings = Self.legacyLocalSettings() }
            hasLoadedSettings = true
            return
        }
        // No settings file in this folder yet: on first launch, move this Mac's old local settings
        // into it; when switching to an empty folder, carry the current settings over.
        if !hasLoadedSettings { settings = Self.legacyLocalSettings() }
        hasLoadedSettings = true
        do {
            try store.save(settings)
            Self.removeLegacyLocalSettings()
        } catch {
            errorMessage = "Couldn't create Settings.json: \(error.localizedDescription)"
        }
    }

    private enum LegacyKeys {
        static let rootBookmarks = "rootFolderBookmarks"
        static let rootPaths = "rootFolders"
        static let editors = "externalEditors"
        static let defaultEditor = "defaultEditorID"
        static let autoAdvance = "autoAdvance"
        static let includeSubfolders = "includeSubfolders"
        static let renameTemplate = "renameTemplate"
        static let all = [rootBookmarks, rootPaths, editors, defaultEditor, autoAdvance, includeSubfolders, renameTemplate]
    }

    /// Settings as earlier versions stored them in this Mac's user defaults (or first-run defaults).
    private static func legacyLocalSettings() -> SharedSettings {
        let defaults = UserDefaults.standard
        var settings = SharedSettings()

        var roots: [URL] = []
        if let bookmarks = defaults.array(forKey: LegacyKeys.rootBookmarks) as? [Data] {
            for bookmark in bookmarks {
                guard let resolved = FolderAccess.resolve(bookmark) else { continue }
                roots.append(resolved.url)
                FolderAccess.storeGrant(resolved.refreshed ?? bookmark, for: resolved.url)
            }
        } else if let paths = defaults.stringArray(forKey: LegacyKeys.rootPaths) {
            roots = paths.map { URL(fileURLWithPath: $0, isDirectory: true) }
        }
        if roots.isEmpty {
            roots = [PortablePath.homeDirectory.appendingPathComponent("Pictures", isDirectory: true)]
        }
        settings.sidebarFolders = roots.map(PortablePath.string)

        if let data = defaults.data(forKey: LegacyKeys.editors),
           let editors = try? JSONDecoder().decode([ExternalEditor].self, from: data) {
            settings.editors = editors.map { editor in
                var editor = editor
                if editor.bundleIdentifier == nil { editor.bundleIdentifier = Bundle(url: editor.appURL)?.bundleIdentifier }
                return editor
            }
            settings.defaultEditorID = defaults.string(forKey: LegacyKeys.defaultEditor).flatMap(UUID.init(uuidString:))
        } else {
            settings.editors = EditorSettings.discoverEditors()
            settings.defaultEditorID = settings.editors.first { $0.fileExtensions.isEmpty }?.id
        }
        if let autoAdvance = defaults.object(forKey: LegacyKeys.autoAdvance) as? Bool { settings.autoAdvance = autoAdvance }
        settings.includeSubfolders = defaults.bool(forKey: LegacyKeys.includeSubfolders)
        if let template = defaults.string(forKey: LegacyKeys.renameTemplate) { settings.renameTemplate = template }
        return settings
    }

    private static func removeLegacyLocalSettings() {
        for key in LegacyKeys.all { UserDefaults.standard.removeObject(forKey: key) }
    }

    func chooseFolderInteractively() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = url.deletingLastPathComponent()
        panel.prompt = "Use This Folder"
        panel.message = "Choose where to keep settings, collections and the keyword list. If the folder already has them (e.g. synced from another Mac), they are used as they are; otherwise your current settings are copied there."
        guard panel.runModal() == .OK, let chosen = panel.url else { return }
        let bookmark = FolderAccess.grant(chosen)
        // Already a data folder (e.g. synced from another Mac): use it as it is.
        if DataFolderMove.isDataFolder(chosen) {
            switchTo(chosen, bookmark: bookmark)
            return
        }
        let alert = NSAlert()
        do {
            try DataFolderMove.validate(from: url, to: chosen)
            alert.messageText = "Move your data folder here?"
            alert.informativeText = """
                Move Everything Here moves all your projects (photos, collections, imports and \
                keywords) and settings from \(PortablePath.string(url)) to \(PortablePath.string(chosen)), \
                and updates the paths stored in them. On the same disk this takes a moment; on \
                another disk every file is copied and checked, and the originals are removed only \
                after everything has been copied.

                Start Fresh Here makes it a new, empty data folder with your current settings. Your \
                photos and collections stay where they are.
                """
            alert.addButton(withTitle: "Move Everything Here")
            alert.addButton(withTitle: "Start Fresh Here")
            alert.addButton(withTitle: "Cancel")
            switch alert.runModal() {
            case .alertFirstButtonReturn: moveDataFolder(to: chosen, bookmark: bookmark)
            case .alertSecondButtonReturn: switchTo(chosen, bookmark: bookmark)
            default: break
            }
        } catch DataFolderMove.MoveError.notEmpty {
            alert.messageText = "This folder isn't empty"
            alert.informativeText = """
                To move your data folder, choose an empty folder (New Folder in the window makes one).

                Or start fresh here: a new data folder with your current settings, while your photos \
                and collections stay where they are.
                """
            alert.addButton(withTitle: "Start Fresh Here")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn { switchTo(chosen, bookmark: bookmark) }
        } catch {
            alert.messageText = "Can't use this folder"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    private func switchTo(_ folder: URL, bookmark: Data?) {
        if let bookmark { UserDefaults.standard.set(bookmark, forKey: Keys.bookmark) }
        url = folder
        let previous = project
        reload()
        if project != previous { onProjectChanged?() }
    }

    /// Moves everything to `new` in the background (see `DataFolderMove`), then uses it.
    private func moveDataFolder(to new: URL, bookmark: Data?) {
        let old = url
        let flag = CancelFlag()
        moveCancel = flag
        moveProgress = DataFolderMove.Progress()
        Task {
            let failure: Error? = await Task.detached(priority: .userInitiated) {
                do {
                    try DataFolderMove.run(from: old, to: new, progress: { progress in
                        Task { @MainActor in if self.moveProgress != nil { self.moveProgress = progress } }
                    }, isCancelled: { flag.isSet })
                    return nil
                } catch {
                    return error
                }
            }.value
            moveProgress = nil
            moveCancel = nil
            if let failure {
                let alert = NSAlert()
                alert.messageText = failure as? DataFolderMove.MoveError == .cancelled
                    ? "Move cancelled" : "Couldn't move the data folder"
                alert.informativeText = failure as? DataFolderMove.MoveError == .cancelled
                    ? "Nothing was changed: the data folder is still at \(PortablePath.string(old))."
                    : "\(failure.localizedDescription)\n\nThe data folder is still at \(PortablePath.string(old)); anything already copied to the new location was removed."
                alert.runModal()
                return
            }
            switchTo(new, bookmark: bookmark)
            // This Mac's access to the sidebar folders that moved along (e.g. images).
            for folder in settings.sidebarFolderURLs where folder.path.hasPrefix(new.path + "/") {
                FolderAccess.rememberGrant(for: folder)
            }
            onMoved?(old, new)
        }
    }

    func cancelMove() {
        moveCancel?.set()
    }

    func revealInFinder() {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: - Collections

    /// Recounts after collections change, files move, or on reload (files may have been deleted
    /// outside the app).
    func refreshPhotoCounts() {
        let stacked = settings.stackSameName
        let counts = Dictionary(uniqueKeysWithValues: collections.filter { $0.kind == .manual }
            .map { ($0.id, $0.photoCount(stacked: stacked)) })
        if counts != photoCounts { photoCounts = counts }
    }

    func collection(_ id: UUID) -> PhotoCollection? {
        collections.first { $0.id == id }
    }

    @discardableResult
    func save(_ collection: PhotoCollection) -> Bool {
        do {
            try store.save(collection)
            if let index = collections.firstIndex(where: { $0.id == collection.id }) {
                collections[index] = collection
            } else {
                collections.append(collection)
            }
            collections.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            return true
        } catch {
            errorMessage = "Couldn't save collection “\(collection.name)”: \(error.localizedDescription)"
            return false
        }
    }

    func delete(_ collection: PhotoCollection) {
        do {
            try store.delete(collection)
            collections.removeAll { $0.id == collection.id }
        } catch {
            errorMessage = "Couldn't delete collection “\(collection.name)”: \(error.localizedDescription)"
        }
    }

    func add(_ urls: [URL], to id: UUID) {
        guard var collection = collection(id) else { return }
        collection.add(urls)
        save(collection)
    }

    func remove(_ urls: [URL], from id: UUID) {
        guard var collection = collection(id) else { return }
        collection.remove(urls)
        save(collection)
    }

    /// Keeps manual collections and the import list pointing at photos the app moved or renamed.
    func relocate(_ moves: [URL: URL]) {
        guard !moves.isEmpty else { return }
        for var collection in collections where collection.kind == .manual {
            if collection.relocate(moves) { save(collection) }
        }
        var sessionsChanged = false
        for var session in importSessions where session.relocate(moves) {
            do { try importLog.save(session); sessionsChanged = true }
            catch { errorMessage = "Couldn't update the import list: \(error.localizedDescription)" }
        }
        if sessionsChanged { loadImportSessions() }
    }

    // MARK: - Keywords

    func addKeyword(_ path: String) {
        let normalized = Keyword.normalize(path)
        guard !normalized.isEmpty else { return }
        keywords.add(normalized)
        saveKeywords()
    }

    func addKeywords(_ paths: [String]) {
        for path in paths { keywords.add(path) }
        saveKeywords()
    }

    func removeKeyword(_ path: String) {
        keywords.remove(path)
        saveKeywords()
    }

    func importKeywordsInteractively() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText, .text]
        panel.prompt = "Import"
        panel.message = "Choose a keyword list exported from Lightroom or Bridge (tab-indented text)."
        guard panel.runModal() == .OK, let file = panel.url,
              let text = try? String(contentsOf: file, encoding: .utf8) else { return }
        addKeywords(KeywordList(text: text).paths)
    }

    func exportKeywordsInteractively() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Keywords.txt"
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let file = panel.url else { return }
        do {
            try keywords.text.write(to: file, atomically: true, encoding: .utf8)
        } catch {
            errorMessage = "Couldn't export keywords: \(error.localizedDescription)"
        }
    }

    private func saveKeywords() {
        do {
            try FileManager.default.createDirectory(at: metadataURL, withIntermediateDirectories: true)
            try keywords.text.write(to: keywordsFile, atomically: true, encoding: .utf8)
        } catch {
            errorMessage = "Couldn't save the keyword list: \(error.localizedDescription)"
        }
    }
}
