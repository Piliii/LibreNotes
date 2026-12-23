# Changelog

All notable changes to LibreNotes are documented here. Format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versioning is
plain semver-ish tags (`vX.Y.Z`).

## [Unreleased]

### Added
- LibreNotes is on Google Play:
  https://play.google.com/store/apps/details?id=dev.librenotes.app

### Changed
- Android: the "where you installed from" note under Sync now covers Google
  Play too. F-Droid, Google Play and the GitHub APK each use a different
  signing key, so none of them can update an install from another.

## [1.7.5] — 2026-12-03

### Fixed
- Editing a note in an app older than 1.7.0 no longer wipes its folder, tags
  or paper: the next newer device to sync puts them back and keeps the edit.
  Two devices doing that at the same time no longer ask you to resolve a
  conflict between two identical versions.
- Android: exporting notes no longer fails with "Operation not permitted".
  Android exports are now saved as one `.zip` (notes plus images) through
  the system save dialog.
- Note colour picker: the preset colours stay on one row on phones instead
  of leaving the last one alone on a second line.

### Changed
- The note toolbar is down to Edit/Preview and ⋮. Pin, Color & paper,
  Checklist and Insert image moved into the ⋮ menu.

### Added
- Notebook paper: pick Lines, Dots, Grid or Margin (ruled lines with a red
  margin) under ⋮ → Color & paper. The text sits on the lines in both Edit
  and Preview, and the lines follow your system font size. On paper,
  headings are sized to fit one line, like in a notebook. Cards show a faint
  version. Apps older than this one show the note as plain paper.
- Import accepts a LibreNotes export `.zip`, restoring notes, folders, tags
  and images in one step.
- `librenotes-cli` (also installed as `lnotes`) on Linux: list, show and
  search the notes on this machine from the terminal, with `--json` output
  for scripts and filters for folder, tag, archive and trash. It only reads;
  it never changes your notes. It uses the key the app keeps in your system
  keyring, so open the app once first. Ships in the AUR package, `.deb`,
  `.rpm` and tarball.

## [1.7.1] — 2026-11-29

### Changed
- Android: the app now targets Android 16 (API level 36).

## [1.7.0] — 2026-11-25

### Added
- Checklists: tap a checkbox in Preview to tick it, use the new Checklist
  toolbar button to turn the current line (or selection) into `- [ ]` tasks,
  and see ☐ / ☑ state in note cards and list previews.
- Notes with a self-destruct timer show the time remaining ("5h", "2d") next
  to the hourglass on their card.
- Folders and tags: put a note in a folder and give it tags from the chips
  under its title, then filter by them from the chip row above the note list.
  A search also matches tags. Both are encrypted like the rest of the note.
  Export writes each folder as a subdirectory with the folder and tags in
  front matter, and import reads them back. **Update every device to this
  version before you use them:** older versions drop folders and tags when
  they save an edit.

- Images in notes: add them with the Insert image button, by dragging files
  onto the editor (desktop and web), by pasting with Ctrl+V or from an Android
  keyboard, or by sharing images to LibreNotes from another Android app.
  Images show inline in both Edit and Preview, and the link behind them stays
  hidden (right-click or long-press an image to copy its link, save it, or
  remove it). Big images are shrunk to at most 2048 px, and every image is
  re-encoded so location and camera data never leave the device. Images are
  encrypted like notes. Emptying a note from the trash deletes its images
  from the server too, but each device keeps its own copy. Export writes
  images to an `attachments/` folder next to the notes.
- When your sync server supports features this app version doesn't, a
  banner suggests updating the app. It never blocks syncing or editing, and
  Dismiss hides it until the server gains something newer. Versions before
  this one can't show the notice.
- Server 0.2.0 adds image storage. Older apps keep syncing with it, and this
  app keeps syncing notes with an older server; images upload once the
  server is upgraded.

### Changed
- Phone editor: a back button leads the toolbar, the edited/self-destruct
  status sits under the title, and Checklist and Insert image moved into the
  ⋮ menu.
- Note fields written by a newer app version are now kept when an older
  version edits the note, instead of being dropped. Groundwork for folders;
  versions before this one still drop them.

## [1.6.6] — 2026-11-13

### Fixed
- Linux: the packaged build is now compiled with a pinned Flutter (3.32.2).
  1.6.5 was built with an unpinned toolchain whose Impeller renderer drew a
  black or partially painted window on some GPUs.

## [1.6.5] — 2026-11-12

### Added
- Light theme on desktop, Android and web. Pick System, Light or Dark from the
  "⋮" menu (the default follows the OS). Preset note colours show as light
  pastels in the light theme and still sync unchanged to dark-theme devices.

### Fixed
- Linux (Wayland): startup no longer waits up to 10 s on the global-shortcut
  portal before showing the UI; the shortcut now registers in the background
  (#8).

### Changed
- Linux/Windows: the local database (`notally.sqlite`) no longer lives in your
  Documents folder; it moves automatically on first launch to the app data
  directory (`~/.local/share/dev.librenotes.app/` on Linux, `%APPDATA%` on
  Windows). Downgrading to an older version afterwards starts empty until the
  next sync. Android is unchanged.

## [1.6.3] — 2026-10-18

### Added
- Android: swipe a note card right (as well as left) to archive it.
- Desktop: keyboard shortcuts: Ctrl+F focuses search, Ctrl+E toggles preview,
  Ctrl+Shift+A archives and Ctrl+Shift+Del trashes the open note; Ctrl+/ or F1
  lists them all. Ctrl+N and these shortcuts now also work on Windows.

### Changed
- Editor toolbar: Archive and Move to Trash now live in a three-dot overflow
  menu next to Note color and Preview.

## [1.6.0] — 2026-10-13

### Added
- Android: note cards stagger in, shrink slightly on press, and fill out to full
  width when switching to list view; the New note button pops in.
- Android: list view option alongside the grid (toggle in the Notes header,
  remembered across launches).
- Self-destructing notes show an hourglass icon next to the timestamp on their
  card.
- Android: adaptive launcher icon with a monochrome layer, so themed icons
  (Android 13+, Lawnchair "tint with accent color") now work.
- Conflict screen: a line-by-line diff of this device vs. the server, and a
  "Merge manually" editor (starts from both versions with conflict markers).
- Search is now backed by an in-memory SQLite FTS5 index (never written to
  disk, so at-rest encryption is unaffected); falls back to plain substring
  search if FTS5 is unavailable or the query has terms under 3 characters.
- Android: a one-time, dismissible note on the Sync page explaining that
  F-Droid and GitHub APKs are signed differently and can't update each other.
- `PROTOCOL.md`: the wire protocol and encryption envelope, with test vectors.
- Markdown: the editor now styles markdown as you type: headings, bold,
  italic, strikethrough, `inline code`, fenced code blocks, blockquotes,
  bullet / numbered / task lists, links, images, tables (monospace) and
  `==highlights==`. The text itself is never altered, so the cursor and
  selection stay exact.
- Markdown: the Preview button is back in the editor toolbar and renders
  standard GitHub-flavored markdown, including task-list checkboxes and tables.
- Pressing Enter on a list line continues the list (`- `, `1. `, `- [ ] `);
  Enter on an empty item ends it.
- Linux (Wayland): quick capture now works as a real global shortcut through
  the xdg-desktop-portal GlobalShortcuts portal (Ctrl+Alt+N by default,
  rebindable in your desktop's shortcut settings). The capture box no longer
  flashes the full app before shrinking. `pkill -USR1 -x librenotes` also
  opens it, for desktops without the portal.

### Changed
- Note cards and the sidebar show a clean preview with markdown syntax
  stripped.
- Linux: the app prefers XWayland (`GDK_BACKEND=x11`) when it is available,
  which avoids Flutter's native-Wayland keyboard desyncs; set `GDK_BACKEND`
  yourself to override.
- Linux: the keyboard state is re-synced when the window regains focus.

### Security
- The markdown preview never loads remote images (so opening a note can't
  contact a third-party server) and only opens `http`, `https` and `mailto`
  links.

### Coming later
- **Folders** are not part of this release; they are planned for a later
  update (v1.7.0).

## [1.5.7] — 2026-10-03

### Added
- The Sync page now shows the app version and build number at the bottom.
- Trash: notes are now permanently deleted 30 days after being trashed
  (on every device, via the same purge that "Delete permanently" uses). The
  Trash page shows how many days each note has left. **Notes that have
  already been in the trash for more than 30 days when you update get a
  3-day grace period** (counted from the first launch after updating) before
  they are deleted, and a one-time notice explains this when the app opens.
- Startup: a proper launch screen instead of a blank window — the LibreNotes
  icon on a dark background on Android (using the Android 12+ splash screen
  where available), and an icon-and-name loading screen on desktop while the
  local database and keys are being opened.
- Linux: `.deb` (Debian/Ubuntu) and `.rpm` (Fedora/openSUSE) packages,
  attached to each GitHub release alongside the AppImage and tarball.
- Server (Docker): a built-in health check (`librenotes-server --healthcheck`),
  so `docker ps` and hosting platforms can see whether the server is healthy.

### Fixed
- Server (Docker): the container no longer fails to start when its data
  volume is owned by root (as a fresh volume from a hosting platform usually
  is). It now fixes ownership of the data directory on startup, then runs as
  an unprivileged user with a fixed UID (10001). Existing volumes are
  migrated automatically on the first start.

## [1.5.6] — 2026-10-01

### Fixed
- Android: the app no longer sits on a black screen at launch when your sync
  server is unreachable (e.g. a home-network address while you're away, with
  internet on). The first sync now runs in the background after the app opens,
  and every sync request gives up after 15 seconds and shows as offline
  instead of hanging.

## [1.5.5] — 2026-09-29

### Added
- Website: a changelog page, linked from the nav bar and footer, plus a
  version badge in the nav bar.
- Web demo: updated to mirror the app's live-preview markdown editing and
  highlighting.

### Fixed
- Ghost empty notes: an empty note (e.g. the one auto-opened when the
  desktop app starts) could reach the sync server before being discarded,
  and discarding it only deleted it locally without telling the server —
  so it would resurrect on the next sync. Closing an empty note now goes
  through the same tombstone path as a real delete, and an empty note is
  never pushed to the server in the first place. Notes with no text no
  longer show up in the notes list at all.
- Note text contrast: a light, white, or custom/gradient note color could
  render text that blended into the background. Text color is now chosen
  per note to meet a minimum contrast ratio against its actual background.
- Website: the server "Binary install" instructions pointed at a broken
  download link (it resolved to the GitHub release page, not a binary) and
  there was no arm64 server build, despite the Raspberry Pi pitch. The
  server is now built and published for both x86_64 and arm64, and the
  install steps match what's actually shipped (the real tarball + `install.sh`).
- `install.sh` now fails fast with a clear message on non-systemd hosts
  instead of partially installing.
- Android: GitHub Release APKs are now signed with a persistent release
  keystore in CI instead of a fresh debug key on every build, fixing
  in-place updates between GitHub releases.

## [1.5.0] — 2026-09-27

### Added
- Live-preview markdown editing: the editor now renders markdown styled
  (bold, headings, highlights) instead of raw syntax, with a selection
  toolbar for heading/bold/italic/bullet-list — no separate raw/preview mode
  to switch out of.
- Text highlighting: select text and apply one of 5 preset colors.
- Custom hex color picker and gradient (2-3 stop) note colors, alongside the
  existing preset swatches.

### Fixed
- A recurring local-database crash-loop: schema migrations now persist their
  version incrementally instead of only at the end, and opening a database
  with a newer on-disk schema than the running app understands now shows an
  "update the app" screen instead of silently corrupting the version number
  or crash-looping.

## [1.4.0] — 2026-09-23

### Added
- Local-at-rest encryption: notes stored on-device are now encrypted with the
  same key that already protects them in transit to the sync server, closing
  the last plaintext-on-disk gap. The encryption key is resolved from the
  system keyring before any note is shown, even fully offline. If the keyring
  can't be read but encrypted notes already exist, a recovery screen offers
  passphrase-based recovery (if sync was ever configured) or an explicit,
  confirmed local reset.
- Markdown import/export: export every note as plain `.md` files to a folder
  you choose, or import `.md` files from other apps — notes are never locked
  into LibreNotes.

### Fixed
- Lightened body-preview text on title-less notes (mobile cards and desktop
  sidebar), which was too close to the dark background to read comfortably.

## [1.3.0] — 2026-09-14

### Added
- Self-destructing notes: optional per-note timer (1h/1d/7d/30d) that
  tombstones the note client-side when it expires, syncing across devices.
- Linux global hotkey quick-capture (Ctrl+Alt+N): shrinks the app window into
  a small floating box to jot a note without switching focus, from anywhere
  on the desktop. Requires `keybinder-3.0`; X11/XWayland only for now (see
  `CLAUDE.md` for the native-Wayland limitation).
- Android share-sheet integration: share text or a link from any app straight
  into a new LibreNotes note.
- Repository hygiene: `CONTRIBUTING.md`, `SECURITY.md`, `CODE_OF_CONDUCT.md`,
  GitHub issue templates.

### Fixed
- Docker server image: `/data` is now created and chowned to the non-root
  `librenotes` user at build time, fixing a `Permission denied` crash on
  startup when writing the auth token file. **If you already have a
  `librenotes-data` volume from an earlier image**, it was created with root
  ownership and needs a one-time fix after upgrading:
  `docker compose run --rm --user root librenotes-server chown -R librenotes:librenotes /data`
- Android: removed an empty `taskAffinity` override on `MainActivity` that,
  once the share-sheet intent-filter was added, caused the app to open in a
  second, separate Recents/Overview task instead of reusing the existing one.

## [1.2.1] — 2026-08-21

### Fixed
- Removed the Ctrl+W quit shortcut — on Linux/GTK it's consumed at the IME
  level for "delete word" in text fields, causing orphaned key-state warnings.
- Fixed a sidebar bold-title fallback bug (title-less notes falling back to
  body text).
- Corrected the F-Droid store listing category from "Notes" to "Note".

### Added
- Archive: notes can be archived instead of deleted, with restore /
  move-to-trash from the Archive page. Archive state is part of the encrypted
  payload, so it syncs without the server ever seeing it.
- Client-side note search (title + body substring match) on desktop and mobile.
- Desktop multi-select (Ctrl+Click / Shift+Click range-select) with a bulk
  action bar.
- Fastlane store icon for the F-Droid listing.

## [1.2.0] — 2026-06-28

### Added
- Seamless re-unlock via the platform keyring (`flutter_secure_storage`) —
  no passphrase prompt needed on every app start.
- Docker distribution for the sync server (GHCR image + `docker-compose.yml`).
- KDE Wayland fix: server-side decorations on non-GNOME desktops to avoid a
  double header bar.
- Release automation: tag push builds APK, AppImage/tarball, and server
  tarball, publishes a GitHub release, and updates the AUR package.
- Version mismatch detection between client and server
  (`X-Librenotes-Api-Version` header).

## [1.1.0] — 2026-06-27

### Added
- Note color picker.
- Linux desktop client support.
- Marketing website (`librenotes.ayopili.com`).

### Changed
- Mobile UI polish pass (staggered masonry grid, card styling).

## [1.0.1] — 2026-06-25

Initial public release of LibreNotes: self-hosted sync server, Flutter client
(Android + Linux desktop + web), end-to-end encryption (XChaCha20-Poly1305 +
Argon2id), trash bin with soft-delete tombstones, AGPLv3 license, F-Droid
build recipe and store screenshots.

[Unreleased]: https://github.com/Piliii/LibreNotes/compare/v1.5.5...HEAD
[1.5.5]: https://github.com/Piliii/LibreNotes/compare/v1.5.0...v1.5.5
[1.5.0]: https://github.com/Piliii/LibreNotes/compare/v1.4.0...v1.5.0
[1.4.0]: https://github.com/Piliii/LibreNotes/compare/v1.3.0...v1.4.0
[1.3.0]: https://github.com/Piliii/LibreNotes/compare/v1.2.1...v1.3.0
[1.2.1]: https://github.com/Piliii/LibreNotes/compare/v1.2.0...v1.2.1
[1.2.0]: https://github.com/Piliii/LibreNotes/compare/v1.1.0...v1.2.0
[1.1.0]: https://github.com/Piliii/LibreNotes/compare/v1.0.1...v1.1.0
[1.0.1]: https://github.com/Piliii/LibreNotes/releases/tag/v1.0.1
