# Immich Desktop (macOS File Provider)

[![Latest version](https://img.shields.io/github/v/release/Kartax/immich-desktop-app?label=version&color=4c8dff&labelColor=15181d&style=flat)](https://github.com/Kartax/immich-desktop-app/releases/latest)
[![Release date](https://img.shields.io/github/release-date/Kartax/immich-desktop-app?label=released&color=4c8dff&labelColor=15181d&style=flat)](https://github.com/Kartax/immich-desktop-app/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/Kartax/immich-desktop-app/total?label=downloads&color=4c8dff&labelColor=15181d&style=flat)](https://github.com/Kartax/immich-desktop-app/releases)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-4c8dff?labelColor=15181d&style=flat)](https://kartax.github.io/immich-desktop-app/)

Exposes a self-hosted **Immich** server as a drive in macOS. Immich shows up in the
**Finder sidebar** and in every **file open/upload dialog** (e.g. when a website asks
you to attach a file). Albums and a date-based timeline appear as folders; the
original files are downloaded **on demand**, only when you actually open or select
them.

Add original photos and videos through gallery drops or Finder's **All Photos**
entry point. Finder does not allow editing or deleting existing library files.
The gallery can optionally delete Assets after you enable **Allow deletions** in Settings.

**Download & info:** https://kartax.github.io/immich-desktop-app/ — a notarized
`.dmg` for macOS 14+. This repo holds everything: the source, the download page
(`docs/`, served via GitHub Pages) and the release binaries (GitHub Releases).

## What it does

- Browse your Immich library straight from Finder and file pickers — no manual
  download-then-upload dance.
- On-demand: thumbnails and originals are fetched from the server only when needed.
- Several ways to navigate (each view can be toggled in the settings):
  - **All Photos** → Year → Month → assets (Immich timeline)
  - one folder per **album**
  - **Persons** and **Places** (country → city)
- Albums, person folders, and city folders can each be independently organized into
  **Year → Month** folders. Choose **Never**, **500 files or more**, or **Always** for
  each view in the settings; the 500-file mode is the default.
- A built-in **Gallery window** (*View Gallery* in the menu bar): skim the whole
  timeline newest-first, click any photo or video to view it large (videos stream
  from the server), and jump straight to any year/month. Only what's on screen is
  fetched, so it stays fast on huge libraries.
- Select one or more gallery Assets to **Download** their originals to a folder,
  or **Delete** them from the Immich library when deletion is enabled. Result banners
  disappear after five seconds, or immediately using the **×** at the top right.
- **Copy** gallery Assets with the button immediately left of Download, a tile's
  right-click menu, or **⌘C**. The enlarged view also has Copy and **⌘C** for its
  displayed Asset. Copy preserves the selection and prepares original files for
  pasting into Finder folders or compatible document and mail apps.
- Drop one or multiple image/video files onto the gallery, or drop/copy/move-paste
  them into Finder's **All Photos** entry point to upload into your existing library.
  See the validation limits below before relying on Finder moves.

## Watched folders (automatic backup)

In **Settings → Watched Folders**, add one or more folders (Desktop, Downloads, a
screenshots folder). While the app runs, new or changed photos and videos that
appear directly in those folders are uploaded to Immich automatically, using the
same upload batch (and server-side duplicate detection) as the gallery.

- Files are uploaded once their size has stopped changing for about two seconds, so
  partially written downloads are skipped until complete.
- Only images and videos are uploaded; hidden files, packages, audio and other
  types are ignored. Subfolders are not watched.
- Adding a folder backs up only files that appear afterwards, not what is already
  there. On launch, files modified since the last fully successful upload are picked
  up, so changes made while the app was closed are not missed.
- If a folder is moved or deleted, or macOS revokes access, the row shows
  "Access lost": remove it and add it again.

## Finder structure

```
Immich/
├─ All Photos/
│  └─ 2024/
│     └─ 03 March/
│        └─ IMG_1234.jpg ...
├─ Persons/
│  └─ <Person name>/[<Year>/<Month>/] ...
├─ Places/
│  └─ <Country>/<City>/[<Year>/<Month>/] ...
└─ <Album name>/
   └─ [<Year>/<Month>/] IMG_5678.jpg ...
```

`All Photos` uses the Immich timeline (`/timeline/buckets`) for the year/month tree;
a month's assets are loaded via `POST /search/metadata` (date range, paginated,
`withExif: true` so file sizes are known).

The optional bracketed levels follow the grouping mode selected independently for
Albums, Persons, and Places. Assets without a usable date appear directly inside a
single **Unknown Date** folder when grouping is active.

### Offline albums

In the gallery's **Albums** view, right-click an album and choose **Keep
Downloaded**. Its Finder folder switches to macOS's keep-downloaded content policy,
so the album's originals (grouped year/month folders included) are never evicted
and it opens with no connection. The extension also asks macOS to download every
original in the album right away, and again each time the app starts, which picks
up photos added to the album since.

macOS runs these as background downloads on its own schedule: on battery or in Low
Power Mode it can hold them until the Mac is plugged in. Opening a file still
downloads it at once. Uncheck **Keep Downloaded** to let macOS reclaim the space
when it needs to; Finder's **Remove Download** frees it at once. Kept albums read
**Kept downloaded** under their cover.

The choice lives in the shared config file. The app wakes the extension, which
reports the changed album folders through the working set, so no domain reset or
re-download of anything else is needed.

### Uploading originals

Drop one or multiple standalone image/video files into the gallery or into the
**All Photos** entry point in Finder; Finder copy/paste and move-paste use the same
addition-only destination. Other folders, including date folders and albums, do
not accept uploads. Folders and non-media files are rejected. Server-supported RAW
files are accepted; Live Photo pairing and separate XMP sidecars are not supported.

Uploads send originals unchanged, preserving embedded metadata without resizing,
transcoding, stripping location, overriding dates, or creating albums. Immich's
normal storage rules apply. Completed Assets belong in their natural date folders,
not a separate Uploads hierarchy. Gallery drops and Finder copies keep local
originals. Explicit Finder moves are intended to remove the source only after
server confirmation, but **native Finder source-unlink timing and date-folder
reparenting remain unverified pending the user's runtime validation**. This is not
a source-preservation guarantee; use copies until that behavior is validated.

Existing non-trashed duplicates count as **Already in library**. Trashed duplicates
need attention and are not automatically restored or accepted as successful moves.
Gallery uploads continue when its window closes, with progress, cancellation, and
per-file failures available from the menu-bar app. Retry failed files explicitly;
temporary transfer failures are retried automatically. Cancellation can leave an
in-flight request completed on the server and never deletes completed uploads.

### Share menu

Choose **Add to Immich** in the Share menu of Finder, Photos, Safari, Preview and
other apps to send selected photos and videos to your library, optionally into an
existing album. It uses the server URL and API key saved in Immich Desktop (open the
app once to set them up), the same upload rules as above, and reports uploaded,
already-in-library and failed files when done. If the entry is missing, enable it in
System Settings > Privacy & Security > Extensions > Sharing.
Successful gallery upload results disappear after two seconds; failures and cancelled
uploads remain available for review. Visible gallery tiles retry thumbnails while
Immich processes newly uploaded originals, without needing to reopen the gallery.
No app-managed persistent upload queue or recovery copies are retained; interrupted
gallery uploads do not resume after relaunch. Finder owns its staging and retries.
Multipart encoding uses a temporary transport file, removed when the transfer ends;
large videos therefore require additional free local disk space during upload.
Stop or wait for unfinished gallery and Finder transfers before changing the server,
API key, grouping hierarchy, or removing the Finder domain.

### Importing from an iPhone, camera or SD card

**Import from Device…** (menu-bar menu, or File ⌘I) lists connected iPhones, iPads,
cameras and SD cards through macOS ImageCapture, like the Import tab of Apple Photos.
Pick a device, select photos and videos (**Select All**, **Select New**, or click
thumbnails), then **Import**. Originals are copied to a temporary folder in small
batches, uploaded with the normal upload batch (the server skips duplicates), and the
temporary copies are removed after each batch. Unlock an iPhone and tap **Trust** first.

Imported files are remembered on this Mac (device + file name + size + date) so
**Hide already imported** and **Select New** keep working across launches. **Delete
from device after import** is off by default, asks for confirmation, and only deletes
files whose upload succeeded. The app asks for USB and camera sandbox access
(`com.apple.security.device.usb`, `com.apple.security.device.camera`) for this.
### Moving an Apple Photos library into Immich

**Move Photos Library…** (status-bar menu or File menu) copies a Photos library to
Immich once, resumably. macOS asks for Photos access the first time; the window then
shows photo, video, album and favorite counts before anything starts.

- Originals are exported with `PHAssetResourceManager` (iCloud-only originals are
  downloaded) under their original file names, uploaded 25 items at a time through the
  normal upload batch, and the temporary files are deleted after each batch. Immich
  reads capture date and GPS from the files' EXIF; the server skips duplicates.
- Edits made in Photos are not applied: the unedited original is moved. Only the main
  file is moved for RAW+JPEG pairs. Nothing is removed from Photos.
- **Live Photos** upload as a still plus its paired video (two uploads). Immich links
  them on the server from the shared content identifier; this app does not link them.
- After the upload, favorites are set in Immich and albums are recreated by name
  (an existing Immich album with the same name is reused). Smart albums, shared albums
  and folder structure are not migrated.
- Progress (Photos item to Immich id, album mapping, failures) is kept in
  `~/Library/Application Support/PhotosMigration/state.json` inside the app's sandbox
  container. Pause, quit, or relaunch and press **Continue Moving**; a different
  Immich server starts over. Failed items are retried on the next run.

Extra API-key permissions: `asset.upload` (required), `asset.update` (favorites),
and `album.read`, `album.create`, `albumAsset.create` (albums). Without the optional
ones the window says what will be skipped. Keys do not need to be recreated to add
them: edit the key in Immich and reopen the window.

### Bulk import / Google Takeout

**Bulk Import…** (status-bar menu, or File ▸ Bulk Import…, ⇧⌘I) replaces the Immich CLI
and immich-go for moving a large library onto the server. Add one or more folders
(scanned recursively; hidden files and non-media are skipped) and/or Google Takeout
exports, review the summary (file count, total size, how many files have Takeout
metadata, detected albums), then start. Files go through the normal upload path in
chunks of 200, so the server's checksum de-duplication applies: files already in the
library count as **already in library** and are never uploaded twice.

**Takeout input.** Add the extracted `Takeout` folder with *Add Folders…*, or the
`.zip` files with *Add Takeout Zips…*. Zips are extracted **one at a time** into a
temporary folder in the app's sandbox container with the system `ditto` tool (a child
of the sandboxed app; Apple Archive cannot read zip). That zip is imported and its
extraction deleted before the next one starts, so extra disk use stays at about one
zip. Keep a photo and its JSON in the same zip, as Google exports them: a sidecar in a
different zip is not found.

**Metadata, matched like immich-go.** A JSON sidecar is found next to each file by
name: `IMG_1.jpg.json`, `IMG_1.jpg.supplemental-metadata.json` and every truncation of
it (`.suppl.json`), names cut at Google's 46-character limit (`IMG_1234.j.json`),
`name(1).jpg` with `name.jpg(1).json`, `-edited` copies sharing the original's JSON,
and a Live Photo video sharing its still's JSON. From it:

- **Date.** `photoTakenTime` is sent as `fileCreatedAt` and `fileModifiedAt` when the
  file has no embedded capture date. An embedded EXIF/video date always wins, because
  it is what Immich shows anyway. After upload, if Immich extracted no date for the
  asset, `dateTimeOriginal` is set from the sidecar.
- **Location and description** are set after upload only when the asset has none
  (`0,0` is Google's "no location" and is ignored).
- **Favorites and archived** are applied to assets this import created. An asset that
  already existed on the server keeps its favorite/archive state.
- **Trashed** items are skipped (switch off *Skip items trashed in Google Photos* to
  import them).
- **Albums.** A folder whose `metadata.json` has a title becomes an Immich album with
  that title (an existing album of the same name is reused); `Photos from YYYY` folders
  are not albums. Album membership is also added for files that already existed.

Immich extracts EXIF in the background, so location/date are applied in a pass after
each source finishes, retrying while extraction is pending.

**Pause, resume, report.** Progress (processed files, asset IDs, album mapping) is
journaled in the app's Application Support folder. **Pause** stops after the current
files; quitting pauses automatically; reopening Bulk Import offers to resume an
unfinished import (folders and zips are reopened through saved security-scoped
bookmarks). The import keeps running when the window is closed. The final report lists
failed and skipped files and warnings with reasons and can be saved as a text file.

**API key permissions:** `asset.upload`, `asset.read`, `asset.update` (favorites,
archive, date, location), `album.read`, `album.create` and `albumAsset.create`. The
window warns when the server reports that the key lacks one (needs `apiKey.read`).

### Reviewing duplicates

**Duplicates** in the gallery sidebar lists the sets Immich's duplicate detection found,
side by side with resolution, file size and date. Click a copy to keep or discard it,
then **Keep Checked, Trash Others**, or **Not Duplicates** to keep every copy.

- **Same Shot** sets have every file captured at the same second: copies of one photo,
  such as a Google Takeout or Photos copy of something already uploaded. Only these can
  be resolved in bulk with **Keep Best Copy in All…**.
- **Similar** sets are pictures Immich thinks look alike (bursts, consecutive
  screenshots). They are often different photos, so they are resolved one at a time.

The checked copy defaults to Immich's suggestion, else the largest file, and a favorite
is always kept. Immich synchronizes metadata across the set when it resolves it.
Removing copies needs **Allow deletions** and the key's
`duplicate.read`, `duplicate.delete` and `asset.delete` permissions; copies go to the
server's trash, or are deleted if its trash is off.

### People

**People** lists everyone Immich's face recognition found, as Named, Unnamed and
Hidden. Type a name under an unnamed face and press Return; a name that already exists
offers to merge the two. Right-click a person to rename, merge into someone else, or
hide them. Needs the key's `person.read`, `person.statistics` and `person.update`
permissions (`person.merge` for merging).

### Editing

In the photo viewer, **Crop** draws a crop on the original, freeform or at a fixed
aspect ratio. Like rotating, it is one of Immich's non-destructive edits: the original
file is kept and the crop can be changed or reset later. Immich can't crop Live Photos,
GIFs or SVGs. Needs a server with photo editing (v2.5 or later) and the key's
`asset.edit.create` permission.

**Edit With** opens the original in another app (Preview, Pixelmator, Photoshop, …)
from a temporary folder in Pictures. Save there, come back, and choose **Save to
Immich**: the edited file is uploaded as a new photo with the original's albums,
favorite, shared links and caption, stacked on top of the original, which stays
unchanged. Needs the key's `asset.upload`, `asset.copy` and `stack.create` permissions.

### Share links

**Share Link** (the link button in the viewer and the selection bar, an album's
right-click menu, or an open album's header) makes a public Immich link that anyone can
open without an account. Choose an expiry, an optional password and description, and
whether visitors may download and see metadata; the link is copied right away.
**Shared Links** in the sidebar lists every link with Copy, Open and Revoke. Links use
the server's External Domain setting when set. Needs the key's `sharedLink.create`,
`sharedLink.read` and `sharedLink.delete` permissions.

### Export options

The folder panel that opens for **Download** has options below the file list:
the **original** or the **edited** version (Immich's crops and other edits applied),
the format (keep the original, JPEG, HEIC or PNG) and quality, a size limit for the
longest edge, **Remove location**, and file names (original name, date taken, or a
numbered sequence with a prefix). Images are never enlarged. Videos keep their format
and size; location can be removed from `.mov`, `.mp4` and `.m4v`. A file whose
location can't be removed (a RAW original kept as RAW, for example) is reported as a
failure rather than exported with its location. The last choices are remembered.

### Desktop widget

Add **Immich Photos** from the widget gallery (right-click the desktop, **Edit
Widgets…**). It shows a new photo every 30 minutes, with **Memories** from this day in
earlier years (falling back to favorites when there are none), **Favorites** or
**Recent** photos, chosen by editing the widget. Clicking a photo opens it in the
gallery. The widget uses the app's saved server connection.

### Recently Added

**Recently Added** in the gallery sidebar lists everything uploaded to Immich in the last
30 days, whenever it was taken, grouped by the date taken like **Photos** (Immich's search
can only order by date taken). Archived uploads appear under **Archive** only.

### Videos and Live Photos

Under **Media Types** in the gallery sidebar, **Videos** and **Live Photos** list just those
Assets, newest taken first. Immich's search cannot tell screenshots, selfies or panoramas
apart, so those are not offered.

### Locked Folder

**Locked Folder** in the gallery sidebar opens Immich's locked folder. Immich shows it
only to a signed-in session unlocked with the account's PIN, never to API keys, so the
first visit asks for your Immich email and password; the session token is kept in the
Keychain and the password is not stored. Enter the PIN to see the locked photos;
double-click one to view it, or select some and click **Move Out of Locked Folder**.
While the folder is unlocked, the lock button in the gallery's selection bar moves
selected photos into it. **Lock** signs the session out; otherwise Immich locks the folder
again after 15 minutes without use. Set the PIN in Immich's web app first. Locked photos
are fetched without the gallery's thumbnail disk cache.

### Tags

**Tags** in the gallery sidebar lists the library's Immich tags as an outline: a tag
named `Trips/Utah` sits inside `Trips`, and opening a tag shows its photos together with
those of the tags inside it. To tag photos, select them and pick a tag from the tag
button in the selection bar, or choose **New Tag…** and type a name (`Parent/Child`
creates the parent too). Inside a tag, the tag-with-slash button removes that tag from
the selected photos. Right-click a tag for **New Tag Inside…** and **Delete Tag…**
(which also deletes the tags inside it; the photos stay). A photo's tags show in its
Info panel. Tagging needs the API key's `tag.read`, `tag.create`, `tag.asset` and
`tag.delete` permissions.

### Describing photos with Apple Intelligence

On macOS 27 or later, select Assets in the gallery and click **Describe** (the
photo-with-text button) to write a short description of each into Immich, where it
shows in the Info panel and helps search find the photo. Apple's on-device model writes
the descriptions from the server's preview image, so nothing leaves the Mac and no API
key is needed; Apple Intelligence must be turned on. Assets that already have a
description are skipped, so text written by hand is never replaced. The button needs
the API key's `asset.update` permission and is hidden on older macOS.

### Shortcuts

The app adds actions to the Shortcuts app (and Spotlight and Siri), using the app's
saved server connection:

- **Find Immich Photos** — smart search text, or the newest items, filtered by album,
  type, favorites and date taken, up to 1000 results.
- **Get Immich Photo Files** — downloads photos as files: original or edited, in the
  original format or as JPEG, HEIC or PNG, optionally smaller or without location (the
  same processing as the Download export options).
- **Upload to Immich** — uploads files, optionally into an album; files already on the
  server are not uploaded again.
- **Add to Immich Album**, **Create Immich Album** and **Show in Immich Desktop**.

Photos and albums can also be picked by typing in an action's field, which searches
the server.

### Spotlight

With **Show photos in Spotlight** on (Settings), the library's people, places, dates,
captions and file names are added to Spotlight; choosing a result opens the photo in
the gallery. Only text is indexed, not thumbnails. The first pass indexes everything,
later passes every 6 hours only what changed, with a full pass weekly so deleted photos
drop out. Turning it off removes the app's items from Spotlight.

### Copying Assets from the gallery

Copy prepares all requested originals before replacing the clipboard. Progress and
**Cancel** remain available if you close and reopen the gallery; other gallery
transfers and deletion are unavailable during preparation. Failure or cancellation
leaves the previous clipboard unchanged. If you copy something else while originals
are being prepared, that newer clipboard content wins.
Successful copies finish silently, without a confirmation banner; failures and
cancellation still display a dismissible message.

Right-clicking a selected Asset copies the selection; right-clicking an unselected
Asset copies only that Asset without changing the selection. Multiple Assets use
gallery display order. Duplicate filenames receive suffixes such as `photo (2).jpg`;
the original file contents are unchanged.

Photos also offer a decoded image representation where macOS supports it. The
receiving application decides whether to insert images or attach files, which media
formats it accepts, and how it handles multiple Assets. Universal paste support is
not guaranteed, especially for videos and RAW/HEIC files.

Originals use temporary local staging space, retained while backing the current
clipboard and removed after it is replaced. There is no persistent copy cache or
guarantee that copied Assets remain pasteable after quitting Immich Desktop.

### Deleting Assets from the gallery

**Allow deletions** is off by default, including after an upgrade. Enable it in
Settings and grant the API key the optional **`asset.delete`** permission. Changing
the server or API key turns the setting off again. Browsing and downloading do not
require deletion permission.

Select Assets using the gallery's selection controls, then choose **Delete**.
Confirm the selection before any request is sent. Deletion affects the underlying
Asset throughout the Immich library, including its appearances in albums; it is
not just removal from the current view. The app uses normal deletion, not forced
permanent deletion. Trash retention is controlled by your server: if trash is
disabled, deletion can be permanent. Restore through Immich where available;
the desktop app has no Undo or trash browser.

Deletion continues if you close the gallery. **Stop** lets the current request
finish and leaves the remaining Assets unattempted; it does not restore completed
deletions. Results distinguish deleted, failed, not-attempted, and uncertain Assets.
The result disappears after five seconds, or you can close it with **×** before
starting another download or deletion. Failed and not-attempted Assets can be
selected again, but every retry requires confirmation. Automatic dismissal pauses
while a retry confirmation is open.
If a response is lost or the app is interrupted, uncertain deletions are never
automatically replayed. Check Immich if the app cannot establish the outcome.

Finder deletion remains unavailable even when gallery deletion is enabled; its
upload entry point permits additions only. Confirmed deletions are propagated to
known Finder appearances, including grouped folders; Finder may take time to catch
up while its extension is unavailable. Separately downloaded files are not deleted,
and this is not secure erasure of local caches.

## AI tools (MCP)

The app bundles an MCP server, `immich-mcp`, so Claude and other AI tools can work with
the library. It uses the server and API key saved in Settings; the key is never shown to
the AI tool. Settings › AI Tools (MCP) copies a ready command:

```sh
claude mcp add immich -- "/Applications/ImmichDesktop.app/Contents/MacOS/immich-mcp"
```

or a `claude_desktop_config.json` entry for Claude Desktop. Any MCP client that can start
a stdio server works the same way.

- Read tools, always available: `search_photos` (CLIP smart search and filters for people,
  album, place, dates, type, favorites, archive), `get_photo_details`, `view_photos`
  (downscaled previews the model can see), `list_albums`, `list_people`, `list_places`,
  `memories`, `library_overview`, and `export_originals` (downloads originals to a folder,
  `~/Downloads/Immich Export` by default).
- Write tools, only with **Let AI tools change my library** turned on: `set_favorite`,
  `set_archived`, `create_album`, `add_to_album`, `remove_from_album`, `update_photo`
  (description, capture date, location) and `upload_files`. Nothing can delete.

The server is not sandboxed (a sandboxed tool cannot be started by another app) and reads
the app's settings through the App Group entitlement.

## Project layout

| Path | Purpose |
|------|---------|
| `ImmichDesktop/` | Container app (menu bar): settings, File Provider domain lifecycle, built-in gallery window |
| `FileProviderExt/` | File Provider extension (`NSFileProviderReplicatedExtension` + `NSFileProviderThumbnailing`) |
| `Shared/` | Immich API client, models, shared config |
| `ImmichMCP/` | Bundled MCP server (`immich-mcp`) for AI tools |
| `ImmichWidget/` | WidgetKit extension: the Immich Photos desktop widget |
| `project.yml` | XcodeGen project definition |

Config is shared between the app and the extension via a JSON file in the App Group
container (`group.org.kartax.ImmichDesktop`) — deliberately **not** `UserDefaults`,
which is unreliable for App Groups on macOS.

## Prerequisites

1. **Full Xcode** (from the App Store). The Command Line Tools alone cannot build or
   sign the extension.
2. **XcodeGen**: `brew install xcodegen`
3. An **Immich API key**: Immich → *Account Settings → API Keys*. Required
   permissions: `album.read`, `asset.read`, `asset.download`, `asset.view` — all four
   (`asset.view` gates the thumbnail endpoint, so grid previews need it) — plus
   `person.read` for the Persons view.
   Optionally grant **`asset.upload`** for uploads, **`asset.delete`** for gallery
   deletion and **`asset.update`** for favoriting and archiving in the gallery;
   existing read-only keys remain valid for browsing and downloading.
   No additional key-management permission is required. Upload requests adapt the
   required multipart fields to pre-v3 and v3 servers; checksum checks use `asset.upload`.

The minimum supported Immich server version is **v1.135.0**. On servers that expose
the current key's permissions, Settings shows whether `asset.delete` is missing
and disables the Delete action when it is.

Older supported servers, including v1.135.0, do not consistently enforce
`asset.delete` on the deletion endpoint. Omitting that scope is therefore not a
universal server-side read-only guarantee. **Allow deletions** controls this app's
gallery action; it does not change what the API key can do in other clients.

## Build & run

```sh
cd immich-desktop-app
xcodegen generate          # creates ImmichDesktop.xcodeproj from project.yml
open ImmichDesktop.xcodeproj
```

In Xcode:

1. Select both targets (`ImmichDesktop`, `FileProviderExt`) →
   *Signing & Capabilities* → set **Team** to your Apple ID / Personal Team.
   Both targets must use the **same team** and the same App Group
   `group.org.kartax.ImmichDesktop`.
2. Pick the `ImmichDesktop` scheme and **My Mac**, then **Run** (⌘R).
3. In the app window enter the server URL (e.g. `https://immich.example.org`) and the
   API key → **Test Connection** → **Save & Activate**. The window closes
   automatically after activation.
4. Open Finder → **Immich** appears under *Locations* in the sidebar.

The app runs as a **menu bar item** (no Dock icon, `LSUIElement`). The menu bar icon
shows it's running and offers *View Gallery* (the built-in gallery window),
*Open Settings…* (reopen the settings window) and *Quit Immich Desktop*. Finder
remains mounted when the app quits so macOS can retain queued transfers and
continue them independently. Launching the app registers the domain if needed.
Quitting with gallery uploads offers to keep uploading or stop unfinished work.
(Stopping the app from Xcode does not run the quit path.)

Icons: `AppIcon` in `ImmichDesktop/Assets.xcassets` is the full-color app icon; the
menu bar and the Finder sidebar both use the SF Symbol `camera.aperture` (a template
image that adapts to light/dark), kept in sync between the status item and the
extension's `Info.plist`.

To compile-check from the command line without signing:

```sh
xcodebuild -project ImmichDesktop.xcodeproj -scheme ImmichDesktop \
  -destination 'platform=macOS' build CODE_SIGNING_ALLOWED=NO
```

### Clean up development app copies

Repeated builds can leave duplicate ImmichDesktop icons in Launchpad / Apps.
Preview the registered copies and disposable build artifacts first:

```sh
./scripts/clean-dev-apps.sh
./scripts/clean-dev-apps.sh --apply
# Unregister copies without deleting build artifacts instead:
./scripts/clean-dev-apps.sh --apply --keep-build-artifacts
```

`--apply` unregisters copies, deletes registered bundles under `build/`, `tmp/`
and `.xcarchive` (removing the whole archive), clears matching ImmichDesktop
DerivedData, and restarts Dock / Apps to refresh their icon lists.
`/Applications/ImmichDesktop.app` is never touched. This is development-build
cleanup, not an uninstall or a File Provider domain reset.

## Notes for a free Apple ID

- Apps signed with a **free** Apple ID only run for **7 days**; after that, open the
  project in Xcode and press ⌘R once to re-sign. The File Provider keeps working
  while Xcode is closed — the system launches the extension on demand — but the
  signature expiry still applies. A paid Apple Developer account signs for 1 year.
- The app reaches the server over plain HTTP / a private CA, so both `Info.plist`
  files carry an **App Transport Security** exception
  (`NSAllowsArbitraryLoads` + `NSAllowsLocalNetworking`).

## Troubleshooting

- **Finder shows "signed out" / the folder stays empty:** click *Save & Activate*
  again. Activation removes any stale domain and registers a fresh one. Live logs:
  `log stream --predicate 'subsystem == "org.kartax.ImmichDesktop"'`.
- **Files show as 0 KB and won't open:** the asset size was missing — make sure the
  search request sends `withExif: true` (already handled in `ImmichClient`).
- **No grid thumbnails:** the principal class must declare
  `NSFileProviderThumbnailing` conformance (already handled) and the API key must be
  able to read thumbnails.

## Known limitations

- Finder supports additions through **All Photos** only. Renaming, moving, editing,
  or deleting existing library files through Finder is not supported.
- Native Finder move source-unlink timing and natural-date reparenting have not
  been validated against a real server. Implementation is authorized ahead of that
  runtime validation; do not treat the intended move behavior as a guarantee.
- Configuration changes and domain removal check active transfers and Finder's
  pending-upload set. macOS delays and limits that set and omits initial transfers;
  a system-queued upload not yet reported to the provider may be invisible to the
  guard. Resolve Finder transfer errors and finish queued work before resetting.
- Gallery-initiated deletions are reconciled with Finder. Changes made through
  other Immich clients are not continuously synchronized and may require folder
  re-enumeration.
- Trash retention and permissions depend on the Immich server. Gallery deletion
  does not guarantee a recovery period or removal of an external-library original
  from its underlying storage.
