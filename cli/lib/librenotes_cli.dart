/// librenotes-cli (`lnotes`): read-only access to this machine's LibreNotes
/// notes from the terminal. Opens the desktop app's local database read-only,
/// takes the at-rest key from the system keyring (where the app keeps it), and
/// decrypts with the app's own crypto code. Never writes: no sync, no
/// conflicts, safe while the app is running.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:notally_crypto/notally_crypto.dart';
import 'package:sqlite3/sqlite3.dart';

/// Set at build time (`-DLIBRENOTES_VERSION=x.y.z`) from the app's pubspec.
const version = String.fromEnvironment(
  'LIBRENOTES_VERSION',
  defaultValue: 'dev',
);

/// The app's Drift schema versions this CLI can read. Title/body are encrypted
/// from v6 on. Keep [maxSchema] in step with `AppDatabase.schemaVersion`; a
/// newer database is refused rather than misread.
const minSchema = 6;
const maxSchema = 7;

const appId = 'dev.librenotes.app';

class CliError implements Exception {
  CliError(this.message);
  final String message;
  @override
  String toString() => message;
}

class Note {
  Note({
    required this.id,
    required this.title,
    required this.body,
    required this.pinned,
    required this.archived,
    required this.trashed,
    required this.color,
    required this.createdAt,
    required this.updatedAt,
    required this.expiresAt,
    required this.extra,
  });

  final String id, title, body, color;
  final bool pinned, archived, trashed;
  final int createdAt, updatedAt;
  final int? expiresAt;
  final Map<String, dynamic> extra;

  String get folder => extra['folder'] as String? ?? '';
  List<String> get tags =>
      (extra['tags'] as List?)?.whereType<String>().toList() ?? const [];
  String get paper => extra['paper'] as String? ?? '';

  /// What the app shows on a card: the title, else the first body line.
  String get label {
    if (title.trim().isNotEmpty) return title.trim();
    final line = body
        .split('\n')
        .map((l) => l.trim())
        .firstWhere((l) => l.isNotEmpty, orElse: () => '');
    return line.isEmpty ? '(empty)' : line;
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'body': body,
    'folder': folder,
    'tags': tags,
    'pinned': pinned,
    'archived': archived,
    'trashed': trashed,
    'color': color,
    'paper': paper,
    'createdAt': _iso(createdAt),
    'updatedAt': _iso(updatedAt),
    'expiresAt': expiresAt == null ? null : _iso(expiresAt!),
  };
}

String _iso(int ms) =>
    DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true).toIso8601String();

String _local(int ms) {
  final d = DateTime.fromMillisecondsSinceEpoch(ms);
  String p(int n) => n.toString().padLeft(2, '0');
  return '${d.year}-${p(d.month)}-${p(d.day)} ${p(d.hour)}:${p(d.minute)}';
}

/// `$XDG_DATA_HOME/dev.librenotes.app/notally.sqlite`, where the Linux app
/// keeps it (path_provider's application-support dir).
String defaultDbPath(Map<String, String> env) {
  final data = env['XDG_DATA_HOME']?.isNotEmpty == true
      ? env['XDG_DATA_HOME']!
      : '${env['HOME']}/.local/share';
  return '$data/$appId/notally.sqlite';
}

/// Reads the at-rest key the app stored through flutter_secure_storage, which
/// on Linux is one libsecret item holding a JSON map (`ks.rawDek` = base64).
Future<List<int>> readKeyFromKeyring() async {
  final ProcessResult r;
  try {
    r = await Process.run('secret-tool', [
      'lookup',
      'account',
      '$appId.secureStorage',
    ]);
  } on ProcessException {
    throw CliError(
      "secret-tool not found. Install it (Arch: libsecret, Debian/Ubuntu: "
      "libsecret-tools, openSUSE: secret-tool).",
    );
  }
  final out = (r.stdout as String).trim();
  if (r.exitCode != 0 || out.isEmpty) {
    throw CliError(
      "Couldn't read the LibreNotes key from the system keyring. Open the "
      'LibreNotes app on this machine at least once, and make sure your '
      'keyring is unlocked.',
    );
  }
  final Object? dek;
  try {
    dek = (jsonDecode(out) as Map)['ks.rawDek'];
    if (dek is String) return base64Decode(dek);
  } catch (_) {
    throw CliError("The LibreNotes entry in the system keyring is damaged.");
  }
  throw CliError(
    'The keyring has no LibreNotes note key yet. Open the app once.',
  );
}

/// Every note that isn't permanently deleted. Expired self-destruct notes
/// count as trashed, the same place the app's sweep moves them.
Future<List<Note>> loadNotes(Database db, NoteCrypto crypto) async {
  final schema = db.select('PRAGMA user_version').first.columnAt(0) as int;
  if (schema > maxSchema) {
    throw CliError(
      'This database is from a newer LibreNotes (schema $schema). '
      'Update librenotes-cli to the same version as the app.',
    );
  }
  if (schema < minSchema) {
    throw CliError(
      'This database is from an old LibreNotes (schema $schema). '
      'Open the app once so it can upgrade it.',
    );
  }
  final now = DateTime.now().millisecondsSinceEpoch;
  final rows = db.select(
    'SELECT id, content_ciphertext, content_nonce, pinned, color, created_at, '
    'updated_at, deleted, archived, expires_at FROM notes WHERE purged = 0',
  );
  final notes = <Note>[];
  for (final r in rows) {
    final Map<String, dynamic> p;
    try {
      p = await crypto.decrypt(
        r['content_ciphertext'] as Uint8List,
        r['content_nonce'] as Uint8List,
      );
    } catch (_) {
      throw CliError(
        "Couldn't decrypt note ${r['id']}. The key in the "
        'keyring doesn\'t match this database.',
      );
    }
    final expiresAt = r['expires_at'] as int?;
    notes.add(
      Note(
        id: r['id'] as String,
        title: p['title'] as String? ?? '',
        body: p['body'] as String? ?? '',
        pinned: r['pinned'] == 1,
        archived: r['archived'] == 1,
        trashed: r['deleted'] == 1 || (expiresAt != null && expiresAt <= now),
        color: r['color'] as String,
        createdAt: r['created_at'] as int,
        updatedAt: r['updated_at'] as int,
        expiresAt: expiresAt,
        extra: Map.of(p)
          ..remove('title')
          ..remove('body'),
      ),
    );
  }
  // Same order as the app: pinned first, then most recently edited.
  notes.sort(
    (a, b) => a.pinned != b.pinned
        ? (a.pinned ? -1 : 1)
        : b.updatedAt.compareTo(a.updatedAt),
  );
  return notes;
}

const usage =
    '''
librenotes-cli $version: read your LibreNotes notes from the terminal.

Usage: lnotes <command> [options]

Commands:
  list              List notes (title, date, folder, tags)
  show <id|title>   Print one note: metadata and full markdown body.
                    Accepts a full id, an id prefix, or an exact title.
  search <text>     List notes whose title, body, folder or tags contain text
  help              Show this help
  version           Print the version

Options:
  --json            Machine-readable JSON output (includes note bodies)
  --folder <name>   Only notes in this folder
  --tag <name>      Only notes with this tag
  --archived        Only archived notes
  --trash           Only notes in the trash
  --all             Every note: normal, archived and trashed
  --db <path>       Database to read (default: the app's, under
                    \$XDG_DATA_HOME/dev.librenotes.app/)

Read-only: nothing is ever changed. Needs the LibreNotes app's key in your
system keyring (open the app once on this machine).''';

/// Entry point, returns the exit code (0 ok, 1 error, 2 usage).
/// [readKey] and [env] are injectable for tests.
Future<int> run(
  List<String> args, {
  required void Function(String) out,
  required void Function(String) err,
  Future<List<int>> Function() readKey = readKeyFromKeyring,
  Map<String, String>? env,
}) async {
  final positional = <String>[];
  final flags = <String>{};
  final opts = <String, String>{};
  for (var i = 0; i < args.length; i++) {
    final a = args[i];
    if (a == '-h' || a == '--help') return _ok(out, usage);
    if (a == '--version') return _ok(out, version);
    if (const {'--json', '--archived', '--trash', '--all'}.contains(a)) {
      flags.add(a);
    } else if (const {'--folder', '--tag', '--db'}.contains(a.split('=')[0])) {
      final name = a.split('=')[0];
      final value = a.contains('=')
          ? a.substring(a.indexOf('=') + 1)
          : (++i < args.length ? args[i] : null);
      if (value == null) return _usage(err, '$name needs a value');
      opts[name] = value;
    } else if (a.startsWith('-')) {
      return _usage(err, 'unknown option $a');
    } else {
      positional.add(a);
    }
  }
  if (positional.isEmpty) return _ok(out, usage);
  final command = positional.first;
  final rest = positional.skip(1).join(' ');
  switch (command) {
    case 'help':
      return _ok(out, usage);
    case 'version':
      return _ok(out, version);
    case 'list':
    case 'show':
    case 'search':
      break;
    default:
      return _usage(err, 'unknown command $command');
  }
  if (command != 'list' && rest.isEmpty) {
    return _usage(
      err,
      '$command needs ${command == 'show' ? 'an id or title' : 'text to search for'}',
    );
  }
  if ([
        flags.contains('--archived'),
        flags.contains('--trash'),
        flags.contains('--all'),
      ].where((f) => f).length >
      1) {
    return _usage(err, 'use only one of --archived, --trash, --all');
  }

  final path = opts['--db'] ?? defaultDbPath(env ?? Platform.environment);
  if (!File(path).existsSync()) {
    err(
      'No LibreNotes database at $path. Open the app once on this '
      'machine, or pass --db.',
    );
    return 1;
  }
  Database? db;
  try {
    db = sqlite3.open(path, mode: OpenMode.readOnly);
    final notes = await loadNotes(db, NoteCrypto.fromDek(await readKey()));
    final json = flags.contains('--json');

    if (command == 'show') return _show(notes, rest, json, out, err);

    var shown = notes.where((n) {
      if (flags.contains('--all')) return true;
      if (flags.contains('--trash')) return n.trashed;
      if (flags.contains('--archived')) return n.archived && !n.trashed;
      return !n.archived && !n.trashed;
    });
    final folder = opts['--folder'];
    if (folder != null) {
      shown = shown.where(
        (n) => n.folder.toLowerCase() == folder.toLowerCase(),
      );
    }
    final tag = opts['--tag'];
    if (tag != null) {
      shown = shown.where(
        (n) => n.tags.any((t) => t.toLowerCase() == tag.toLowerCase()),
      );
    }
    if (command == 'search') {
      final q = rest.toLowerCase();
      shown = shown.where(
        (n) => [
          n.title,
          n.body,
          n.folder,
          ...n.tags,
        ].any((s) => s.toLowerCase().contains(q)),
      );
    }
    final list = shown.toList();
    if (json) {
      out(
        const JsonEncoder.withIndent(
          '  ',
        ).convert(list.map((n) => n.toJson()).toList()),
      );
    } else {
      for (final n in list) {
        out(_line(n));
      }
    }
    return 0;
  } on CliError catch (e) {
    err(e.message);
    return 1;
  } on SqliteException catch (e) {
    err("Couldn't read $path: ${e.message}");
    return 1;
  } finally {
    db?.dispose();
  }
}

int _ok(void Function(String) out, String text) {
  out(text);
  return 0;
}

int _usage(void Function(String) err, String msg) {
  err('lnotes: $msg (see lnotes --help)');
  return 2;
}

String _line(Note n) {
  final label = n.label.length > 60 ? '${n.label.substring(0, 59)}…' : n.label;
  final meta = [
    if (n.folder.isNotEmpty) '[${n.folder}]',
    ...n.tags.map((t) => '#$t'),
  ].join(' ');
  return [
    n.id.substring(0, n.id.length < 8 ? n.id.length : 8),
    _local(n.updatedAt).substring(0, 10),
    '${n.pinned ? '*' : ' '} $label',
    if (meta.isNotEmpty) ' $meta',
  ].join('  ');
}

int _show(
  List<Note> notes,
  String query,
  bool json,
  void Function(String) out,
  void Function(String) err,
) {
  final q = query.toLowerCase();
  var matches = notes.where((n) => n.id == query).toList();
  if (matches.isEmpty)
    matches = notes.where((n) => n.id.startsWith(q)).toList();
  if (matches.isEmpty) {
    matches = notes.where((n) => n.title.trim().toLowerCase() == q).toList();
  }
  if (matches.isEmpty) {
    err('No note matches "$query".');
    return 1;
  }
  if (matches.length > 1) {
    err('"$query" matches ${matches.length} notes; use an id:');
    for (final n in matches) {
      err(_line(n));
    }
    return 1;
  }
  final n = matches.single;
  if (json) {
    out(const JsonEncoder.withIndent('  ').convert(n.toJson()));
    return 0;
  }
  final state = [
    if (n.pinned) 'pinned',
    if (n.archived) 'archived',
    if (n.trashed) 'in trash',
  ];
  out(
    [
      if (n.title.trim().isNotEmpty) '# ${n.title.trim()}',
      'id:       ${n.id}',
      'created:  ${_local(n.createdAt)}',
      'updated:  ${_local(n.updatedAt)}',
      if (n.expiresAt != null) 'expires:  ${_local(n.expiresAt!)}',
      if (n.folder.isNotEmpty) 'folder:   ${n.folder}',
      if (n.tags.isNotEmpty) 'tags:     ${n.tags.join(', ')}',
      if (state.isNotEmpty) 'state:    ${state.join(', ')}',
      '',
      n.body,
    ].join('\n'),
  );
  return 0;
}
