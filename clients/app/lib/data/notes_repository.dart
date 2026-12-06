import 'dart:async';

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

export '../format.dart' show attachmentLinkPattern;

import '../format.dart';
import '../sync/note_crypto.dart';
import 'database.dart';

/// A note with its content decrypted — the shape every UI/sync caller works
/// with. [NotesRepository] is the only place that ever touches
/// [LocalNoteRow]'s raw `contentCiphertext`/`contentNonce` blobs.
class NoteRow {
  final String id;
  final String title;
  final String body;
  final bool pinned;
  final String color;
  final int createdAt;
  final int updatedAt;
  final int rev;
  final int seq;
  final bool deleted;
  final bool purged;
  final bool dirty;
  final bool archived;
  final int? expiresAt;

  /// Payload keys this build doesn't know (written by a newer client, e.g. a
  /// folder or tags). Carried along untouched so that editing a note here
  /// doesn't wipe them for the devices that do understand them.
  final Map<String, dynamic> extra;

  /// Flat, single-level folder name; '' means none. Lives in [extra] so it
  /// rides the same encrypted payload (locally and on the wire) as every
  /// other key, with no schema or sync change.
  String get folder => extra['folder'] as String? ?? '';

  /// Normalised (trimmed, lowercase, unique) tag names. See [folder].
  List<String> get tags =>
      (extra['tags'] as List?)?.whereType<String>().toList() ?? const [];

  /// Notebook paper style name ('' = plain); see `NotePaper` in theme.dart.
  String get paper => extra['paper'] as String? ?? '';

  const NoteRow({
    required this.id,
    required this.title,
    required this.body,
    required this.pinned,
    required this.color,
    required this.createdAt,
    required this.updatedAt,
    required this.rev,
    required this.seq,
    required this.deleted,
    required this.purged,
    required this.dirty,
    required this.archived,
    this.expiresAt,
    this.extra = const {},
  });
}

/// Payload key every note written by this build carries (value 2). Apps
/// from 1.7.0 keep unknown keys, so they pass it along; older apps rebuild
/// the payload from the fields they know and drop it, together with any
/// folder/tags/paper. A note that arrives without it, when this device's
/// copy had it, was rewritten by such an app, so `SyncService` restores the
/// dropped keys instead of losing them.
const kPayloadFormatKey = 'fmt';

/// Trims, lowercases, strips a leading '#', drops empties and duplicates
/// (first occurrence wins, order kept).
List<String> normaliseTags(Iterable<String> tags) => tags
    .map((t) => t.trim().toLowerCase().replaceFirst(RegExp(r'^#+'), '').trim())
    .where((t) => t.isNotEmpty)
    .toSet()
    .toList();

/// How long a note stays in the trash before [NotesRepository.sweepTrash]
/// permanently deletes it.
const trashRetention = Duration(days: 30);

/// One-time grace period after the app first runs a version with trash
/// auto-purge: notes that were already past [trashRetention] aren't deleted
/// until it ends, giving the user time to restore them.
const trashPurgeGrace = Duration(days: 3);

const _kvTrashGraceUntil = 'trash.graceUntil';

/// CRUD over the local notes table. Everything the UI does goes through here so
/// that adding sync later (mark dirty, push/pull) is a change in one place.
///
/// Also the sole boundary for local at-rest encryption: `title`/`body` are
/// stored on disk only as ciphertext, decrypted here on the way out and
/// encrypted here on the way in, using [crypto] — the same DEK that protects
/// notes in transit to the sync server.
class NotesRepository {
  NotesRepository(this._db, NoteCrypto crypto) : _crypto = crypto;

  final AppDatabase _db;
  NoteCrypto _crypto;
  static const _uuid = Uuid();
  Timer? _sweepTimer;

  NoteCrypto get crypto => _crypto;

  /// Re-encrypts every local note's content under [newCrypto] and adopts it
  /// as the repository's active key. Used when sync unlocks a keystore whose
  /// DEK differs from the one this device was using locally — e.g. a second
  /// device joining an account that already has notes on another device.
  /// A no-op if the DEK is already the same.
  Future<void> adoptCrypto(NoteCrypto newCrypto) async {
    final oldBytes = await _crypto.extractDekBytes();
    final newBytes = await newCrypto.extractDekBytes();
    if (_bytesEqual(oldBytes, newBytes)) {
      _crypto = newCrypto;
      return;
    }
    final rows = await _db.select(_db.notes).get();
    for (final row in rows) {
      final payload = await _crypto.decrypt(row.contentCiphertext, row.contentNonce);
      final enc = await newCrypto.encrypt(payload);
      await (_db.update(_db.notes)..where((t) => t.id.equals(row.id))).write(
        NotesCompanion(
          contentCiphertext: Value(enc.ciphertext),
          contentNonce: Value(enc.nonce),
        ),
      );
    }
    for (final a in await _db.select(_db.attachments).get()) {
      final clear = await _crypto.decryptBytes(a.data);
      await (_db.update(_db.attachments)..where((t) => t.id.equals(a.id)))
          .write(AttachmentsCompanion(
              data: Value(await newCrypto.encryptBytes(clear))));
    }
    _crypto = newCrypto;
    _imageCache.clear();
    await clearSearchIndex();
  }

  // ---- Image attachments ---------------------------------------------------

  /// Set by sync: downloads an attachment's encrypted blob from the server
  /// (null when offline, unconfigured, or missing there).
  Future<Uint8List?> Function(String id)? fetchRemoteAttachment;

  // ponytail: tiny insertion-ordered cache, evicts oldest; a real LRU if
  // notes with dozens of images get slow.
  final _imageCache = <String, Uint8List>{};
  static const _imageCacheSize = 40;

  /// Encrypts [bytes] (already shrunk) into a new attachment owned by
  /// [noteId] and returns its id, `<uuid>.<ext>`.
  Future<String> addImage(String noteId, Uint8List bytes, String ext) async {
    final id = '${_uuid.v4()}.$ext';
    await _db.into(_db.attachments).insert(AttachmentsCompanion.insert(
          id: id,
          noteId: noteId,
          data: await _crypto.encryptBytes(bytes),
        ));
    _cache(id, bytes);
    return id;
  }

  void _cache(String id, Uint8List bytes) {
    _imageCache.remove(id);
    _imageCache[id] = bytes;
    if (_imageCache.length > _imageCacheSize) {
      _imageCache.remove(_imageCache.keys.first);
    }
  }

  /// Decrypted image bytes: from memory, the local store, or (once) the
  /// server, in that order. A downloaded blob is kept locally, owned by
  /// [noteId] — the note it was found in. Null if unavailable or undecryptable.
  Future<Uint8List?> loadImage(String id, String noteId) async {
    final hit = _imageCache[id];
    if (hit != null) return hit;
    try {
      var row = await (_db.select(_db.attachments)
            ..where((t) => t.id.equals(id)))
          .getSingleOrNull();
      var data = row?.data;
      if (data == null) {
        data = await fetchRemoteAttachment?.call(id);
        if (data == null) return null;
        await _db.into(_db.attachments).insert(
              AttachmentsCompanion.insert(
                id: id,
                noteId: noteId,
                data: data,
                uploaded: const Value(true),
              ),
              mode: InsertMode.insertOrIgnore,
            );
      }
      final clear = await _crypto.decryptBytes(data);
      _cache(id, clear);
      return clear;
    } catch (_) {
      return null;
    }
  }

  /// Already-decrypted bytes, if in memory (lets widgets skip a loading frame).
  Uint8List? cachedImage(String id) => _imageCache[id];

  /// Attachments the server doesn't have yet.
  Future<List<LocalAttachmentRow>> pendingAttachments() =>
      (_db.select(_db.attachments)..where((t) => t.uploaded.equals(false)))
          .get();

  Future<void> markAttachmentUploaded(String id) =>
      (_db.update(_db.attachments)..where((t) => t.id.equals(id)))
          .write(const AttachmentsCompanion(uploaded: Value(true)));

  /// Every image belongs to exactly one note, so a purge (which deletes the
  /// note's images on the server) can never take one away from another note.
  /// A link pasted from note A into [noteId] therefore gets its own copy,
  /// re-encrypted under a fresh id, and the link in [body] is rewritten.
  /// Links whose blob isn't on this device yet are left alone.
  Future<String> _claimAttachments(String noteId, String body) async {
    final ids = attachmentLinkPattern
        .allMatches(body)
        .map((m) => m.group(1)!)
        .toSet();
    for (final id in ids) {
      final row = await (_db.select(_db.attachments)
            ..where((t) => t.id.equals(id)))
          .getSingleOrNull();
      if (row == null || row.noteId == noteId) continue;
      final ext = id.contains('.') ? id.substring(id.lastIndexOf('.') + 1) : 'bin';
      final copy =
          await addImage(noteId, await _crypto.decryptBytes(row.data), ext);
      body = body.replaceAll('(attachment:$id)', '(attachment:$copy)');
    }
    return body;
  }

  // ---- Local full-text search (FTS5) ---------------------------------------
  //
  // The notes table stores title/body only as ciphertext, so the FTS5 index
  // must NOT be a regular table — that would put plaintext on disk and undo
  // at-rest encryption. It's a TEMP virtual table instead (temp_store=MEMORY):
  // it lives in RAM for the life of the connection, is rebuilt lazily from the
  // decrypted notes after any change (local edit or sync pull), is cleared by
  // [clearSearchIndex], and is never exported or logged. `trigram` keeps the
  // old "substring, case-insensitive" semantics; terms under 3 chars (or an
  // SQLite without FTS5/trigram) make [searchIds] return null so the caller
  // falls back to its plain substring filter.

  bool _searchStale = true;
  bool? _ftsAvailable;
  StreamSubscription<void>? _searchWatch;
  final _changes = StreamController<void>.broadcast();

  /// Marks the index stale *before* notifying listeners, so a listener that
  /// immediately re-searches always sees a rebuild.
  void _startSearchWatch() {
    _searchWatch ??= _db
        .tableUpdates(TableUpdateQuery.onTable(_db.notes))
        .listen((_) {
      _searchStale = true;
      _changes.add(null);
    });
  }

  Future<bool> _ensureSearchIndex() async {
    if (_ftsAvailable == false) return false;
    try {
      if (_ftsAvailable == null) {
        await _db.customStatement('PRAGMA temp_store = MEMORY');
        await _db.customStatement(
          'CREATE VIRTUAL TABLE IF NOT EXISTS temp.notes_fts USING fts5('
          'id UNINDEXED, title, body, tokenize = "trigram")',
        );
        _startSearchWatch();
        _ftsAvailable = true;
      }
      if (_searchStale) {
        _searchStale = false; // an update mid-rebuild flips it back to true
        final rows = await (_db.select(_db.notes)
              ..where((t) => t.deleted.equals(false)))
            .get();
        final notes = await _decryptAll(rows);
        await _db.transaction(() async {
          await _db.customStatement('DELETE FROM temp.notes_fts');
          for (final n in notes) {
            await _db.customStatement(
              'INSERT INTO temp.notes_fts(id, title, body) VALUES (?, ?, ?)',
              [n.id, n.title, '${n.body}\n${n.tags.join(' ')}'],
            );
          }
        });
      }
      return true;
    } catch (_) {
      _ftsAvailable = false;
      return false;
    }
  }

  /// Ids of non-deleted notes whose title/body contain every word of [query]
  /// (case-insensitive substring). Null means "can't answer with FTS" — use a
  /// plain filter instead.
  Future<Set<String>?> searchIds(String query) async {
    final terms = query.trim().split(RegExp(r'\s+')).where((t) => t.isNotEmpty);
    if (terms.isEmpty || terms.any((t) => t.runes.length < 3)) return null;
    // Drift delivers table-update events asynchronously; let one pending
    // write's notification land so the stale flag reflects it.
    await Future<void>.delayed(Duration.zero);
    if (!await _ensureSearchIndex()) return null;
    // Each term is a quoted phrase ("" escapes a quote), so user input can't
    // inject FTS syntax.
    final match =
        terms.map((t) => '"${t.replaceAll('"', '""')}"').join(' AND ');
    try {
      final rows = await _db.customSelect(
        'SELECT id FROM temp.notes_fts WHERE notes_fts MATCH ?',
        variables: [Variable<String>(match)],
      ).get();
      return rows.map((r) => r.read<String>('id')).toSet();
    } catch (_) {
      return null;
    }
  }

  /// Empties the in-memory index (it rebuilds on the next search). Called when
  /// the active key changes; call it on any future lock/logout too.
  Future<void> clearSearchIndex() async {
    _searchStale = true;
    if (_ftsAvailable == true) {
      try {
        await _db.customStatement('DELETE FROM temp.notes_fts');
      } catch (_) {}
    }
  }

  /// Stream that ticks whenever notes change, so search results can refresh.
  Stream<void> get notesChanged {
    _startSearchWatch();
    return _changes.stream;
  }

  static bool _bytesEqual(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  Future<NoteRow> _decrypt(LocalNoteRow row) async {
    final p = await _crypto.decrypt(row.contentCiphertext, row.contentNonce);
    return NoteRow(
      id: row.id,
      title: p['title'] as String? ?? '',
      body: p['body'] as String? ?? '',
      pinned: row.pinned,
      color: row.color,
      createdAt: row.createdAt,
      updatedAt: row.updatedAt,
      rev: row.rev,
      seq: row.seq,
      deleted: row.deleted,
      purged: row.purged,
      dirty: row.dirty,
      archived: row.archived,
      expiresAt: row.expiresAt,
      extra: Map.of(p)..remove('title')..remove('body'),
    );
  }

  Future<List<NoteRow>> _decryptAll(List<LocalNoteRow> rows) =>
      Future.wait(rows.map(_decrypt));

  Future<({Uint8List ciphertext, Uint8List nonce})> _encryptContent(
    String title,
    String body, [
    Map<String, dynamic> extra = const {},
  ]) =>
      _crypto.encrypt(
          {...extra, kPayloadFormatKey: 2, 'title': title, 'body': body});

  /// A server copy is stored as received: adding the marker here would make
  /// a 1.7.0–1.7.4 app's later removal of a folder/tag look like an old
  /// app's drop, and `SyncService` would undo it.
  Future<({Uint8List ciphertext, Uint8List nonce})> _encryptRemote(
    String title,
    String body,
    Map<String, dynamic> extra,
  ) =>
      _crypto.encrypt({...extra, 'title': title, 'body': body});

  /// All non-deleted notes (active + archived), for one-shot bulk export.
  /// Trashed notes are excluded — exporting content on its way out feels
  /// wrong as a default.
  Future<List<NoteRow>> getAllForExport() async {
    final rows =
        await (_db.select(_db.notes)..where((t) => t.deleted.equals(false))).get();
    return _decryptAll(rows);
  }

  /// Live list of non-deleted, non-archived notes: pinned first, then most
  /// recently edited. Drift re-emits automatically whenever the table changes.
  Stream<List<NoteRow>> watchNotes() {
    return (_db.select(_db.notes)
          ..where((t) => t.deleted.equals(false) & t.archived.equals(false))
          ..orderBy([
            (t) => OrderingTerm(expression: t.pinned, mode: OrderingMode.desc),
            (t) =>
                OrderingTerm(expression: t.updatedAt, mode: OrderingMode.desc),
          ]))
        .watch()
        .asyncMap(_decryptAll);
  }

  /// Live list of archived notes, most recently edited first.
  Stream<List<NoteRow>> watchArchive() {
    return (_db.select(_db.notes)
          ..where((t) => t.archived.equals(true) & t.deleted.equals(false))
          ..orderBy([
            (t) =>
                OrderingTerm(expression: t.updatedAt, mode: OrderingMode.desc),
          ]))
        .watch()
        .asyncMap(_decryptAll);
  }

  /// Moves a note to the archive. Reversible via [unarchiveNote].
  Future<void> archiveNote(String id) {
    return (_db.update(_db.notes)..where((t) => t.id.equals(id))).write(
      const NotesCompanion(
        archived: Value(true),
        dirty: Value(true),
      ),
    );
  }

  /// Restores a note from the archive back to the main list.
  Future<void> unarchiveNote(String id) {
    return (_db.update(_db.notes)..where((t) => t.id.equals(id))).write(
      const NotesCompanion(
        archived: Value(false),
        dirty: Value(true),
      ),
    );
  }

  Stream<NoteRow?> watchNote(String id) {
    return (_db.select(_db.notes)..where((t) => t.id.equals(id)))
        .watchSingleOrNull()
        .asyncMap((row) => row == null ? null : _decrypt(row));
  }

  Future<NoteRow?> getNote(String id) async {
    final row = await (_db.select(_db.notes)..where((t) => t.id.equals(id)))
        .getSingleOrNull();
    return row == null ? null : _decrypt(row);
  }

  /// Creates a blank note and returns its id.
  Future<String> createNote() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final id = _uuid.v4();
    final enc = await _encryptContent('', '');
    await _db.into(_db.notes).insert(
          NotesCompanion.insert(
            id: id,
            contentCiphertext: Value(enc.ciphertext),
            contentNonce: Value(enc.nonce),
            createdAt: now,
            updatedAt: now,
          ),
        );
    return id;
  }

  Future<void> updateContent(
    String id, {
    String? title,
    String? body,
    bool? pinned,
    String? color,
  }) async {
    // title/body share one ciphertext blob, so a change to either requires
    // re-encrypting the full current pair — fetch it first when needed.
    final textChanged = title != null || body != null;
    Value<Uint8List> contentCiphertext = const Value.absent();
    Value<Uint8List> contentNonce = const Value.absent();
    if (body != null) body = await _claimAttachments(id, body);
    if (textChanged) {
      final current = await getNote(id);
      final enc = await _encryptContent(
        title ?? current?.title ?? '',
        body ?? current?.body ?? '',
        current?.extra ?? const {},
      );
      contentCiphertext = Value(enc.ciphertext);
      contentNonce = Value(enc.nonce);
    }

    // Only bump updatedAt (which drives sort order) when text changes.
    // Color and pin changes are synced via dirty=true but don't reorder notes.
    await (_db.update(_db.notes)..where((t) => t.id.equals(id))).write(
      NotesCompanion(
        contentCiphertext: contentCiphertext,
        contentNonce: contentNonce,
        pinned: pinned == null ? const Value.absent() : Value(pinned),
        color: color == null ? const Value.absent() : Value(color),
        updatedAt: textChanged
            ? Value(DateTime.now().millisecondsSinceEpoch)
            : const Value.absent(),
        dirty: const Value(true),
      ),
    );
  }

  /// Moves a note into [folder] ('' = no folder).
  Future<void> setFolder(String id, String folder) =>
      _setExtra(id, 'folder', folder.trim());

  /// Replaces a note's tags; see [normaliseTags].
  Future<void> setTags(String id, Iterable<String> tags) =>
      _setExtra(id, 'tags', normaliseTags(tags));

  /// Sets a note's paper style by name ('' = plain).
  Future<void> setPaper(String id, String paper) =>
      _setExtra(id, 'paper', paper);

  /// Re-encrypts the content blob with [key] set (or removed when empty).
  /// Like pin/color, this doesn't bump updatedAt, so it doesn't reorder.
  Future<void> _setExtra(String id, String key, Object value) async {
    final current = await getNote(id);
    if (current == null) return;
    final extra = Map.of(current.extra);
    final empty = value is String ? value.isEmpty : (value as List).isEmpty;
    empty ? extra.remove(key) : extra[key] = value;
    final enc = await _encryptContent(current.title, current.body, extra);
    await (_db.update(_db.notes)..where((t) => t.id.equals(id))).write(
      NotesCompanion(
        contentCiphertext: Value(enc.ciphertext),
        contentNonce: Value(enc.nonce),
        dirty: const Value(true),
      ),
    );
  }

  /// Sets or clears a note's self-destruct timestamp (ms since epoch; null
  /// disables it). Enforcement happens client-side via [sweepExpiredNotes].
  Future<void> setExpiry(String id, int? expiresAt) {
    return (_db.update(_db.notes)..where((t) => t.id.equals(id))).write(
      NotesCompanion(
        expiresAt: Value(expiresAt),
        dirty: const Value(true),
      ),
    );
  }

  /// Tombstones any non-deleted note whose [Notes.expiresAt] has passed, using
  /// the same soft-delete path as a manual trash delete so the deletion
  /// propagates to other devices normally.
  Future<void> sweepExpiredNotes() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final expired = await (_db.select(_db.notes)
          ..where((t) =>
              t.deleted.equals(false) &
              t.expiresAt.isNotNull() &
              t.expiresAt.isSmallerOrEqualValue(now)))
        .get();
    for (final note in expired) {
      await deleteNote(note.id);
    }
  }

  /// Permanently deletes notes that have sat in the trash longer than
  /// [retention], through the same path as the user's "Delete permanently"
  /// ([markForPurge]) so the purge propagates to other devices via the server.
  /// A note's trash age is its `updatedAt`, which is stamped when it is
  /// trashed (locally, or from the server's tombstone) and doesn't change
  /// while it stays there.
  Future<void> sweepTrash({Duration retention = trashRetention}) async {
    final graceUntil = _trashGraceUntil;
    if (graceUntil != null && DateTime.now().isBefore(graceUntil)) return;
    final cutoff = DateTime.now().subtract(retention).millisecondsSinceEpoch;
    final stale = await (_db.select(_db.notes)
          ..where((t) =>
              t.deleted.equals(true) &
              t.purged.equals(false) &
              t.updatedAt.isSmallerOrEqualValue(cutoff)))
        .get();
    for (final note in stale) {
      await markForPurge(note.id);
    }
  }

  DateTime? _trashGraceUntil;

  /// End of the one-time [trashPurgeGrace] window, or null if
  /// [ensureTrashGrace] hasn't run. Until then [sweepTrash] purges nothing,
  /// and a trashed note's effective deadline is no earlier than this.
  DateTime? get trashGraceUntil => _trashGraceUntil;

  /// Starts the grace window the first time it's called on this install and
  /// loads it on later runs. Call once at startup, before [startSweeps].
  Future<void> ensureTrashGrace() async {
    final stored = int.tryParse(await kvGet(_kvTrashGraceUntil) ?? '');
    if (stored != null) {
      _trashGraceUntil = DateTime.fromMillisecondsSinceEpoch(stored);
      return;
    }
    final untilMs = DateTime.now().add(trashPurgeGrace).millisecondsSinceEpoch;
    await kvSet(_kvTrashGraceUntil, untilMs.toString());
    _trashGraceUntil = DateTime.fromMillisecondsSinceEpoch(untilMs);
  }

  /// Starts the periodic client-side housekeeping: tombstones expired
  /// (self-destructing) notes and purges notes that outlived their time in
  /// the trash. Runs once immediately, then every [period]. Call once at app
  /// startup; the timer lives for the app's lifetime.
  void startSweeps({Duration period = const Duration(minutes: 1)}) {
    _sweepTimer?.cancel();
    Future<void> sweep() async {
      await sweepExpiredNotes();
      await sweepTrash();
    }

    sweep();
    _sweepTimer = Timer.periodic(period, (_) => sweep());
  }

  /// Live list of trashed (soft-deleted) notes, most recently deleted first.
  /// Excludes pending-purge notes (purged=true) so they vanish from the UI
  /// the moment the user permanently deletes them, even before the next sync.
  Stream<List<NoteRow>> watchTrash() {
    return (_db.select(_db.notes)
          ..where((t) => t.deleted.equals(true) & t.purged.equals(false))
          ..orderBy([
            (t) =>
                OrderingTerm(expression: t.updatedAt, mode: OrderingMode.desc),
          ]))
        .watch()
        .asyncMap(_decryptAll);
  }

  /// Restores a trashed note back to the active list.
  Future<void> restoreNote(String id) {
    return (_db.update(_db.notes)..where((t) => t.id.equals(id))).write(
      NotesCompanion(
        deleted: const Value(false),
        updatedAt: Value(DateTime.now().millisecondsSinceEpoch),
        dirty: const Value(true),
      ),
    );
  }

  /// Marks a note for permanent deletion. Keeps the row (purged=true, dirty=true)
  /// so the next sync can push the purge to the server and propagate it to all
  /// other devices before the local row is hard-deleted.
  Future<void> markForPurge(String id) {
    return (_db.update(_db.notes)..where((t) => t.id.equals(id))).write(
      const NotesCompanion(
        purged: Value(true),
        dirty: Value(true),
      ),
    );
  }

  /// Marks every trashed note for purge — triggers sync propagation to all devices.
  Future<void> emptyTrash() async {
    final trashed = await watchTrash().first;
    for (final note in trashed) {
      await markForPurge(note.id);
    }
  }

  /// Soft-deletes (tombstone) so the deletion can propagate once sync lands.
  Future<void> deleteNote(String id) async {
    await (_db.update(_db.notes)..where((t) => t.id.equals(id))).write(
      NotesCompanion(
        deleted: const Value(true),
        updatedAt: Value(DateTime.now().millisecondsSinceEpoch),
        dirty: const Value(true),
      ),
    );
  }

  // ---- Sync support --------------------------------------------------------

  /// Notes with un-pushed local edits.
  Future<List<NoteRow>> dirtyNotes() async {
    final rows = await (_db.select(_db.notes)..where((t) => t.dirty.equals(true))).get();
    return _decryptAll(rows);
  }

  /// Hard-removes a row (used for deleting a note that never reached the
  /// server, so there is nothing to tombstone remotely).
  Future<void> purge(String id) {
    return (_db.delete(_db.notes)..where((t) => t.id.equals(id))).go();
  }

  /// Records that a local note was accepted by the server at [rev]/[seq].
  Future<void> markSynced(String id, {required int rev, required int seq}) {
    return (_db.update(_db.notes)..where((t) => t.id.equals(id))).write(
      NotesCompanion(
        rev: Value(rev),
        seq: Value(seq),
        dirty: const Value(false),
      ),
    );
  }

  /// Marks a locally-known note as tombstoned by the server without touching
  /// the local title/body, so the trash page can still display them.
  Future<void> applyTombstone(
    String id, {
    required int rev,
    required int seq,
    required int updatedAt,
  }) {
    return (_db.update(_db.notes)..where((t) => t.id.equals(id))).write(
      NotesCompanion(
        deleted: const Value(true),
        rev: Value(rev),
        seq: Value(seq),
        updatedAt: Value(updatedAt),
        dirty: const Value(false),
      ),
    );
  }

  /// Upserts a note received (and decrypted) from the server. Marks it clean
  /// since it now matches the server exactly, unless [dirty] (the caller
  /// changed it and wants the result pushed back).
  Future<void> applyRemote({
    required String id,
    required String title,
    required String body,
    required bool pinned,
    required String color,
    required int createdAt,
    required int updatedAt,
    required int rev,
    required int seq,
    required bool deleted,
    bool archived = false,
    int? expiresAt,
    Map<String, dynamic> extra = const {},
    bool dirty = false,
  }) async {
    final enc = await _encryptRemote(title, body, extra);
    await _db.into(_db.notes).insertOnConflictUpdate(
          NotesCompanion.insert(
            id: id,
            contentCiphertext: Value(enc.ciphertext),
            contentNonce: Value(enc.nonce),
            pinned: Value(pinned),
            color: Value(color),
            createdAt: createdAt,
            updatedAt: updatedAt,
            rev: Value(rev),
            seq: Value(seq),
            deleted: Value(deleted),
            archived: Value(archived),
            expiresAt: Value(expiresAt),
            dirty: Value(dirty),
          ),
        );
  }

  // ---- Key/value sync state ------------------------------------------------

  Future<String?> kvGet(String key) async {
    final row = await (_db.select(_db.syncKv)..where((t) => t.key.equals(key)))
        .getSingleOrNull();
    return row?.value;
  }

  Future<void> kvSet(String key, String value) {
    return _db.into(_db.syncKv).insertOnConflictUpdate(
          SyncKvCompanion.insert(key: key, value: value),
        );
  }

  Future<void> kvDelete(String key) {
    return (_db.delete(_db.syncKv)..where((t) => t.key.equals(key))).go();
  }
}
