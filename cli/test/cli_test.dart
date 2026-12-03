import 'dart:convert';
import 'dart:io';

import 'package:librenotes_cli/librenotes_cli.dart';
import 'package:notally_crypto/notally_crypto.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late String dbPath;
  late List<int> key;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('lnotes_test');
    dbPath = '${dir.path}/notally.sqlite';
    final crypto = await NoteCrypto.generateLocal();
    key = await crypto.extractDekBytes();
    final db = sqlite3.open(dbPath);
    // The app's notes table at schema 7 (see clients/app/lib/data/database.dart).
    db.execute('''
      CREATE TABLE notes (id TEXT PRIMARY KEY, content_ciphertext BLOB,
        content_nonce BLOB, pinned INTEGER, color TEXT, created_at INTEGER,
        updated_at INTEGER, rev INTEGER, seq INTEGER, deleted INTEGER,
        purged INTEGER, dirty INTEGER, archived INTEGER, expires_at INTEGER);
      PRAGMA user_version = 7;
    ''');
    Future<void> add(
      String id,
      Map<String, dynamic> payload, {
      int updated = 1,
      bool pinned = false,
      bool deleted = false,
      bool purged = false,
      bool archived = false,
      int? expiresAt,
    }) async {
      final enc = await crypto.encrypt(payload);
      db.execute('INSERT INTO notes VALUES (?,?,?,?,?,?,?,0,0,?,?,0,?,?)', [
        id,
        enc.ciphertext,
        enc.nonce,
        pinned ? 1 : 0,
        '#2a2a2a',
        0,
        updated,
        deleted ? 1 : 0,
        purged ? 1 : 0,
        archived ? 1 : 0,
        expiresAt,
      ]);
    }

    await add('aaaa1111', {
      'title': 'Groceries',
      'body': 'milk\neggs',
      'folder': 'Home',
      'tags': ['shop'],
      'fmt': 2,
    }, updated: 3);
    await add(
      'bbbb2222',
      {'title': '', 'body': '\n first line\nmore'},
      updated: 2,
      pinned: true,
    );
    await add('cccc3333', {'title': 'Old', 'body': 'x'}, archived: true);
    await add('dddd4444', {'title': 'Gone', 'body': 'y'}, deleted: true);
    await add('eeee5555', {'title': 'Purged', 'body': 'z'}, purged: true);
    await add('ffff6666', {'title': 'Boom', 'body': 'secret'}, expiresAt: 1);
    db.dispose();
  });

  tearDown(() => dir.delete(recursive: true));

  Future<(int, String, String)> lnotes(List<String> args) async {
    final out = StringBuffer(), err = StringBuffer();
    final code = await run(
      [...args, '--db', dbPath],
      out: out.writeln,
      err: err.writeln,
      readKey: () async => key,
    );
    return (code, out.toString(), err.toString());
  }

  test('list: active notes, pinned first, labels and metadata', () async {
    final (code, out, _) = await lnotes(['list']);
    expect(code, 0);
    final lines = out.trim().split('\n');
    expect(lines, hasLength(2));
    expect(lines[0], contains('* first line'));
    expect(
      lines[1],
      allOf(contains('Groceries'), contains('[Home]'), contains('#shop')),
    );
  });

  test('filters: archived, trash (incl. expired), all, folder, tag', () async {
    Future<List<String>> ids(List<String> a) async {
      final (_, out, _) = await lnotes([...a, '--json']);
      return (jsonDecode(out) as List).map((n) => n['id'] as String).toList()
        ..sort();
    }

    expect(await ids(['list', '--archived']), ['cccc3333']);
    expect(await ids(['list', '--trash']), ['dddd4444', 'ffff6666']);
    expect(await ids(['list', '--all']), hasLength(5)); // never the purged one
    expect(await ids(['list', '--folder', 'home']), ['aaaa1111']);
    expect(await ids(['list', '--tag=SHOP']), ['aaaa1111']);
    expect(await ids(['search', 'EGGS']), ['aaaa1111']);
    expect(await ids(['search', 'secret']), isEmpty); // expired = trashed
  });

  test('show by id prefix and by title; json carries metadata', () async {
    var (code, out, _) = await lnotes(['show', 'aaaa']);
    expect(code, 0);
    expect(
      out,
      allOf(
        contains('# Groceries'),
        contains('folder:   Home'),
        contains('milk\neggs'),
      ),
    );
    (code, out, _) = await lnotes(['show', 'groceries', '--json']);
    final j = jsonDecode(out) as Map;
    expect(j['tags'], ['shop']);
    expect(j.containsKey('fmt'), isFalse);
    (code, _, _) = await lnotes(['show', 'nope']);
    expect(code, 1);
  });

  test('refuses a newer schema and a wrong key', () async {
    final db = sqlite3.open(dbPath)..execute('PRAGMA user_version = 8');
    db.dispose();
    var (code, _, err) = await lnotes(['list']);
    expect(code, 1);
    expect(err, contains('newer LibreNotes'));

    sqlite3.open(dbPath)
      ..execute('PRAGMA user_version = 7')
      ..dispose();
    key = await (await NoteCrypto.generateLocal()).extractDekBytes();
    (code, _, err) = await lnotes(['list']);
    expect(code, 1);
    expect(err, contains("Couldn't decrypt"));
  });

  test('usage errors exit 2', () async {
    expect((await lnotes(['frobnicate'])).$1, 2);
    expect((await lnotes(['show'])).$1, 2);
    expect((await lnotes(['list', '--trash', '--all'])).$1, 2);
  });
}
