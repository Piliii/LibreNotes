import 'dart:async';
import 'dart:io' show Directory, FileSystemException, Platform;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:pasteboard/pasteboard.dart';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_colorpicker/flutter_colorpicker.dart' hide colorFromHex;
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:url_launcher/url_launcher.dart';

import '../data/notes_repository.dart';
import '../image_prep.dart';
import '../markdown_editing_controller.dart';
import '../theme.dart';
import 'attachment_image.dart';

/// The editing surface (title + plain-text body) with ~500 ms debounced autosave.
class NoteEditor extends StatefulWidget {
  const NoteEditor({
    super.key,
    required this.repo,
    required this.noteId,
    this.onDeleted,
    this.onEdited,
    this.autoFocus = false,
    this.compact = false,
  });

  final NotesRepository repo;
  final String noteId;
  final VoidCallback? onDeleted;

  /// Called after a real local edit is persisted, so sync can push promptly
  /// instead of waiting for the next poll.
  final VoidCallback? onEdited;

  /// If true, focuses the body text field once the note finishes loading.
  final bool autoFocus;

  /// Full-screen phone layout: a back button leads the toolbar, the status
  /// line moves under the title, and checklist/image fold into the ⋮ menu.
  final bool compact;

  @override
  State<NoteEditor> createState() => _NoteEditorState();
}

class _NoteEditorState extends State<NoteEditor> {
  final _titleCtrl = TextEditingController();
  final _bodyCtrl = MarkdownEditingController();
  final _bodyFocus = FocusNode();
  final _previewFocus = FocusNode();
  final _bodyScroll = ScrollController();
  final _previewScroll = ScrollController();
  StreamSubscription<NoteRow?>? _sub;
  Timer? _debounce;
  bool _loading = true;
  bool _preview = false;
  String _color = '#2a2a2a';
  int? _expiresAt;
  bool _applying = false;
  bool _didAutoFocus = false;
  String _savedTitle = '';
  String _savedBody = '';
  NoteRow? _note;

  @override
  void initState() {
    super.initState();
    _titleCtrl.addListener(_onChanged);
    _bodyCtrl.addListener(_onChanged);
    _bodyCtrl.imageEmbed = _image;
    _subscribe();
  }

  @override
  void didUpdateWidget(NoteEditor old) {
    super.didUpdateWidget(old);
    if (old.noteId != widget.noteId) {
      _debounce?.cancel();
      if (!_loading) {
        if (_titleCtrl.text.isEmpty && _bodyCtrl.text.isEmpty) {
          // No text ever written — discard the note. Goes through the normal
          // tombstone path (not a raw purge) so that if sync already pushed
          // this note to the server, the delete propagates instead of
          // silently orphaning it there to be resurrected on the next pull.
          widget.repo.deleteNote(old.noteId);
        } else if (_titleCtrl.text != _savedTitle ||
            _bodyCtrl.text != _savedBody) {
          widget.repo.updateContent(
            old.noteId,
            title: _titleCtrl.text,
            body: _bodyCtrl.text,
          );
          widget.onEdited?.call();
        }
      }
      _preview = false;
      _subscribe();
    }
  }

  /// Watches the note so edits synced in from another device show up live
  /// instead of being masked (and then overwritten) by a stale snapshot.
  void _subscribe() {
    _sub?.cancel();
    _loading = true;
    _sub = widget.repo.watchNote(widget.noteId).listen(_onRow);
  }

  void _onRow(NoteRow? note) {
    if (!mounted) return;
    if (note == null || note.deleted) {
      if (!_loading) widget.onDeleted?.call();
      return;
    }
    final wasLoading = _loading;
    final hasLocalEdits = !_loading &&
        (_titleCtrl.text != _savedTitle || _bodyCtrl.text != _savedBody);
    setState(() {
      _note = note;
      _color = note.color;
      _expiresAt = note.expiresAt;
      if (!hasLocalEdits) {
        _applying = true;
        if (_titleCtrl.text != note.title) _titleCtrl.text = note.title;
        if (_bodyCtrl.text != note.body) _bodyCtrl.text = note.body;
        _applying = false;
        _savedTitle = note.title;
        _savedBody = note.body;
      }
      _loading = false;
    });
    if (wasLoading && widget.autoFocus && !_didAutoFocus) {
      _didAutoFocus = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _bodyFocus.requestFocus();
      });
    }
  }

  void _onChanged() {
    if (_loading || _applying) return;
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 500), _flush);
  }

  Future<void> _flush() async {
    _debounce?.cancel();
    if (_loading) return;
    if (_titleCtrl.text == _savedTitle && _bodyCtrl.text == _savedBody) return;
    _savedTitle = _titleCtrl.text;
    _savedBody = _bodyCtrl.text;
    await widget.repo.updateContent(
      widget.noteId,
      title: _savedTitle,
      body: _savedBody,
    );
    widget.onEdited?.call();
  }

  // ---- Images --------------------------------------------------------------

  Widget _image(String id) => AttachmentImage(
        key: ValueKey('img-$id'),
        repo: widget.repo,
        noteId: widget.noteId,
        id: id,
        onRemove: () => _removeImage(id),
      );

  void _removeImage(String id) {
    final link = RegExp(
        r'!\[[^\]\n]*\]\(attachment:' + RegExp.escape(id) + r'\)\n?');
    final m = link.firstMatch(_bodyCtrl.text);
    if (m == null) return;
    _bodyCtrl.value = TextEditingValue(
      text: _bodyCtrl.text.replaceRange(m.start, m.end, ''),
      selection: TextSelection.collapsed(offset: m.start),
    );
  }

  /// Adds each image, reporting anything that fails in one message instead
  /// of throwing. Every way of adding an image goes through here. [read] may
  /// throw (unreadable or vanished file, a folder, …).
  Future<void> _insertImages(
      List<(String name, Future<Uint8List?> Function() read)> items) async {
    final failed = <String>[];
    String? reason;
    for (final (name, read) in items) {
      try {
        final bytes = await read();
        if (bytes == null || bytes.isEmpty) {
          throw const FileSystemException('empty');
        }
        await _insertImage(bytes);
      } on ImagePrepException catch (e) {
        failed.add(name);
        reason = e.message;
      } on _FolderDropped {
        failed.add(name);
        reason = 'Folders can\'t be added. Drop the image files instead.';
      } on FileSystemException {
        failed.add(name);
        reason = "The file couldn't be read.";
      } catch (_) {
        failed.add(name);
        reason = 'Something went wrong while saving it.';
      }
    }
    if (failed.isEmpty) return;
    if (failed.length == 1) {
      _snack('Couldn\'t add "${failed.single}". $reason');
    } else {
      final shown = failed.take(3).join('", "');
      final more = failed.length > 3 ? ' and ${failed.length - 3} more' : '';
      _snack('Couldn\'t add ${failed.length} files ("$shown"$more). '
          "They aren't images or couldn't be read.");
    }
  }

  /// Shrinks, encrypts and stores [raw], then puts it on its own line at the
  /// caret (or at the end, in Preview). Throws [ImagePrepException] for a
  /// file that isn't a usable image; use [_insertImages] from the UI.
  Future<void> _insertImage(Uint8List raw) async {
    final img = await prepareImage(raw);
    final id = await widget.repo.addImage(widget.noteId, img.bytes, img.ext);
    if (!mounted) return;
    final v = _bodyCtrl.value;
    final sel = v.selection.isValid
        ? v.selection
        : TextSelection.collapsed(offset: v.text.length);
    final before = v.text.substring(0, sel.start);
    final after = v.text.substring(sel.end);
    final ins = '${before.isEmpty || before.endsWith('\n') ? '' : '\n'}'
        '![](attachment:$id)'
        '${after.startsWith('\n') ? '' : '\n'}';
    _bodyCtrl.value = TextEditingValue(
      text: before + ins + after,
      selection: TextSelection.collapsed(offset: before.length + ins.length),
    );
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _pickImages() async {
    final FilePickerResult? picked;
    try {
      picked = await FilePicker.platform.pickFiles(
        type: FileType.image,
        allowMultiple: true,
        withData: true,
      );
    } catch (_) {
      _snack("Couldn't open the file picker.");
      return;
    }
    await _insertImages([
      for (final f in picked?.files ?? const <PlatformFile>[])
        (f.name, () async => f.bytes),
    ]);
  }

  /// Ctrl+V in the body: an image on the clipboard is embedded, anything
  /// else pastes as text.
  Future<void> _paste() async {
    Uint8List? image;
    try {
      image = await Pasteboard.image;
    } catch (_) {}
    if (image != null && image.isNotEmpty) {
      return _insertImages([('the pasted image', () async => image)]);
    }
    final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    if (text == null || text.isEmpty || !mounted) return;
    final v = _bodyCtrl.value;
    final sel = v.selection.isValid
        ? v.selection
        : TextSelection.collapsed(offset: v.text.length);
    _bodyCtrl.value = TextEditingValue(
      text: v.text.replaceRange(sel.start, sel.end, text),
      selection: TextSelection.collapsed(offset: sel.start + text.length),
    );
  }

  static bool get _dropSupported =>
      kIsWeb || Platform.isLinux || Platform.isWindows || Platform.isMacOS;
  bool _dragging = false;

  NotePaper? get _paper => notePaperFrom(_note?.paper ?? '');

  Future<void> _pickColor() async {
    final picked = await showDialog<NoteLook>(
      context: context,
      builder: (_) => NoteColorPickerDialog(current: _color, paper: _paper),
    );
    if (picked == null) return;
    final (:color, :paper) = picked;
    if (color == _color && paper == _paper) return;
    if (color != _color) {
      setState(() => _color = color);
      await widget.repo.updateContent(widget.noteId, color: color);
    }
    if (paper != _paper) {
      await widget.repo.setPaper(widget.noteId, paper?.name ?? '');
    }
    widget.onEdited?.call();
  }

  Future<void> _togglePin() async {
    final pinned = _note?.pinned ?? false;
    await widget.repo.updateContent(widget.noteId, pinned: !pinned);
    widget.onEdited?.call();
  }

  Future<void> _archive() async {
    _debounce?.cancel();
    _loading = true;
    await widget.repo.archiveNote(widget.noteId);
    widget.onEdited?.call();
    widget.onDeleted?.call();
  }

  Future<void> _trash() async {
    _debounce?.cancel();
    _loading = true;
    await widget.repo.deleteNote(widget.noteId);
    widget.onEdited?.call();
    widget.onDeleted?.call();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _sub?.cancel();
    _bodyFocus.dispose();
    _previewFocus.dispose();
    _bodyScroll.dispose();
    _previewScroll.dispose();
    if (!_loading && _titleCtrl.text.isEmpty && _bodyCtrl.text.isEmpty) {
      // No text ever written — discard the note. See didUpdateWidget above
      // for why this must be a tombstone (deleteNote), not a raw purge.
      widget.repo.deleteNote(widget.noteId);
    } else {
      _flush();
    }
    _titleCtrl.dispose();
    _bodyCtrl.dispose();
    super.dispose();
  }

  /// Text tones guaranteed to stay readable against this note's own
  /// background color, however light/dark/custom/gradient it is.
  NoteTextColors get _textColors => NoteTextColors.forBackground(_color);

  @override
  Widget build(BuildContext context) {
    final textColors = _textColors;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyE, control: true):
            _togglePreview,
        const SingleActivator(LogicalKeyboardKey.keyA,
            control: true, shift: true): _archive,
        const SingleActivator(LogicalKeyboardKey.delete,
            control: true, shift: true): _trash,
      },
      child: !_dropSupported
          ? _editorBody(textColors)
          : DropTarget(
              onDragEntered: (_) => setState(() => _dragging = true),
              onDragExited: (_) => setState(() => _dragging = false),
              onDragDone: (d) async {
                setState(() => _dragging = false);
                await _insertImages([
                  for (final f in d.files)
                    (f.name, () async {
                      if (!kIsWeb && Directory(f.path).existsSync()) {
                        throw _FolderDropped();
                      }
                      return f.readAsBytes();
                    }),
                ]);
              },
              child: Stack(children: [
                Positioned.fill(child: _editorBody(textColors)),
                if (_dragging)
                  Positioned.fill(
                    child: IgnorePointer(
                      child: Container(
                        decoration: BoxDecoration(
                          border: Border.all(
                              color: NotallyColors.accent, width: 2),
                          color: NotallyColors.accent.withValues(alpha: 0.06),
                        ),
                        alignment: Alignment.center,
                        child: const Text('Drop image to add it',
                            style: TextStyle(
                                color: NotallyColors.accent, fontSize: 16)),
                      ),
                    ),
                  ),
              ]),
            ),
    );
  }

  // The body field leaves the tree in preview mode, which would drop focus
  // out from under the Ctrl+E binding; park it on _previewFocus meanwhile.
  void _togglePreview() {
    setState(() => _preview = !_preview);
    final node = _preview ? _previewFocus : _bodyFocus;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) node.requestFocus();
    });
  }

  Widget _editorBody(NoteTextColors textColors) {
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 150),
      child: _loading
          ? const Center(
              key: ValueKey('loading'),
              child: CircularProgressIndicator(color: NotallyColors.accent),
            )
          : AnimatedContainer(
              key: const ValueKey('editor'),
              duration: const Duration(milliseconds: 280),
              curve: Curves.easeOut,
              decoration: noteBackgroundDecoration(_color),
              padding: const EdgeInsets.fromLTRB(30, 16, 30, 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _toolbar(textColors),
                  const SizedBox(height: 4),
                  TextField(
                    controller: _titleCtrl,
                    style: NotallyType.display
                        .copyWith(color: textColors.bright),
                    decoration: InputDecoration(
                      isDense: true,
                      border: InputBorder.none,
                      hintText: 'Title',
                      hintStyle: TextStyle(color: textColors.faint),
                    ),
                  ),
                  _metaRow(textColors),
                  const SizedBox(height: 8),
                  Expanded(
                    child: _onPaper(
                      textColors,
                      _preview
                          ? Focus(
                              focusNode: _previewFocus,
                              child: _previewBody(textColors))
                          : _editBody(textColors),
                    ),
                  ),
                ],
              ),
            ),
    );
  }

  /// Draws the note's paper behind [child], scrolling with the text. In Edit
  /// the rows line up with the body lines (see
  /// [MarkdownEditingController.paperGrid]); Preview isn't laid out on the
  /// grid, so there the paper is only a backdrop.
  Widget _onPaper(NoteTextColors textColors, Widget child) {
    final paper = _paper;
    _bodyCtrl.paperGrid = paper != null;
    if (paper == null) return child;
    return CustomPaint(
      painter: PaperPainter(
        paper,
        textColors.primary,
        row: paperRowHeight(MediaQuery.textScalerOf(context)),
        top: _preview ? 0 : _bodyPadding.top,
        scroll: _preview ? _previewScroll : _bodyScroll,
        bleed: 30, // the editor's side padding
        marginX: -12,
      ),
      child: child,
    );
  }

  /// Folder chip + tag chips under the title.
  Widget _metaRow(NoteTextColors textColors) {
    final folder = _note?.folder ?? '';
    final tags = _note?.tags ?? const <String>[];
    final style = TextStyle(color: textColors.muted, fontSize: 13);
    Widget chip(IconData icon, String label, VoidCallback onTap,
            {VoidCallback? onRemove, String? tooltip}) =>
        Tooltip(
          message: tooltip ?? '',
          child: InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: onTap,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                border: Border.all(color: textColors.faint.withValues(alpha: 0.4)),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(icon, size: 14, color: textColors.faint),
                const SizedBox(width: 4),
                Text(label, style: style),
                if (onRemove != null) ...[
                  const SizedBox(width: 2),
                  InkWell(
                    onTap: onRemove,
                    child: Icon(Icons.close, size: 13, color: textColors.faint),
                  ),
                ],
              ]),
            ),
          ),
        );
    return Padding(
      padding: const EdgeInsets.only(top: 2),
      child: Wrap(
          spacing: 6,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
        if (widget.compact) _status(textColors),
        Builder(
          builder: (ctx) => chip(
            Icons.folder_outlined,
            folder.isEmpty ? 'No folder' : folder,
            () => _pickFolder(ctx),
            tooltip: 'Folder',
          ),
        ),
        for (final t in tags)
          chip(Icons.sell_outlined, t, () {},
              onRemove: () => _setTags([...tags]..remove(t))),
        chip(Icons.add, 'Tag', _addTags, tooltip: 'Add tags'),
      ]),
    );
  }

  Future<void> _pickFolder(BuildContext anchor) async {
    final current = _note?.folder ?? '';
    final folders = (await widget.repo.getAllForExport())
        .map((n) => n.folder)
        .where((f) => f.isNotEmpty)
        .toSet()
        .toList()
      ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    if (!mounted || !anchor.mounted) return;
    final box = anchor.findRenderObject() as RenderBox;
    final pos = box.localToGlobal(Offset(0, box.size.height));
    const newFolder = '\u0000new';
    final picked = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(pos.dx, pos.dy, pos.dx, pos.dy),
      items: [
        for (final f in folders)
          CheckedPopupMenuItem(value: f, checked: f == current, child: Text(f)),
        if (folders.isNotEmpty) const PopupMenuDivider(),
        const PopupMenuItem(value: newFolder, child: Text('New folder…')),
        if (current.isNotEmpty)
          const PopupMenuItem(value: '', child: Text('Remove from folder')),
      ],
    );
    if (picked == null) return;
    final folder = picked == newFolder
        ? await _promptText('New folder', 'Folder name')
        : picked;
    if (folder == null || folder.trim() == current) return;
    if (picked == newFolder && folder.trim().isEmpty) return;
    await widget.repo.setFolder(widget.noteId, folder);
    widget.onEdited?.call();
  }

  Future<void> _addTags() async {
    final input = await _promptText('Add tags', 'work, ideas');
    if (input == null) return;
    await _setTags([...?_note?.tags, ...input.split(',')]);
  }

  Future<void> _setTags(List<String> tags) async {
    await widget.repo.setTags(widget.noteId, tags);
    widget.onEdited?.call();
  }

  Future<String?> _promptText(String title, String hint) {
    final ctrl = TextEditingController();
    void submit(BuildContext ctx) => Navigator.pop(ctx, ctrl.text);
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: InputDecoration(hintText: hint),
          onSubmitted: (_) => submit(ctx),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel')),
          TextButton(onPressed: () => submit(ctx), child: const Text('OK')),
        ],
      ),
    );
  }

  Widget _status(NoteTextColors textColors) => Text(
        _note == null
            ? 'New note'
            : _expiresAt != null
                ? 'Self-destructs ${untilExpiry(_expiresAt!)}'
                : 'Edited ${relative(_note!.updatedAt)}',
        style: NotallyType.caption.copyWith(
          color: _expiresAt != null ? NotallyColors.accent : textColors.faint,
        ),
      );

  void _toggleChecklist() {
    _bodyCtrl.toggleChecklist();
    _bodyFocus.requestFocus();
  }

  /// Status (or Back on phones), the Edit/Preview toggle, and one ⋮ menu
  /// holding everything else: note actions, then editing, then Archive and
  /// Trash last.
  Widget _toolbar(NoteTextColors textColors) {
    final pinned = _note?.pinned == true;
    return Row(
      children: [
        if (widget.compact) ...[
          BackButton(color: textColors.primary),
          const Spacer(),
        ] else
          Expanded(child: _status(textColors)),
        _ToolButton(
          icon: _preview ? Icons.edit_outlined : Icons.visibility_outlined,
          tooltip: _preview ? 'Edit (Ctrl+E)' : 'Preview (Ctrl+E)',
          active: _preview,
          onTap: _togglePreview,
          color: textColors.faint,
        ),
        PopupMenuButton<VoidCallback>(
          tooltip: 'More',
          icon: Icon(Icons.more_vert, size: 20, color: textColors.faint),
          onSelected: (f) => f(),
          itemBuilder: (_) => [
            PopupMenuItem(
                value: _togglePin,
                child: _EditorMenuRow(
                    pinned ? Icons.push_pin : Icons.push_pin_outlined,
                    pinned ? 'Unpin' : 'Pin')),
            PopupMenuItem(
                value: _pickColor,
                child: const _EditorMenuRow(
                    Icons.palette_outlined, 'Color & paper')),
            const PopupMenuDivider(),
            if (!_preview)
              PopupMenuItem(
                  value: _toggleChecklist,
                  child: const _EditorMenuRow(Icons.checklist, 'Checklist')),
            PopupMenuItem(
                value: _pickImages,
                child: const _EditorMenuRow(
                    Icons.image_outlined, 'Insert image')),
            const PopupMenuDivider(),
            PopupMenuItem(
                value: _archive,
                child: const _EditorMenuRow(Icons.archive_outlined, 'Archive')),
            PopupMenuItem(
                value: _trash,
                child: const _EditorMenuRow(
                    Icons.delete_outline, 'Move to Trash',
                    danger: true)),
          ],
        ),
      ],
    );
  }

  Widget _editBody(NoteTextColors textColors) {
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyV, control: true): _paste,
      },
      child: _bodyField(textColors),
    );
  }

  /// Explicit (it matches the default) because the paper's first row is
  /// drawn at this offset.
  static const _bodyPadding = EdgeInsets.symmetric(vertical: 8);

  Widget _bodyField(NoteTextColors textColors) {
    return TextField(
      controller: _bodyCtrl,
      focusNode: _bodyFocus,
      scrollController: _bodyScroll,
      // TextField locks every line to one height by default, so an embedded
      // image (or a big heading) would spill over the lines above instead of
      // making its own line taller.
      strutStyle: StrutStyle.disabled,
      // Images inserted from an Android keyboard (Gboard clipboard, stickers).
      contentInsertionConfiguration: ContentInsertionConfiguration(
        allowedMimeTypes: const ['image/png', 'image/jpeg', 'image/gif',
            'image/webp'],
        onContentInserted: (c) {
          _insertImages([('the inserted image', () async => c.data)]);
        },
      ),
      inputFormatters: [MarkdownListContinuation()],
      expands: true,
      maxLines: null,
      textAlignVertical: TextAlignVertical.top,
      style: NotallyType.body.copyWith(color: textColors.primary),
      decoration: InputDecoration(
        border: InputBorder.none,
        contentPadding: _bodyPadding,
        hintText: 'Start typing…',
        hintStyle: TextStyle(color: textColors.faint),
      ),
    );
  }

  Widget _previewBody(NoteTextColors textColors) {
    final text = _bodyCtrl.text.trim();
    if (text.isEmpty) {
      return Align(
        alignment: Alignment.topLeft,
        child: Text('Nothing to preview yet.',
            style: TextStyle(color: textColors.faint, fontSize: 15)),
      );
    }
    // The builder is handed no position, and the package re-runs it on every
    // reparse (theme/media changes) without rebuilding us, so a task's index
    // is the running call count modulo the number of tasks.
    var seq = 0;
    return Markdown(
      data: text,
      controller: _previewScroll,
      padding: EdgeInsets.zero,
      extensionSet: md.ExtensionSet.gitHubFlavored,
      selectable: true,
      checkboxBuilder: (checked) {
        final n = seq++;
        return Padding(
          padding: const EdgeInsets.only(right: 6),
          child: InkResponse(
            radius: 16,
            onTap: () => _toggleTask(n, checked),
            child: Icon(
              checked ? Icons.check_box : Icons.check_box_outline_blank,
              size: 20,
              color: checked ? NotallyColors.accent : textColors.muted,
            ),
          ),
        );
      },
      // Privacy: never fetch remote images just by opening a note. Only
      // the note's own encrypted attachments render.
      imageBuilder: (uri, title, alt) => uri.scheme == 'attachment'
          ? _image(uri.path)
          : Text(
        '🖼 ${(alt ?? '').isEmpty ? uri.toString() : alt}',
        style: TextStyle(color: textColors.faint, fontSize: 14),
      ),
      styleSheet: notallyMarkdownStyle(
          colors: textColors,
          paperScaler:
              _paper == null ? null : MediaQuery.textScalerOf(context)),
      inlineSyntaxes: [_HighlightSyntax()],
      builders: {'mark': _HighlightBuilder()},
      onTapLink: (_, href, __) async {
        final uri = href == null ? null : Uri.tryParse(href);
        const ok = {'http', 'https', 'mailto'};
        if (uri != null && ok.contains(uri.scheme.toLowerCase())) await launchUrl(uri, mode: LaunchMode.externalApplication);
      },
    );
  }

  /// Flips the [seq]-th Preview checkbox in the note body. Does nothing if
  /// the source line found doesn't hold the state the checkbox was showing
  /// (our line scan and the Markdown parser disagreed about what is a task).
  void _toggleTask(int seq, bool wasChecked) {
    final text = _bodyCtrl.text;
    final boxes = taskBoxOffsets(text);
    if (boxes.isEmpty) return;
    final at = boxes[seq % boxes.length];
    if ((text[at] != ' ') != wasChecked) return;
    setState(() {
      _bodyCtrl.value = _bodyCtrl.value
          .replaced(TextRange(start: at, end: at + 1), wasChecked ? ' ' : 'x');
    });
  }

  static String relative(int ms) {
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    String two(int v) => v.toString().padLeft(2, '0');
    final diff = DateTime.now().difference(d);
    if (diff.inMinutes < 1) return 'just now';
    if (diff.inMinutes < 60) return '${diff.inMinutes}m ago';
    if (diff.inHours < 24) return '${diff.inHours}h ago';
    return '${d.year}-${two(d.month)}-${two(d.day)} ${two(d.hour)}:${two(d.minute)}';
  }

  static String untilExpiry(int expiresAtMs) {
    final diff =
        DateTime.fromMillisecondsSinceEpoch(expiresAtMs).difference(DateTime.now());
    if (diff.isNegative) return 'soon';
    if (diff.inMinutes < 1) return 'in under a minute';
    if (diff.inMinutes < 60) return 'in ${diff.inMinutes}m';
    if (diff.inHours < 24) return 'in ${diff.inHours}h';
    return 'in ${diff.inDays}d';
  }
}

class _EditorMenuRow extends StatelessWidget {
  const _EditorMenuRow(this.icon, this.label, {this.danger = false});
  final IconData icon;
  final String label;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final color = danger ? NotallyColors.danger : NotallyColors.textFaint;
    return Row(children: [
      Icon(icon, size: 18, color: color),
      const SizedBox(width: 10),
      Text(label,
          style: danger
              ? NotallyType.label.copyWith(color: NotallyColors.danger)
              : null),
    ]);
  }
}

class _ToolButton extends StatelessWidget {
  const _ToolButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
    required this.color,
    this.active = false,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final Color color;
  final bool active;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      tooltip: tooltip,
      onPressed: onTap,
      iconSize: 20,
      color: active ? NotallyColors.accent : color,
      icon: Icon(icon),
    );
  }
}

/// Full-screen editor for the mobile layout.
/// Streams the note's color so the scaffold background updates live when the
/// user changes it from the toolbar color picker.
class NoteEditorPage extends StatelessWidget {
  const NoteEditorPage({
    super.key,
    required this.repo,
    required this.noteId,
    this.onEdited,
  });

  final NotesRepository repo;
  final String noteId;
  final VoidCallback? onEdited;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<NoteRow?>(
      stream: repo.watchNote(noteId),
      builder: (context, snap) {
        final color = snap.data?.color ?? '#2a2a2a';
        final bg = noteBackgroundDecoration(color);
        return AnimatedContainer(
          duration: const Duration(milliseconds: 280),
          curve: Curves.easeOut,
          decoration: bg,
          child: Scaffold(
            backgroundColor: Colors.transparent,
            body: SafeArea(
              child: NoteEditor(
                repo: repo,
                noteId: noteId,
                compact: true,
                onEdited: onEdited,
                onDeleted: () => Navigator.of(context).maybePop(),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// What [NoteColorPickerDialog] pops: the encoded color plus the paper style.
typedef NoteLook = ({String color, NotePaper? paper});

/// Lets the user pick a note color: a preset swatch, any custom hex color, or
/// (in Gradient mode) 2-3 hex stops. Pops the encoded color string (see
/// [isGradientColor]/[encodeGradient] in theme.dart) for the caller to save
/// as-is — `null` if dismissed without a choice.
///
/// In Solid mode, tapping a preset or confirming a custom hex pops
/// immediately (the fast, common path). Gradient mode needs several picks
/// (2-3 stops, each its own color) before there's a result to pop, so it
/// works against the same preset grid/hex field but applies each pick to
/// whichever stop is "active", and only pops on the explicit Apply button.
///
/// The Paper row below the presets picks a [NotePaper] style (or plain); it
/// is popped together with the color as a [NoteLook].
class NoteColorPickerDialog extends StatefulWidget {
  const NoteColorPickerDialog({super.key, required this.current, this.paper});

  final String current;
  final NotePaper? paper;

  @override
  State<NoteColorPickerDialog> createState() => _NoteColorPickerDialogState();
}

class _NoteColorPickerDialogState extends State<NoteColorPickerDialog> {
  late bool _gradient = isGradientColor(widget.current);
  late List<String> _stops = _gradient
      ? gradientStopHexes(widget.current)
      : [widget.current, kNoteColorHexes[1]];
  int _activeStop = 0;
  late NotePaper? _paper = widget.paper;
  late Color _pickerColor =
      colorFromHex(_gradient ? _stops[0] : _currentSolidHex());

  void _setActiveStop(int i) {
    setState(() {
      _activeStop = i;
      _pickerColor = colorFromHex(_stops[i]);
    });
  }

  void _applyPreset(String hex) {
    if (_gradient) {
      setState(() {
        _stops[_activeStop] = hex;
        _pickerColor = colorFromHex(hex);
      });
    } else {
      Navigator.pop<NoteLook>(context, (color: hex, paper: _paper));
    }
  }

  void _onPickerColorChanged(Color c) {
    setState(() {
      _pickerColor = c;
      if (_gradient) _stops[_activeStop] = hexFromColor(c);
    });
  }

  void _addStop() {
    if (_stops.length >= 3) return;
    setState(() {
      _stops.add(kNoteColorHexes[(_stops.length + 2) % kNoteColorHexes.length]);
      _activeStop = _stops.length - 1;
      _pickerColor = colorFromHex(_stops[_activeStop]);
    });
  }

  void _removeStop(int i) {
    if (_stops.length <= 2) return;
    setState(() {
      _stops.removeAt(i);
      _activeStop = _activeStop.clamp(0, _stops.length - 1);
      _pickerColor = colorFromHex(_stops[_activeStop]);
    });
  }

  /// The single hex to show/highlight in Solid mode — [widget.current] itself
  /// if the dialog opened on a solid note, or the first gradient stop as a
  /// fallback reference point if it opened on a gradient note (so toggling
  /// modes never tries to treat a "grad:..." string as a plain hex).
  String _currentSolidHex() =>
      isGradientColor(widget.current) ? _stops.first : widget.current;

  void _setGradientMode(bool gradient) {
    setState(() {
      _gradient = gradient;
      if (_gradient && _stops.length < 2) {
        _stops = [_currentSolidHex(), kNoteColorHexes[1]];
      }
      _activeStop = 0;
      _pickerColor = colorFromHex(_gradient ? _stops[0] : _currentSolidHex());
    });
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: NotallyColors.surface,
      title: Row(
        children: [
          Expanded(
            child: Text('Color & paper',
                style: TextStyle(color: NotallyColors.textBright, fontSize: 16)),
          ),
          SegmentedButton<bool>(
            segments: const [
              ButtonSegment(value: false, label: Text('Solid')),
              ButtonSegment(value: true, label: Text('Gradient')),
            ],
            selected: {_gradient},
            onSelectionChanged: (s) => _setGradientMode(s.first),
          ),
        ],
      ),
      content: SizedBox(
        width: 300,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_gradient) ...[
                _stopsRow(),
                const SizedBox(height: 12),
                Container(
                  height: 28,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(6),
                    gradient: LinearGradient(
                        colors: _stops.map(noteDisplayColor).toList()),
                  ),
                ),
                const SizedBox(height: 16),
              ],
              _sectionLabel('Color'),
              // One row that shrinks swatches on narrow dialogs, instead of a
              // Wrap that strands the last preset on a line of its own.
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: kNoteColorHexes.map((hex) {
                  final selected = _gradient
                      ? _stops[_activeStop] == hex
                      : hex == _currentSolidHex();
                  return Flexible(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 2),
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 32),
                        child: AspectRatio(
                          aspectRatio: 1,
                          child: GestureDetector(
                            onTap: () => _applyPreset(hex),
                            child: Container(
                              decoration: BoxDecoration(
                                color: noteDisplayColor(hex),
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: selected
                                      ? NotallyColors.accent
                                      : NotallyColors.border,
                                  width: selected ? 3 : 1.5,
                                ),
                              ),
                              child: selected
                                  ? const Icon(Icons.check,
                                      color: NotallyColors.accent, size: 16)
                                  : null,
                            ),
                          ),
                        ),
                      ),
                    ),
                  );
                }).toList(),
              ),
              const SizedBox(height: 20),
              _sectionLabel('Paper'),
              _paperRow(),
              const SizedBox(height: 20),
              Divider(color: NotallyColors.border),
              const SizedBox(height: 12),
              // The real saturation/value + hue picker, for any custom color
              // (not just the presets above) — its own hex field doubles as
              // the "type a hex code" entry point.
              ColorPicker(
                pickerColor: _pickerColor,
                onColorChanged: _onPickerColorChanged,
                paletteType: PaletteType.hsvWithHue,
                enableAlpha: false,
                labelTypes: const [],
                displayThumbColor: true,
                hexInputBar: true,
                // The package otherwise picks its layout from screen
                // orientation, not the dialog's own width — on a wide
                // desktop window that means a side-by-side layout that
                // overflows this narrow dialog. Force the stacked layout.
                portraitOnly: true,
                colorPickerWidth: 268,
                pickerAreaHeightPercent: 0.7,
                pickerAreaBorderRadius: BorderRadius.circular(8),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop<NoteLook>(context, (
            color: _gradient ? encodeGradient(_stops) : hexFromColor(_pickerColor),
            paper: _paper,
          )),
          child: Text(_gradient ? 'Apply gradient' : 'Apply'),
        ),
      ],
    );
  }

  static const _paperLabels = {
    null: 'Plain',
    NotePaper.lines: 'Lines',
    NotePaper.dots: 'Dots',
    NotePaper.grid: 'Grid',
    NotePaper.margin: 'Margin',
  };

  Widget _sectionLabel(String text) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Text(text,
            style: NotallyType.label.copyWith(color: NotallyColors.textMuted)),
      );

  /// Paper style tiles, each previewing the style on the color being picked.
  Widget _paperRow() {
    final hex = _gradient ? _stops[_activeStop] : hexFromColor(_pickerColor);
    final ink = NoteTextColors.forBackground(hex).primary;
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        for (final MapEntry(key: paper, value: label) in _paperLabels.entries)
          Flexible(
            child: Semantics(
              button: true,
              selected: paper == _paper,
              label: '$label paper',
              excludeSemantics: true,
              child: InkWell(
                onTap: () => setState(() => _paper = paper),
                borderRadius: BorderRadius.circular(NotallyRadius.sm),
                child: Padding(
                  padding: const EdgeInsets.all(2),
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    AnimatedContainer(
                      duration: const Duration(milliseconds: 150),
                      width: 44,
                      height: 44,
                      clipBehavior: Clip.antiAlias,
                      decoration: BoxDecoration(
                        color: noteDisplayColor(hex),
                        borderRadius: BorderRadius.circular(NotallyRadius.sm),
                        border: Border.all(
                          color: paper == _paper
                              ? NotallyColors.accent
                              : NotallyColors.border,
                          width: paper == _paper ? 2.5 : 1.5,
                        ),
                      ),
                      child: paper == null
                          ? null
                          : CustomPaint(
                              painter: PaperPainter(paper, ink,
                                  row: 9, top: 3, marginX: 9)),
                    ),
                    const SizedBox(height: 4),
                    Text(label,
                        overflow: TextOverflow.ellipsis,
                        style: NotallyType.caption.copyWith(
                            color: paper == _paper
                                ? NotallyColors.textBright
                                : NotallyColors.textFaint)),
                  ]),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _stopsRow() {
    return Row(
      children: [
        for (var i = 0; i < _stops.length; i++)
          Padding(
            padding: const EdgeInsets.only(right: 14),
            child: GestureDetector(
              onTap: () => _setActiveStop(i),
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  Container(
                    width: 32,
                    height: 32,
                    decoration: BoxDecoration(
                      color: noteDisplayColor(_stops[i]),
                      shape: BoxShape.circle,
                      border: Border.all(
                        color:
                            i == _activeStop ? NotallyColors.accent : NotallyColors.border,
                        width: i == _activeStop ? 3 : 1.5,
                      ),
                    ),
                  ),
                  if (_stops.length > 2)
                    Positioned(
                      right: -6,
                      top: -6,
                      child: GestureDetector(
                        onTap: () => _removeStop(i),
                        child: Container(
                          width: 16,
                          height: 16,
                          decoration: BoxDecoration(
                            color: NotallyColors.surface,
                            shape: BoxShape.circle,
                          ),
                          child: Icon(Icons.close,
                              size: 12, color: NotallyColors.textFaint),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        if (_stops.length < 3)
          GestureDetector(
            onTap: _addStop,
            child: Container(
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(color: NotallyColors.border, width: 1.5),
              ),
              child: Icon(Icons.add,
                  color: NotallyColors.textFaint, size: 18),
            ),
          ),
      ],
    );
  }
}

/// Result of [NoteExpiryDialog]: [at] is the absolute moment the note should
/// self-destruct, or `null` to turn the timer off.
class NoteExpiryResult {
  const NoteExpiryResult(this.at);

  final DateTime? at;
}

/// Lets the user set (or clear) a note's self-destruct timer, either via a
/// quick preset or by manually picking an exact date and time. Pops `null`
/// if dismissed without a choice.
class NoteExpiryDialog extends StatelessWidget {
  const NoteExpiryDialog({super.key, required this.current});

  final int? current;

  static const _options = [
    (label: '1 hour', duration: Duration(hours: 1)),
    (label: '1 day', duration: Duration(days: 1)),
    (label: '7 days', duration: Duration(days: 7)),
    (label: '30 days', duration: Duration(days: 30)),
  ];

  Future<void> _pickCustom(BuildContext context) async {
    final now = DateTime.now();
    final currentAt =
        current != null ? DateTime.fromMillisecondsSinceEpoch(current!) : null;
    final initialDate =
        currentAt != null && currentAt.isAfter(now) ? currentAt : now;

    final date = await showDatePicker(
      context: context,
      initialDate: initialDate,
      firstDate: now,
      lastDate: now.add(const Duration(days: 3650)),
    );
    if (date == null || !context.mounted) return;

    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(initialDate),
    );
    if (time == null || !context.mounted) return;

    final picked = DateTime(date.year, date.month, date.day, time.hour, time.minute);
    if (!picked.isAfter(DateTime.now())) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Pick a time in the future')),
      );
      return;
    }
    Navigator.pop(context, NoteExpiryResult(picked));
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: NotallyColors.surface,
      title: Text(
        'Self-destruct timer',
        style: TextStyle(color: NotallyColors.textBright, fontSize: 16),
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final o in _options)
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(o.label,
                  style: TextStyle(color: NotallyColors.textPrimary)),
              trailing: Icon(Icons.hourglass_bottom,
                  color: NotallyColors.textFaint, size: 18),
              onTap: () => Navigator.pop(
                  context, NoteExpiryResult(DateTime.now().add(o.duration))),
            ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text('Custom date & time…',
                style: TextStyle(color: NotallyColors.textPrimary)),
            trailing: Icon(Icons.edit_calendar,
                color: NotallyColors.textFaint, size: 18),
            onTap: () => _pickCustom(context),
          ),
          if (current != null)
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Turn off',
                  style: TextStyle(color: NotallyColors.accent)),
              trailing:
                  const Icon(Icons.hourglass_disabled, color: NotallyColors.accent, size: 18),
              onTap: () => Navigator.pop(context, const NoteExpiryResult(null)),
            ),
        ],
      ),
    );
  }
}

/// `==text==` (optionally followed by a legacy `^color` key) → <mark>.
class _HighlightSyntax extends md.InlineSyntax {
  _HighlightSyntax() : super(r'==(?=\S)(.+?)(?<=\S)==(?:\^\w+)?');

  @override
  bool onMatch(md.InlineParser parser, Match match) {
    parser.addNode(md.Element.text('mark', match[1]!));
    return true;
  }
}

class _HighlightBuilder extends MarkdownElementBuilder {
  @override
  Widget? visitElementAfter(md.Element element, TextStyle? preferredStyle) =>
      Text(
        element.textContent,
        style: (preferredStyle ?? const TextStyle()).copyWith(
          backgroundColor: NotallyColors.accent.withValues(alpha: 0.35),
        ),
      );
}

/// A folder was dropped on the editor (only files can become images).
class _FolderDropped implements Exception {}
