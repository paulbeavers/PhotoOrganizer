# CLAUDE.md

Native macOS photo organizer (Bridge-style) that sits in front of file-based editors such as
Photoshop and NX Studio. SwiftUI app, Swift Package, macOS 15+, Swift 6 language mode.
See README.md for the feature list and the on-disk data formats.

## Commands

```sh
swift build                              # debug build
swift test                               # core unit tests (Swift Testing)
swift run                                # launch unsandboxed debug build
./scripts/build-app.sh                   # "build/Photo Organizer.app": release, sandboxed, signed
./scripts/build-app.sh --no-sandbox      # release without the sandbox
./scripts/package.sh                     # signed + notarized DMG → build/PhotoOrganizer-<date>-<commit>.dmg
./scripts/deploy-web.sh                  # publish web/ + DMG to https://photoorganizer.pbcs.io (needs `aws login`)
```

- Release: `package.sh` re-signs a copy in `build/package` with the Developer ID, hardened runtime
  and `Resources/PhotoOrganizer.entitlements`, notarizes and staples the app and then the DMG
  (notarytool profile `shoji-notary`, shared with ../shoji and ../mactile). Commit before packaging,
  or the build is stamped "(modified)".
- Website: `web/` (end users only, no developer content), published by `deploy-web.sh` to S3
  `photoorganizer-downloads-<account>` behind CloudFront. `deploy-cdn.sh` sets up the
  certificate, distribution and DNS once. Both are copies of ../mactile's. `index.html` keeps the
  `DOWNLOAD-URL` / `DOWNLOAD-SIZE` / `RELEASE-VERSION` placeholders; the deploy script fills them in.
- After any user-visible change, rebuild `build/Photo Organizer.app` (`./scripts/build-app.sh`) and
  relaunch it, because that is the copy the user runs.
- The app icon is drawn in code (`Services/AppIcon.swift`, rendered by `--render-icon`). After
  changing it, re-export `web/assets/photoorganizer-icon.png` (512 px) and `favicon.png` (64 px).

Run `swift test` after any change to `PhotoOrganizerCore`, and `swift build` after any change to the
app. Both should finish with no errors or warnings.

## Architecture

- `Sources/PhotoOrganizerCore/`: UI-free logic, covered by `Tests/PhotoOrganizerCoreTests`. Put
  anything testable here (XMP mapping, file operations, rename templates, collections, keyword
  parsing) rather than in the app target.
- `Sources/PhotoOrganizer/`: the SwiftUI app.
  - `Models/BrowserModel` is the central `@MainActor @Observable` state: browse source (folder or
    collection), photos, tags, selection, filters (`SearchCriteria`), culling, review state, file
    operations, and presentation requests (`namePrompt`, `renameRequest`, `trashRequest`), which
    `ContentView` presents.
  - `Models/DataFolderModel`: the data folder (`Settings/Settings.json`) and the open project (its collections JSON,
    `Keywords.txt`, import log); `openProject`, `createProject`, `deleteProjectInteractively`.
    Owns `settings: SharedSettings`; change it only via `updateSettings { }`, which saves immediately.
  - `Models/EditorSettings`: external editors and launching them.
  - `Services/`: `ThumbnailLoader` (memory + disk cache), `FileSystemWatcher` (FSEvents),
    `FolderAccess` (security-scoped bookmarks).

## Data rules (do not break)

- **Terminology:** never call the data folder a "library" or "catalog", in the UI, code or docs.
  The point of the app is that there is no catalog: just sidecars and a plain data folder.

- **Never modify original image files.** All tag writes go to XMP sidecars via `TagStore.update`,
  which writes only the fields that changed and preserves everything else in the sidecar (Camera Raw
  settings, other apps' fields).
- **One sidecar per photo** (`Sidecar.url(for:)`): RAW → `X.xmp` (Adobe convention); everything
  else → `X.JPG.xmp`. Never make files share tags again (that was a reported bug: labeling the
  JPEG of a pair also labeled the RAW). A non-RAW photo still *reads* a legacy `X.xmp` when no RAW
  shares the name (`Sidecar.legacyURL`). In file operations the shared `X.xmp` goes only with the
  photos that use it (`Group.usesSharedSidecar`); per-file `X.JPG.xmp` is a `CompanionFileType`.
- **Never put spaces in file or folder names the app creates.** `RenamePlan.sanitize` and
  `ImportLayout.noSpaces` turn whitespace into "_" (renames, imports, new folders, collection files).
- **Import** (`PhotoOrganizerCore/Import.swift`, `Models/ImportModel.swift`, `Views/ImportView.swift`):
  destination is always `<open project>/YYYY/Mon/yyyy-MM-dd/Imported/` by capture date (`ImportLayout`).
- **Projects** (`DataFolderLayout`): the data folder holds `Settings/Settings.json` (shared by all
  projects; in a folder, not loose, so sync apps that pick folders can sync it without every project)
  and one folder per project: `<Project>/Metadata/` (`Project.json`, Collections/, Imports/,
  Keywords.txt) next to the project's year folders. A project is self-contained so whole projects
  can be synced selectively. One project is open at a time (toolbar `ProjectMenu`; the open one is
  local view state, `openProject` in defaults); collections, smart-collection scope, imports and
  keywords are the open project's. The open project's folder is always the first sidebar root
  (not stored in `sidebarFolders`, can't be removed); `sidebarFolders` inside the data folder are not
  listed. Build paths with `DataFolderModel.projectURL` / `DataFolderLayout.metadata(in: project)`,
  never directly under the data folder. Older layouts become the project `Main` at load
  (`DataFolderLayout.upgrade`). Project names: no spaces, not a year, `Metadata`, `Settings` or `images`.
  Nothing in the data folder may be a loose file at the top: everything is in a syncable folder.
- **Cull folders** (`PhotoOrganizerCore/CullFolders.swift`): picking / rejecting / unflagging a photo
  in a day's `Imported/`, `Picked/` or `Rejected/` *moves* it (pair together, via `FileOperations.move`,
  so sidecars and editor files travel) to the folder for its new state. Not symlinks: NX Studio
  ignores them. Not hard links: a synced data folder turns them into copies. The sidecar's flag is
  the record; `BrowserModel.updateTags` does the moves (`cullChanges`, `applyMoves`), and
  `DataFolderModel.relocate` keeps collections and the import log pointing at the files. Originals
  are the files in the import log; other same-name photos in `Picked/` are exports, which never
  move, and unpicking confirms before trashing them.
  `ImportPlan` groups same-name files so pairs share a new name; `Importer.run` copies with
  SHA-256 verification (re-read with F_NOCACHE), copies sidecars/editor files, writes import tags,
  then mirrors to the backup folder. Shots already imported are recorded per import
  (`ImportSession.shots`, read via `ImportHistory.importedShots`), never in one shared file, so
  imports on two Macs between syncs can't overwrite each other. The old shared
  `ImportHistory.json` is moved into the import files once (`moveIntoImportLog`); what it can't
  place stays there, read-only.
  Import options live in `SharedSettings.importOptions`. The running import is saved to the import log
  at the start and shown as `.importSession(id)`, filling from `liveImportURLs` as files land.
- **Recommendations** (`PhotoOrganizerCore/Recommendations.swift`, `BrowserModel+Recommendations.swift`):
  suggestions only, never flags or moves. `Recommender.analyze` reads the embedded preview:
  capture time (with sub-seconds), sharpness (Laplacian variance in the EXIF subject area, else the
  mean of the 3 sharpest tiles of a 6×4 grid; saliency picked the sky in landscapes) and a Vision
  feature print. `recommend`: a burst is consecutive shots ≤3 s apart with print distance ≤0.45;
  soft only means < 0.5 × a direct look-alike (distance ≤0.35): never against the whole day or a
  chained cluster (a hazy landscape has far less detail than a close-up; both were tried and
  flagged good landscapes). Blurry on its own (`Recommender.detail`, 3000 px preview): detail at full
  size ÷ half size in the 3 most detailed tiles < 0.30, with texture ≥ 500 (raw sharpness can't
  do it: blurred leaves and gravel stay "detailed"; edge direction didn't separate motion blur
  either). Distant hazy landscapes also score ~0.28: acceptable only because picked photos get no
  suggestion. Own problems (`ShotAnalysis.ownProblem`): closed eyes (eye outline
  height/width < 0.1 on faces ≥6% wide; uncalibrated, no face photos to test on), too dark/bright
  only when *nothing* is bright/dark (99th/1st percentile: a moon on black must pass), Vision
  aesthetics `isUtility` → Accidental, `overallScore` < −0.4 → Weak. A burst keeps open eyes first,
  then sharpness × face quality; closed-eye twins don't make a frame "soft". Bump
  `ShotAnalysis.currentVersion` when the analysis changes (cached ones are redone). Thresholds
  were calibrated on real shoots. Results live in
  `RecommendationStore` (Caches, per Mac, never the data folder). Field `.suggestion` in
  `SmartRules`; Recommend opens/creates the project's "Recommendations" collection (any suggestion,
  not rejected: rejects beside each burst's Keep frame; was "Suggested Rejects", renamed on use).
  Recommend always analyzes whole days (`CullFolders.dayFolder` of the photos shown, read from
  disk with their sidecar flags), never just the view: run on a subset (e.g. the collection
  itself) it lost the context and turned rejects into Keeps. Rejected shots are left out; picked
  ones are the frames bursts keep.
- **Smart collections** (`PhotoOrganizerCore/SmartRules.swift`): `PhotoCollection.rules` (match all/any
  of `SmartRule`s); older collections' `criteria` are converted by `effectiveRules`. The browser
  applies rules live in `refilter()`; EXIF (camera/lens/capture date) and import dates are read into
  `ruleInfo` only when the open collection's rules need them. Editor: `Views/SmartCollectionEditor.swift`.
- **Import log** (`ImportLog.swift`): one `Imports/<yyyy-MM-dd_HH-mm-ss>_<id>.json` per import
  (shown under Collections → Imports, `BrowseSource.importSession`); imports from before the log
  are rebuilt once from `ImportHistory.json` by file creation time.
- Other editors' per-photo settings files (`CompanionFileType`: NX Studio `NKSC_PARAM/<file>.nksc`,
  RawTherapee `<file>.pp3`, DxO `<file>.dop`) must travel with their photo in every file operation.
  Any new file operation must handle them too (see `FileOperations`). For safety, a settings file is
  only renamed if its photo was.
- XMP must stay readable by Adobe apps: `xmp:Rating` (−1 = reject), `xmp:Label`, `dc:subject` (flat,
  every level) plus `lr:hierarchicalSubject` (`A|B|C`), and IPTC fields in their standard properties.
  The pick flag is the only app-specific field (`photoorganizer:Pick`).
- **Moving the data folder** (`PhotoOrganizerCore/DataFolderMove.swift`, `DataFolderModel.chooseFolderInteractively`):
  only into an empty folder. Same volume: rename the top-level items; otherwise verified copy, and
  originals are removed only after everything copied. Then `rewritePaths` updates collections,
  import log, import history and settings. Any new file in the data folder that stores paths must be
  added to `rewritePaths`. Edits, file operations and imports are refused while a move runs
  (`BrowserModel.blockedByDataFolderMove`).
- Collection files store paths under the home folder as `~/…` (`PortablePath`), so a synced data
  folder works on another Mac. Use `PortablePath.homeDirectory`, never `NSHomeDirectory()`, which points
  into the container when sandboxed.
- **All configuration goes in the data folder** (`SharedSettings` → `Settings/Settings.json`), so a synced
  data folder gives every Mac the same setup. Do not add new `UserDefaults`/`@AppStorage` settings.
  The only things allowed in local defaults: the data folder's own location, `FolderAccess` grants
  (security-scoped bookmarks are machine-specific), view state (last folder, inspector tab) and caches.
- Any new user-chosen location must be stored as a portable path in `Settings.json` *and* get a
  local access grant via `FolderAccess.rememberGrant`, so it works in the sandboxed build and on
  other Macs (where the user may need to grant access again).

## Gotchas learned the hard way

- **Alt-text XMP** (`dc:title`, `dc:description`, `dc:rights`): `CGImageMetadataTagCreate` with
  `.alternateText` serializes as empty. Write with
  `CGImageMetadataSetValueWithPath(m, nil, "dc:title[x-default]", value)`.
- Swift 6 rejects `static let` of `CFString` (it isn't Sendable). Use computed `static var`.
- `onKeyPress` handlers: check for disallowed modifiers
  (`press.modifiers.isDisjoint(with: [.command, .control, .option])`) rather than requiring
  `modifiers.isEmpty`, because digit keys can carry extra flags.
- Avoid ⌥⌘S and ⌃⌘S as shortcuts (the system sidebar toggle). `SidebarCommands()` and
  `InspectorCommands()` are installed in `PhotoOrganizerApp`.
- Stacks (same folder + base name): `BrowserModel.gridItems` / `displayedPhotos` are what the grid,
  navigation, selection ranges and review use; `visiblePhotos` is every matching file. Tags apply
  to the photo shown (per-file sidecars); file operations must go through
  `includingStacks(_:)` so a closed stack is never split. Member order is `StackOrder.sorted`
  (setting `stackCover`: newest export on top, else RAW). Exports are files not in the import log
  or non-RAW files saved over a minute after the RAW (e.g. an export saved over the camera JPEG). A flag change on an
  export also goes to its originals in `updateTags`, so cull moves still happen.
- **The photo grid must never demand a width:** use `GridItem(.adaptive(minimum: cell, maximum: cell))`,
  not a column count computed from the measured width with `.fixed` columns. The fixed version made
  the detail column's minimum its current width, so the sidebar couldn't be widened, and when the
  window shrank or went full screen the split view squeezed the sidebar below its minimum, clipping
  its contents on the left. (`columnCount` is still computed, with the same formula, for arrow keys.)
- `BrowserModel.visiblePhotos` is cached and recomputed in `didSet` of `photos`, `tags`,
  `criteria` and the sort settings. Assign `tags` in bulk (build a copy, then assign once), not
  key by key in a loop.
- **Buttons on grid cells** (e.g. the stack arrow) must be added as an `.overlay` *after* the cell's
  tap / double-tap / drag gestures in `PhotoGridView`, never inside `PhotoCell`. Inside, SwiftUI's
  gesture arbitration intermittently gives the click to the cell (select / open in editor) and the
  button "sometimes does nothing". Keep such buttons inside the cell's bounds: the cell's
  `.contentShape(Rectangle())` clips hit-testing of anything sticking out.
- Inspector text fields must commit to the photos they started editing (see `IPTCFieldEditor`).
  Focus is lost *after* the selection has already changed.

## Testing the running app

UI changes can be checked by driving the app with System Events keystrokes and capturing **only
the app's window**: `screencapture -l <windowID>`, with the window ID looked up via
`CGWindowListCopyWindowInfo` and owner name `PhotoOrganizer` (`swift run`) or `Photo Organizer`
(app bundle). Never take full-screen captures, because they include the user's other windows.

- Use sample photos in a scratch folder, not the user's real Pictures folder.
- The unsandboxed debug binary reads settings from the defaults domain `PhotoOrganizer`. Point
  `lastFolder` (and `dataFolderBookmark`) at scratch locations for testing, then
  `defaults delete PhotoOrganizer` afterwards.

## Signing and the sandbox

`build-app.sh` signs with the Developer ID Application identity (else Apple Development). Dev
and release builds must share a team: the sandbox container and the saved bookmarks are tied to
the signature, and a build from another team triggers macOS's "access data from other apps"
prompt. Ad-hoc signing breaks them on every rebuild. Entitlements also grant **read-only** access to
`/Volumes/` (cards) and the home folder (the import window's folder tree) via temporary
exceptions, which is fine for Developer ID but would block a Mac App Store release. The import tree
must only list a folder's children when it's expanded, so merely opening Import never reads
Desktop / Documents / Downloads (that triggers macOS privacy prompts). The bundle ID is `io.pbcs.photoorganizer`
(it was `local.photoorganizer` before v0.3). The app is MIT licensed (`LICENSE`, bundled in the app). Entitlements are in
`Resources/PhotoOrganizer.entitlements`.

## Git

The default branch is `main`, and the remote is `git@github.com:paulbeavers/PhotoOrganizer.git`
(SSH). Commit or push only when asked.
