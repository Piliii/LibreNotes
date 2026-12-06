import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../data/notes_repository.dart';
import '../image_prep.dart';
import '../theme.dart';

/// Manual, opt-in interop with the outside world — an explicit crypto
/// boundary. Export decrypts notes on the fly and writes them out as plain
/// `.md` files, so notes are never locked to LibreNotes. Import reads `.md`
/// files from other apps and immediately encrypts them into the local store.
/// Decryption/encryption only ever happens here, at this user-triggered
/// boundary — nothing sits in plaintext on disk automatically.
/// YAML-style front matter for an exported note; '' when there's nothing
/// to say, so plain notes export exactly as before.
String frontMatter(String folder, List<String> tags) {
  if (folder.isEmpty && tags.isEmpty) return '';
  return [
    '---',
    if (folder.isNotEmpty) 'folder: $folder',
    if (tags.isNotEmpty) 'tags: [${tags.join(', ')}]',
    '---',
    '',
  ].join('\n');
}

/// Reads back what [frontMatter] writes (only the `folder` and `tags` keys;
/// other keys are ignored). Text without a leading `---` block is returned
/// untouched as [rest].
({String folder, List<String> tags, String rest}) parseFrontMatter(
    String raw) {
  final m = RegExp(r'^---\r?\n([\s\S]*?)\r?\n---\r?\n?').firstMatch(raw);
  if (m == null) return (folder: '', tags: const [], rest: raw);
  var folder = '';
  var tags = <String>[];
  for (final line in m.group(1)!.split('\n')) {
    final i = line.indexOf(':');
    if (i < 0) continue;
    final key = line.substring(0, i).trim();
    final value = line.substring(i + 1).trim();
    if (key == 'folder') folder = value;
    if (key == 'tags') {
      tags = value
          .replaceAll(RegExp(r'^\[|\]$'), '')
          .split(',')
          .map((t) => t.trim())
          .where((t) => t.isNotEmpty)
          .toList();
    }
  }
  return (folder: folder, tags: tags, rest: raw.substring(m.end));
}

class ImportExportPage extends StatefulWidget {
  const ImportExportPage({super.key, required this.repo});

  final NotesRepository repo;

  @override
  State<ImportExportPage> createState() => _ImportExportPageState();
}

class _ImportExportPageState extends State<ImportExportPage> {
  bool _busy = false;
  String? _result;
  bool _resultIsError = false;

  Future<void> _export() async {
    setState(() {
      _busy = true;
      _result = null;
    });
    try {
      // Android's scoped storage blocks dart:io writes into most folders the
      // directory picker hands back (EPERM), so there we save one .zip
      // through the system file dialog instead.
      final zip = Platform.isAndroid;
      final dir = zip
          ? null
          : await FilePicker.platform.getDirectoryPath(
              dialogTitle: 'Choose a folder to export notes into',
            );
      if (!zip && dir == null) {
        setState(() => _busy = false);
        return;
      }
      final notes = await widget.repo.getAllForExport();
      final files = <String, List<int>>{};
      final usedNames = <String>{};
      for (final note in notes) {
        // Folders become subdirectories; the front matter is what import
        // reads back (it picks files, so it can't see the directory).
        final sub = note.folder.isEmpty ? '' : '${_safe(note.folder)}/';
        final name = sub + _fileNameFor(note, usedNames, sub);
        final body = await _exportImages(note, files, sub.isEmpty ? '' : '../');
        final content = note.title.isEmpty ? body : '# ${note.title}\n\n$body';
        files[name] = utf8.encode(
          frontMatter(note.folder, note.tags) + content,
        );
      }
      if (zip) {
        final archive = Archive();
        files.forEach((p, b) => archive.addFile(ArchiveFile.bytes(p, b)));
        final saved = await FilePicker.platform.saveFile(
          dialogTitle: 'Save exported notes',
          fileName: 'librenotes-export.zip',
          bytes: Uint8List.fromList(ZipEncoder().encode(archive)),
        );
        if (saved == null) {
          setState(() => _busy = false);
          return;
        }
        _finish('Exported ${notes.length} note(s) to $saved', isError: false);
      } else {
        for (final e in files.entries) {
          final f = File('$dir/${e.key}');
          await f.parent.create(recursive: true);
          await f.writeAsBytes(e.value);
        }
        _finish('Exported ${notes.length} note(s) to $dir', isError: false);
      }
    } catch (e) {
      _finish('Export failed: $e', isError: true);
    }
  }

  /// Builds a filesystem-safe, unique `.md` filename from a note's title (or
  /// its first non-blank body line, if untitled).
  String _fileNameFor(NoteRow note, Set<String> usedNames, String dir) {
    var base = note.title.trim();
    if (base.isEmpty) {
      base = note.body
          .split('\n')
          .map((l) => l.trim())
          .firstWhere((l) => l.isNotEmpty, orElse: () => 'note');
    }
    var slug = _safe(base);
    if (slug.length > 60) slug = slug.substring(0, 60);

    var name = '$slug.md';
    var suffix = 2;
    while (!usedNames.add('$dir$name')) {
      name = '$slug ($suffix).md';
      suffix++;
    }
    return name;
  }

  /// Adds the note's images (decrypted) to `files` under `attachments/` and
  /// points its links at those files. An image that isn't on this device
  /// keeps its `attachment:` link.
  Future<String> _exportImages(
    NoteRow note,
    Map<String, List<int>> files,
    String up,
  ) async {
    var body = note.body;
    for (final m in attachmentLinkPattern.allMatches(note.body)) {
      final id = m.group(1)!;
      final bytes = await widget.repo.loadImage(id, note.id);
      if (bytes == null) continue;
      files['attachments/$id'] = bytes;
      body = body.replaceAll('(attachment:$id)', '(${up}attachments/$id)');
    }
    return body;
  }

  static String _safe(String s) {
    final out = s.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
    return out.isEmpty || out == '.' || out == '..' ? 'note' : out;
  }

  Future<void> _import() async {
    setState(() {
      _busy = true;
      _result = null;
    });
    try {
      final picked = await FilePicker.platform.pickFiles(
        dialogTitle: 'Choose markdown files or an export .zip',
        type: FileType.custom,
        allowedExtensions: ['md', 'markdown', 'txt', 'zip'],
        allowMultiple: true,
      );
      if (picked == null || picked.files.isEmpty) {
        setState(() => _busy = false);
        return;
      }
      var count = 0;
      for (final file in picked.files) {
        final path = file.path;
        if (path == null) continue;
        if (!path.toLowerCase().endsWith('.zip')) {
          await _importNote(await File(path).readAsString());
          count++;
          continue;
        }
        // An export zip: every .md inside is a note; its images live under
        // attachments/ and are re-encrypted into the note that links them.
        final zip = ZipDecoder().decodeBytes(await File(path).readAsBytes());
        final files = {
          for (final f in zip)
            if (f.isFile) f.name: f.content,
        };
        for (final e in files.entries) {
          final name = e.key.toLowerCase();
          if (!name.endsWith('.md') && !name.endsWith('.markdown')) continue;
          await _importNote(utf8.decode(e.value, allowMalformed: true), files);
          count++;
        }
      }
      _finish('Imported $count note(s)', isError: false);
    } catch (e) {
      _finish('Import failed: $e', isError: true);
    }
  }

  /// Encrypts one markdown file into a new note. With [zipFiles], image
  /// links into the export's `attachments/` folder become real attachments.
  Future<void> _importNote(
    String raw, [
    Map<String, Uint8List>? zipFiles,
  ]) async {
    final (:folder, :tags, :rest) = parseFrontMatter(raw);
    var (title, body) = _splitTitle(rest);
    final id = await widget.repo.createNote();
    for (final m in _exportedImageLink.allMatches(body).toList()) {
      final name = m.group(1)!;
      final bytes = zipFiles?['attachments/$name'];
      // Already replaced (same image linked twice) or not in the zip.
      if (bytes == null || !body.contains(m.group(0)!)) continue;
      // Same checks as any other way in (size cap, metadata stripped, real
      // image): a zip can be edited, and one oversized blob would make the
      // server refuse it on every sync.
      final PreparedImage img;
      try {
        img = await prepareImage(bytes);
      } on ImagePrepException {
        continue; // the link stays as text
      }
      final newId = await widget.repo.addImage(id, img.bytes, img.ext);
      body = body.replaceAll(m.group(0)!, '](attachment:$newId)');
    }
    await widget.repo.updateContent(id, title: title, body: body);
    if (folder.isNotEmpty) await widget.repo.setFolder(id, folder);
    if (tags.isNotEmpty) await widget.repo.setTags(id, tags);
  }

  /// The link form [_exportImages] writes for an image.
  static final _exportedImageLink = RegExp(
    r'\]\((?:\.\./)?attachments/([A-Za-z0-9.-]+)\)',
  );

  /// A leading `# Heading` line becomes the title; everything else is body.
  (String, String) _splitTitle(String raw) {
    final firstBreak = raw.indexOf('\n');
    final firstLine = firstBreak == -1 ? raw : raw.substring(0, firstBreak);
    if (firstLine.trimLeft().startsWith('# ')) {
      final title = firstLine.trimLeft().substring(2).trim();
      final rest = firstBreak == -1 ? '' : raw.substring(firstBreak + 1);
      return (title, rest.trimLeft());
    }
    return ('', raw);
  }

  void _finish(String message, {required bool isError}) {
    if (!mounted) return;
    setState(() {
      _busy = false;
      _result = message;
      _resultIsError = isError;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: NotallyColors.background,
      appBar: AppBar(
        backgroundColor: NotallyColors.surface,
        title: const Text('Import / export'),
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Export',
              style: TextStyle(
                  color: NotallyColors.textBright,
                  fontWeight: FontWeight.w600,
                  fontSize: 16),
            ),
            const SizedBox(height: 6),
            Text(
              Platform.isAndroid
                  ? 'Decrypts every note (except trashed ones) into plain .md '
                        'files, bundled with their images into one .zip you save '
                        'wherever you like — notes stay readable outside '
                        'LibreNotes.'
                  : 'Decrypts every note (except trashed ones) and writes it '
                        'out as a plain .md file into a folder you choose — '
                        'notes stay readable outside LibreNotes.',
              style: TextStyle(color: NotallyColors.textMuted, height: 1.4),
            ),
            const SizedBox(height: 12),
            FilledButton(
              onPressed: _busy ? null : _export,
              style:
                  FilledButton.styleFrom(backgroundColor: NotallyColors.accent),
              child: const Text('Export all notes…'),
            ),
            const SizedBox(height: 32),
            Text(
              'Import',
              style: TextStyle(
                  color: NotallyColors.textBright,
                  fontWeight: FontWeight.w600,
                  fontSize: 16),
            ),
            const SizedBox(height: 6),
            Text(
              'Reads .md files (or a LibreNotes export .zip) and encrypts them '
              'into your local notes. A leading "# Heading" line becomes the '
              'title; the rest becomes the body.',
              style: TextStyle(color: NotallyColors.textMuted, height: 1.4),
            ),
            const SizedBox(height: 12),
            OutlinedButton(
              onPressed: _busy ? null : _import,
              child: const Text('Import markdown or .zip…'),
            ),
            if (_busy) ...[
              const SizedBox(height: 24),
              const Center(
                child: CircularProgressIndicator(color: NotallyColors.accent),
              ),
            ],
            if (_result != null) ...[
              const SizedBox(height: 24),
              Text(
                _result!,
                style: TextStyle(
                  color: _resultIsError ? NotallyColors.accent : NotallyColors.textMuted,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
