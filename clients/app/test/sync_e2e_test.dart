import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;

import 'package:notally_core/notally_core.dart';
import 'package:notally_server/api.dart';
import 'package:notally_server/db.dart';

import 'package:librenotes/data/database.dart';
import 'package:librenotes/data/notes_repository.dart';
import 'package:librenotes/sync/note_crypto.dart';
import 'package:librenotes/sync/sync_api.dart';
import 'package:librenotes/sync/sync_service.dart';

/// End-to-end sync test. Boots the *real* shelf server in-process (SQLite
/// `:memory:`, ephemeral port) and drives two independent [SyncService]
/// instances — two "devices", each with its own in-memory Drift store — through
/// the full encrypted round-trip: push, delta-pull, conflict, and tombstone.
///
/// This stands in for the manual two-device LAN check: every layer is exercised
/// for real (HTTP, the server's rev/seq logic, Argon2id + XChaCha20-Poly1305),
/// and the server only ever sees ciphertext.
void main() {
  late NotesDb serverDb;
  late HttpServer server;
  late String baseUrl;
  const token = 'test-token';
  const passphrase = 'correct horse battery staple';

  /// One simulated device: a fresh local store + repo + sync engine.
  late _Device dev1;
  late _Device dev2;

  setUp(() async {
    // The two devices each open their own in-memory store; that's intentional,
    // so silence drift's "multiple databases" heuristic warning.
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

    serverDb = NotesDb.open(':memory:');
    server = await shelf_io.serve(buildApi(serverDb, token), 'localhost', 0);
    baseUrl = 'http://localhost:${server.port}';

    // dev1 connects first: it bootstraps and uploads the keystore.
    dev1 = await _Device.connect(baseUrl, token, passphrase);
    // dev2 is a "new device": it unlocks the same keystore with the passphrase.
    dev2 = await _Device.connect(baseUrl, token, passphrase);
  });

  tearDown(() async {
    await dev1.dispose();
    await dev2.dispose();
    await server.close(force: true);
    serverDb.close();
  });

  test('a note created on one device shows up decrypted on the other', () async {
    final id = await dev1.write(title: 'Groceries', body: 'milk, eggs');
    await dev1.sync.syncNow();

    // Server stores ciphertext only — the plaintext must not be on the wire.
    final stored = serverDb.getNote(id)!;
    expect(stored.deleted, isFalse);
    expect(String.fromCharCodes(stored.ciphertext).contains('Groceries'),
        isFalse);

    await dev2.sync.syncNow();
    final pulled = await dev2.repo.getNote(id);
    expect(pulled, isNotNull);
    expect(pulled!.title, 'Groceries');
    expect(pulled.body, 'milk, eggs');
    expect(pulled.dirty, isFalse);
    expect(pulled.rev, 1);
  });

  test('divergent edits raise a conflict; keepLocal makes our version win',
      () async {
    final id = await dev1.write(title: 'Plan', body: 'v1');
    await dev1.sync.syncNow();
    await dev2.sync.syncNow(); // both now hold rev 1

    // Edit on both devices before either re-syncs.
    await dev1.repo.updateContent(id, body: 'dev1 edit');
    await dev2.repo.updateContent(id, body: 'dev2 edit');

    // dev1 pushes first and wins the rev bump.
    await dev1.sync.syncNow();
    expect(dev1.sync.conflicts.value, isEmpty);

    // dev2 pulls dev1's change while holding its own dirty edit -> conflict.
    await dev2.sync.syncNow();
    expect(dev2.sync.conflicts.value, hasLength(1));
    final conflict = dev2.sync.conflicts.value.single;
    expect(conflict.id, id);
    expect(conflict.local.body, 'dev2 edit'); // our side
    expect(conflict.remote.body, 'dev1 edit'); // the server's side

    // Resolve in favour of the local edit.
    await dev2.sync.keepLocal(id);
    expect(dev2.sync.conflicts.value, isEmpty);

    // dev1 pulls and converges on dev2's resolved version.
    await dev1.sync.syncNow();
    final onDev1 = await dev1.repo.getNote(id);
    expect(onDev1!.body, 'dev2 edit');
    expect(onDev1.dirty, isFalse);
  });

  test('keepRemote discards the local edit and adopts the server version',
      () async {
    final id = await dev1.write(title: 'Notes', body: 'base');
    await dev1.sync.syncNow();
    await dev2.sync.syncNow();

    await dev1.repo.updateContent(id, body: 'from dev1');
    await dev2.repo.updateContent(id, body: 'from dev2');

    await dev1.sync.syncNow();
    await dev2.sync.syncNow();
    expect(dev2.sync.conflicts.value, hasLength(1));

    await dev2.sync.keepRemote(id);
    expect(dev2.sync.conflicts.value, isEmpty);

    final resolved = await dev2.repo.getNote(id);
    expect(resolved!.body, 'from dev1'); // server (dev1) version won
    expect(resolved.dirty, isFalse);
  });

  group('version mismatch', () {
    // Helper: start a shelf server that wraps the real API but stamps every
    // response with a controllable version header.
    Future<(HttpServer, String)> spoofedServer(String Function() version) async {
      final srv = await shelf_io.serve(
        const Pipeline()
            .addMiddleware((inner) => (req) async {
                  final resp = await inner(req);
                  return resp.change(
                      headers: {'x-librenotes-api-version': version()});
                })
            .addHandler(buildApi(serverDb, token)),
        'localhost',
        0,
      );
      return (srv, 'http://localhost:${srv.port}');
    }

    test('version mismatch on connect sets error state and rethrows', () async {
      final (srv, url) = await spoofedServer(() => '2');
      addTearDown(() async => srv.close(force: true));

      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final repo = NotesRepository(db, await NoteCrypto.generateLocal());
      final sync = SyncService(repo);
      addTearDown(() async {
        sync.dispose();
        await db.close();
      });

      await sync.init();
      await expectLater(
        sync.connect(baseUrl: url, token: token, passphrase: passphrase),
        throwsA(isA<VersionMismatchException>()),
      );
      expect(sync.status.value.state, SyncState.error);
      expect(sync.status.value.message, contains('Server API v2'));
    });

    test('version mismatch discovered mid-session sets error state', () async {
      var ver = '1'; // start at 1 so the initial connect succeeds
      final (srv, url) = await spoofedServer(() => ver);
      addTearDown(() async => srv.close(force: true));

      final dev = await _Device.connect(url, token, passphrase);
      addTearDown(() async => dev.dispose());
      expect(dev.sync.status.value.state, SyncState.ok);

      // Simulate the server being upgraded to a newer API.
      ver = '2';
      await dev.sync.syncNow();

      expect(dev.sync.status.value.state, SyncState.error);
      expect(dev.sync.status.value.message, contains('Server API v2'));
      // Still tells the user how stale the device is.
      expect(dev.sync.status.value.lastSyncedAt, isNotNull);
    });
  });

  test('a newer server feature level shows a dismissible notice and never '
      'blocks sync', () async {
    var level = '${SyncApi.featureLevel + 1}';
    final srv = await shelf_io.serve(
      (Request r) async => (await buildApi(serverDb, token)(r))
          .change(headers: {'x-librenotes-feature-level': level}),
      'localhost',
      0,
    );
    addTearDown(() => srv.close(force: true));
    final dev =
        await _Device.connect('http://localhost:${srv.port}', token, passphrase);
    addTearDown(dev.dispose);

    expect(dev.sync.status.value.state, SyncState.ok);
    expect(dev.sync.updateNotice.value, SyncApi.featureLevel + 1);

    await dev.sync.dismissUpdateNotice();
    await dev.sync.syncNow();
    expect(dev.sync.updateNotice.value, isNull, reason: 'dismissal sticks');

    level = '${SyncApi.featureLevel + 2}';
    await dev.sync.syncNow();
    expect(dev.sync.updateNotice.value, SyncApi.featureLevel + 2,
        reason: 'an even newer level shows it again');
  });

  test('no notice when the server is not ahead', () async {
    expect(dev1.sync.updateNotice.value, isNull);
  });

  test('status tracks last-synced time and pending local edits', () async {
    expect(dev1.sync.status.value.lastSyncedAt, isNotNull);
    expect(dev1.sync.pending.value, 0);

    await dev1.write(title: 'Draft', body: 'not pushed yet');
    await dev1.sync.refreshPending();
    expect(dev1.sync.pending.value, 1);

    await dev1.sync.syncNow();
    expect(dev1.sync.pending.value, 0);
    expect(dev1.sync.status.value.state, SyncState.ok);
  });

  test('going offline keeps the last-synced time and the pending count',
      () async {
    await dev1.sync.syncNow();
    final syncedAt = dev1.sync.status.value.lastSyncedAt!;

    await server.close(force: true);
    await dev1.write(title: 'Offline edit', body: 'x');
    await dev1.sync.syncNow();

    expect(dev1.sync.status.value.state, SyncState.offline);
    expect(dev1.sync.status.value.lastSyncedAt, syncedAt);
    expect(dev1.sync.pending.value, 1);
  });

  test('payload keys from a newer client survive an edit on this one',
      () async {
    final id = await dev1.write(title: 'Plan', body: 'v1');
    await dev1.sync.syncNow();

    // A "newer client" rewrites the note with a field this build doesn't know.
    final crypto = dev1.repo.crypto;
    final api = SyncApi(baseUrl: baseUrl, token: token);
    final enc = await crypto.encrypt(
        {'title': 'Plan', 'body': 'v2', 'folder': 'Work', 'tags': ['a', 'b']});
    await api.push(id,
        PushRequest(ciphertext: enc.ciphertext, nonce: enc.nonce, baseRev: 1));
    api.close();

    await dev2.sync.syncNow();
    await dev2.repo.updateContent(id, body: 'v3');
    await dev2.sync.syncNow();

    final stored = serverDb.getNote(id)!;
    final payload = await crypto.decrypt(stored.ciphertext, stored.nonce);
    expect(payload['body'], 'v3');
    expect(payload['folder'], 'Work');
    expect(payload['tags'], ['a', 'b']);
  });

  test('folder and tags set on one device reach the other', () async {
    final id = await dev1.write(title: 'Trip', body: 'pack');
    await dev1.repo.setFolder(id, 'Travel');
    await dev1.repo.setTags(id, ['summer', 'todo']);
    await dev1.sync.syncNow();

    await dev2.sync.syncNow();
    final n = (await dev2.repo.getNote(id))!;
    expect(n.folder, 'Travel');
    expect(n.tags, ['summer', 'todo']);
  });

  group('an edit from an app older than 1.7.0', () {
    /// Pushes [body] the way a pre-1.7.0 app does: only the fields it knows,
    /// so folder, tags, paper and the format marker are gone.
    Future<void> legacyEdit(String id, String body, int baseRev) async {
      final api = SyncApi(baseUrl: baseUrl, token: token);
      final enc = await dev1.repo.crypto.encrypt({
        'title': 'Trip', 'body': body, 'pinned': false,
        'color': '#2a2a2a', 'archived': false,
      });
      await api.push(id, PushRequest(
          ciphertext: enc.ciphertext, nonce: enc.nonce, baseRev: baseRev));
      api.close();
    }

    Future<String> styledNote() async {
      final id = await dev1.write(title: 'Trip', body: 'pack');
      await dev1.repo.setFolder(id, 'Travel');
      await dev1.repo.setTags(id, ['summer']);
      await dev1.repo.setPaper(id, 'lines');
      await dev1.sync.syncNow(); // rev 1
      return id;
    }

    test('keeps its text but not the loss of folder, tags and paper',
        () async {
      final id = await styledNote();
      await legacyEdit(id, 'pack sunscreen', 1); // rev 2

      await dev1.sync.syncNow(); // pulls rev 2, repairs, pushes rev 3
      final n = (await dev1.repo.getNote(id))!;
      expect(n.body, 'pack sunscreen');
      expect((n.folder, n.paper), ('Travel', 'lines'));
      expect(n.tags, ['summer']);
      expect(n.dirty, isFalse);
      expect(n.rev, 3);

      // A device that never saw the note gets the repaired version.
      await dev2.sync.syncNow();
      final m = (await dev2.repo.getNote(id))!;
      expect((m.body, m.folder, m.paper), ('pack sunscreen', 'Travel', 'lines'));
    });

    test('two devices repairing at once agree without a conflict', () async {
      final id = await styledNote();
      await dev2.sync.syncNow(); // both hold rev 1
      await legacyEdit(id, 'pack hats', 1);

      await dev1.sync.syncNow();
      await dev2.sync.syncNow(); // its repair loses the race to dev1's
      expect(dev2.sync.conflicts.value, isEmpty);
      final m = (await dev2.repo.getNote(id))!;
      expect((m.body, m.paper, m.dirty), ('pack hats', 'lines', false));
    });

    test('a 1.7.x app removing a tag is not undone', () async {
      final id = await styledNote();
      // 1.7.x keeps unknown keys, the marker included, so its edits count.
      final api = SyncApi(baseUrl: baseUrl, token: token);
      final crypto = dev1.repo.crypto;
      final stored = serverDb.getNote(id)!;
      final p = await crypto.decrypt(stored.ciphertext, stored.nonce);
      final enc = await crypto.encrypt({...p}..remove('tags'));
      await api.push(id, PushRequest(
          ciphertext: enc.ciphertext, nonce: enc.nonce, baseRev: 1));
      api.close();

      await dev1.sync.syncNow();
      final n = (await dev1.repo.getNote(id))!;
      expect(n.tags, isEmpty);
      expect((n.paper, n.dirty), ('lines', false));
    });

    test('a 1.7.x app removing a tag from its own note is not undone',
        () async {
      // Written by a 1.7.0–1.7.4 app: tags, but no marker anywhere.
      Future<void> push(Map<String, dynamic> p, int baseRev) async {
        final api = SyncApi(baseUrl: baseUrl, token: token);
        final enc = await dev1.repo.crypto.encrypt(p);
        await api.push('n17', PushRequest(
            ciphertext: enc.ciphertext, nonce: enc.nonce, baseRev: baseRev));
        api.close();
      }

      final base = {'title': 'Old', 'body': 'x', 'pinned': false,
          'color': '#2a2a2a', 'archived': false};
      await push({...base, 'tags': ['a']}, 0);
      await dev1.sync.syncNow();
      expect((await dev1.repo.getNote('n17'))!.tags, ['a']);

      await push(base, 1); // that app clears the tags
      await dev1.sync.syncNow();
      final n = (await dev1.repo.getNote('n17'))!;
      expect(n.tags, isEmpty);
      expect(n.dirty, isFalse);
    });
  });

  test('an image travels encrypted; purging its note removes it from the '
      'server but not from the other device', () async {
    final img = Uint8List.fromList(List.generate(500, (i) => i % 251));
    final id = await dev1.repo.createNote();
    final att = await dev1.repo.addImage(id, img, 'png');
    await dev1.repo.updateContent(id, body: '![](attachment:$att)');
    await dev1.sync.syncNow();

    final stored = serverDb.getAttachment(att)!;
    expect(stored, isNot(contains(img)), reason: 'server sees ciphertext');

    await dev2.sync.syncNow();
    expect(await dev2.repo.loadImage(att, id), img);

    await dev1.repo.deleteNote(id);
    await dev1.repo.markForPurge(id);
    await dev1.sync.syncNow();
    expect(serverDb.getAttachment(att), isNull);

    await dev2.sync.syncNow();
    expect(await dev2.repo.getNote(id), isNull);
    expect(await dev2.repo.loadImage(att, id), img, reason: 'local copy kept');
  });

  test('a server without image support still syncs notes; images wait',
      () async {
    // Simulates a pre-images server: /attachments is an unknown route.
    final old = await shelf_io.serve(
      (Request r) => r.url.path.startsWith('attachments')
          ? Response.notFound('Route not found')
          : buildApi(serverDb, token)(r),
      'localhost',
      0,
    );
    addTearDown(() => old.close(force: true));
    final dev = await _Device.connect(
        'http://localhost:${old.port}', token, passphrase);
    addTearDown(dev.dispose);

    final id = await dev.repo.createNote();
    final att = await dev.repo.addImage(id, Uint8List.fromList([9]), 'png');
    await dev.repo.updateContent(id, body: '![](attachment:$att)');
    await dev.sync.syncNow();

    expect(dev.sync.status.value.state, SyncState.ok);
    expect((await dev.repo.getNote(id))!.dirty, isFalse);
    expect((await dev.repo.pendingAttachments()).map((a) => a.id), [att]);
  });

  test('a pasted image link gets its own copy, so purging the source note '
      'leaves it intact', () async {
    final img = Uint8List.fromList([1, 2, 3, 4]);
    final a = await dev1.repo.createNote();
    final att = await dev1.repo.addImage(a, img, 'png');
    await dev1.repo.updateContent(a, body: '![](attachment:$att)');
    final b = await dev1.repo.createNote();
    await dev1.repo.updateContent(b, body: 'see ![](attachment:$att)');

    final bodyB = (await dev1.repo.getNote(b))!.body;
    final copy = attachmentLinkPattern.firstMatch(bodyB)!.group(1)!;
    expect(copy, isNot(att));
    await dev1.sync.syncNow();

    await dev1.repo.deleteNote(a);
    await dev1.repo.markForPurge(a);
    await dev1.sync.syncNow();
    expect(serverDb.getAttachment(att), isNull);
    expect(serverDb.getAttachment(copy), isNotNull);
    await dev2.sync.syncNow();
    expect(await dev2.repo.loadImage(copy, b), img);
  });

  test('a delete on one device propagates as a tombstone to the other',
      () async {
    final id = await dev1.write(title: 'Temp', body: 'throwaway');
    await dev1.sync.syncNow();
    await dev2.sync.syncNow();
    expect((await dev2.repo.getNote(id))!.deleted, isFalse);

    await dev1.repo.deleteNote(id);
    await dev1.sync.syncNow();
    expect(serverDb.getNote(id)!.deleted, isTrue);

    await dev2.sync.syncNow();
    final gone = await dev2.repo.getNote(id);
    expect(gone, isNotNull);
    expect(gone!.deleted, isTrue); // tombstone present, hidden from the list
  });
}

class _Device {
  _Device(this.db, this.repo, this.sync);

  final AppDatabase db;
  final NotesRepository repo;
  final SyncService sync;

  static Future<_Device> connect(
    String baseUrl,
    String token,
    String passphrase,
  ) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final repo = NotesRepository(db, await NoteCrypto.generateLocal());
    final sync = SyncService(repo);
    await sync.init();
    await sync.connect(baseUrl: baseUrl, token: token, passphrase: passphrase);
    return _Device(db, repo, sync);
  }

  /// Creates a note and sets its content (marking it dirty), returning the id.
  Future<String> write({required String title, required String body}) async {
    final id = await repo.createNote();
    await repo.updateContent(id, title: title, body: body);
    return id;
  }

  Future<void> dispose() async {
    sync.dispose(); // cancels the 15s auto-sync timer + closes the http client
    await db.close();
  }
}
