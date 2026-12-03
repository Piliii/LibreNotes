import 'dart:async';
import 'dart:io' show Platform;
import 'dart:ui';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/notes_repository.dart';
import '../format.dart';
import '../sync/sync_service.dart';
import '../theme.dart';
import 'archive_page.dart';
import 'import_export_page.dart';
import 'note_editor.dart';
import 'shortcuts_help.dart';
import 'sync_settings_page.dart';
import 'trash_page.dart';

enum _DesktopLayout { sidebar, tabs }

enum _NoteAction { pin, timer, archive }

enum _SidebarMenuAction { layout, theme, archive, importExport, refresh }

enum _BulkAction { archive, pin, unpin }

/// Root screen. Desktop = sidebar+editor or tabs+editor; mobile = 2-up card grid.
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, required this.repo, required this.sync});

  final NotesRepository repo;
  final SyncService sync;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  static const _desktopBreakpoint = 720.0;

  String? _selectedId;
  double _sidebarWidth = 280;
  _DesktopLayout _layout = _DesktopLayout.sidebar;
  bool _isNewNote = false;
  String _searchQuery = '';

  /// FTS5 matches for [_ftsQuery]; null until computed, or when FTS can't
  /// answer (short terms / no FTS5), in which case [_filtered] substring-scans.
  Set<String>? _ftsIds;
  String _ftsQuery = '';
  StreamSubscription<void>? _notesChangedSub;
  late final TextEditingController _searchController;
  bool _mobileSearchActive = false;
  bool _mobileListView = false;
  bool _listToggled = false; // true once the user flips the layout
  Set<String> _selectedIds = {};
  String? _lastSelectedId;

  /// User-dragged order of unpinned note ids in the desktop tabs layout.
  /// Pinned notes are never in here — they stay fixed, always first (see
  /// [_orderedForTabs]). Local-only (like `pref.layout`), not synced.
  List<String> _tabOrder = [];

  // ---- Modifier-key tracking for ctrl/shift-click multi-select -------------
  //
  // `_handleNoteSelect` below needs to know "is Ctrl/Shift held right now".
  // Flutter's `HardwareKeyboard.instance.isControlPressed` answers that from
  // a global down/up-paired state — but on Linux/GTK a lost KeyUpEvent (seen
  // in the wild after introducing tab drag-and-drop; Flutter's own keyboard
  // tracker throws "KeyDownEvent... physical key is already pressed" when
  // this happens) can leave a modifier stuck "held" indefinitely, silently
  // turning every later plain click into a phantom ctrl-click. These fields
  // track the same down/up events ourselves, but treat "held" as expiring
  // after [_modifierStaleAfter] with no fresh KeyDownEvent — a real
  // ctrl/shift-click is brief, so this never affects genuine use, but it
  // bounds a stuck-modifier bug to a few seconds instead of the rest of the
  // session. It does not fix the underlying desync, only its blast radius.
  DateTime? _ctrlDownAt;
  DateTime? _metaDownAt;
  DateTime? _shiftDownAt;
  static const _modifierStaleAfter = Duration(seconds: 10);

  bool _isHeld(DateTime? since) =>
      since != null && DateTime.now().difference(since) < _modifierStaleAfter;

  bool _trackModifierKeys(KeyEvent event) {
    final physical = event.physicalKey;
    final value = event is KeyUpEvent ? null : DateTime.now();
    if (physical == PhysicalKeyboardKey.controlLeft ||
        physical == PhysicalKeyboardKey.controlRight) {
      _ctrlDownAt = value;
    } else if (physical == PhysicalKeyboardKey.metaLeft ||
        physical == PhysicalKeyboardKey.metaRight) {
      _metaDownAt = value;
    } else if (physical == PhysicalKeyboardKey.shiftLeft ||
        physical == PhysicalKeyboardKey.shiftRight) {
      _shiftDownAt = value;
    }
    return false;
  }

  @override
  void initState() {
    super.initState();
    _searchController = TextEditingController();
    _notesChangedSub = widget.repo.notesChanged.listen((_) => _runSearch());
    _loadPrefs();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _maybeShowTrashPurgeNotice();
      if (MediaQuery.sizeOf(context).width >= _desktopBreakpoint) _newNote();
    });
    HardwareKeyboard.instance.addHandler(_trackModifierKeys);
    if (_hasDesktopKeys) {
      HardwareKeyboard.instance.addHandler(_handleKey);
    }
  }

  /// One-time heads-up about trash auto-purge and its grace period. Marked
  /// seen as soon as it's shown, so it never appears twice.
  Future<void> _maybeShowTrashPurgeNotice() async {
    const key = 'notice.trashPurge';
    if (await widget.repo.kvGet(key) != null) return;
    if (!mounted) return;
    await widget.repo.kvSet(key, '1');
    if (!mounted) return;
    final openTrash = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: NotallyColors.surface,
        title: Text('Trash now empties itself',
            style: TextStyle(color: NotallyColors.textBright)),
        content: Text(
          'Notes in the trash are now permanently deleted '
          '${trashRetention.inDays} days after you trash them.\n\n'
          'Notes that have already been in the trash for more than '
          '${trashRetention.inDays} days get a ${trashPurgeGrace.inDays}-day '
          'grace period before they are deleted. Restore anything you want '
          'to keep before then.',
          style: TextStyle(color: NotallyColors.textMuted),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text('Got it',
                style: TextStyle(color: NotallyColors.textMuted)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Open Trash',
                style: TextStyle(color: NotallyColors.accent)),
          ),
        ],
      ),
    );
    if (openTrash == true && mounted) {
      Navigator.of(context).push(MaterialPageRoute(
        builder: (_) =>
            TrashPage(repo: widget.repo, onChanged: widget.sync.nudge),
      ));
    }
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_trackModifierKeys);
    if (_hasDesktopKeys) {
      HardwareKeyboard.instance.removeHandler(_handleKey);
    }
    _notesChangedSub?.cancel();
    _searchController.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  static final _hasDesktopKeys =
      !kIsWeb && (Platform.isLinux || Platform.isWindows);

  final _searchFocus = FocusNode();

  bool _handleKey(KeyEvent event) {
    if (event is! KeyDownEvent) return false;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.f1) {
      showShortcutsHelp(context);
      return true;
    }
    if (!HardwareKeyboard.instance.isControlPressed) return false;
    if (key == LogicalKeyboardKey.keyN) {
      _newNote();
    } else if (key == LogicalKeyboardKey.keyF) {
      _searchFocus.requestFocus();
    } else if (key == LogicalKeyboardKey.slash) {
      showShortcutsHelp(context);
    } else {
      return false;
    }
    return true;
  }

  Future<void> _loadPrefs() async {
    final layoutStr = await widget.repo.kvGet('pref.layout');
    final widthStr = await widget.repo.kvGet('pref.sidebarWidth');
    final tabOrderStr = await widget.repo.kvGet('pref.tabOrder');
    final listView = await widget.repo.kvGet('pref.mobileListView');
    if (!mounted) return;
    setState(() {
      _mobileListView = listView == '1';
      if (layoutStr == 'tabs') _layout = _DesktopLayout.tabs;
      if (widthStr != null) _sidebarWidth = double.tryParse(widthStr) ?? 280;
      if (tabOrderStr != null && tabOrderStr.isNotEmpty) {
        _tabOrder = tabOrderStr.split(',');
      }
    });
  }

  /// Splits the live (pinned-first, then most-recently-edited) [notes] list
  /// into pinned notes (left exactly as the query ordered them — always
  /// first, never draggable) and the rest arranged per [_tabOrder]. Any
  /// unpinned note not yet in [_tabOrder] (new, or never dragged) is
  /// appended at the end in its query order, same as a new browser tab.
  ({List<NoteRow> pinned, List<NoteRow> rest}) _orderedForTabs(
      List<NoteRow> notes) {
    final pinned = notes.where((n) => n.pinned).toList();
    final byId = {for (final n in notes.where((n) => !n.pinned)) n.id: n};
    final rest = <NoteRow>[];
    for (final id in _tabOrder) {
      final n = byId.remove(id);
      if (n != null) rest.add(n);
    }
    rest.addAll(byId.values);
    return (pinned: pinned, rest: rest);
  }

  void _reorderTab(String draggedId, List<String> currentOrder,
      {required String targetId}) {
    if (draggedId == targetId) return;
    final order = List<String>.from(currentOrder)..remove(draggedId);
    final targetIndex = order.indexOf(targetId);
    order.insert(targetIndex == -1 ? order.length : targetIndex, draggedId);
    setState(() => _tabOrder = order);
    widget.repo.kvSet('pref.tabOrder', order.join(','));
  }

  Future<void> _newNote() async {
    final id = await widget.repo.createNote();
    setState(() {
      _selectedIds = {};
      _selectedId = id;
      _isNewNote = true;
    });
  }

  void _handleNoteSelect(String id, List<NoteRow> orderedNotes) {
    final ctrl = _isHeld(_ctrlDownAt) || _isHeld(_metaDownAt);
    final shift = _isHeld(_shiftDownAt);

    if (shift && _lastSelectedId != null) {
      final i1 = orderedNotes.indexWhere((n) => n.id == _lastSelectedId);
      final i2 = orderedNotes.indexWhere((n) => n.id == id);
      if (i1 != -1 && i2 != -1) {
        final from = i1 < i2 ? i1 : i2;
        final to = i1 < i2 ? i2 : i1;
        setState(() {
          _selectedIds =
              orderedNotes.sublist(from, to + 1).map((n) => n.id).toSet();
        });
      }
      return;
    }

    if (ctrl) {
      setState(() {
        final ids = Set<String>.from(_selectedIds);
        if (ids.contains(id)) {
          ids.remove(id);
        } else {
          ids.add(id);
          _selectedId = id;
          _isNewNote = false;
        }
        _selectedIds = ids;
        _lastSelectedId = id;
      });
      return;
    }

    setState(() {
      _selectedIds = {};
      _selectedId = id;
      _lastSelectedId = id;
      _isNewNote = false;
    });
  }

  Future<void> _handleBulkAction(Set<String> ids, _BulkAction action) async {
    switch (action) {
      case _BulkAction.archive:
        for (final id in ids) {
          await widget.repo.archiveNote(id);
        }
        if (ids.contains(_selectedId)) setState(() => _selectedId = null);
        widget.sync.nudge();
      case _BulkAction.pin:
        for (final id in ids) {
          await widget.repo.updateContent(id, pinned: true);
        }
        widget.sync.nudge();
      case _BulkAction.unpin:
        for (final id in ids) {
          await widget.repo.updateContent(id, pinned: false);
        }
        widget.sync.nudge();
    }
    setState(() => _selectedIds = {});
  }

  void _setQuery(String q) {
    setState(() => _searchQuery = q);
    _runSearch();
  }

  Future<void> _runSearch() async {
    final q = _searchQuery;
    if (q.isEmpty) return;
    final ids = await widget.repo.searchIds(q);
    if (!mounted || q != _searchQuery) return;
    setState(() {
      _ftsIds = ids;
      _ftsQuery = q;
    });
  }

  /// Active folder/tag filter: `f:<folder>`, `t:<tag>`, or null for all.
  String? _filter;

  List<NoteRow> _filtered(List<NoteRow> notes) {
    final f = _filter;
    if (f != null) {
      final name = f.substring(2);
      notes = notes
          .where((n) => f.startsWith('f:')
              ? n.folder == name
              : n.tags.contains(name))
          .toList();
    }
    if (_searchQuery.isEmpty) return notes;
    final ids = _ftsQuery == _searchQuery ? _ftsIds : null;
    if (ids != null) return notes.where((n) => ids.contains(n.id)).toList();
    final q = _searchQuery.toLowerCase();
    return notes
        .where((n) =>
            n.title.toLowerCase().contains(q) ||
            n.body.toLowerCase().contains(q) ||
            n.tags.any((t) => t.contains(q)))
        .toList();
  }

  /// Contentless notes (no title, no body — e.g. a freshly auto-opened but
  /// untouched editor) are excluded from what's *shown as a card/tab*, but
  /// must stay in the raw list used for the selected-note existence check
  /// below, or the currently-open blank note would wrongly fall back to the
  /// empty-editor placeholder.
  List<NoteRow> _visible(List<NoteRow> notes) {
    return notes
        .where((n) => n.title.trim().isNotEmpty || n.body.trim().isNotEmpty)
        .toList();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: ValueListenableBuilder<int?>(
        valueListenable: widget.sync.updateNotice,
        builder: (context, notice, child) => notice == null
            ? child!
            : Column(children: [
                SafeArea(
                  bottom: false,
                  child: _UpdateNotice(onDismiss: widget.sync.dismissUpdateNotice),
                ),
                // The notice already took the status-bar inset.
                Expanded(
                  child: MediaQuery.removePadding(
                      context: context, removeTop: true, child: child!),
                ),
              ]),
        child: _notesBody(),
      ),
    );
  }

  Widget _notesBody() {
    return StreamBuilder<List<NoteRow>>(
        stream: widget.repo.watchNotes(),
        builder: (context, snapshot) {
          final allNotes = snapshot.data ?? const <NoteRow>[];
          // A filter whose folder/tag no longer exists would hide everything.
          if (_filter != null && !_FilterBar.keysOf(allNotes).contains(_filter)) {
            _filter = null;
          }
          final displayed = _filtered(allNotes);
          final isDesktop =
              MediaQuery.sizeOf(context).width >= _desktopBreakpoint;
          return isDesktop
              ? _desktop(allNotes, displayed)
              : _mobile(_visible(displayed), allNotes.length, allNotes);
        },
    );
  }

  Widget _filterBar(List<NoteRow> allNotes) => _FilterBar(
        notes: allNotes,
        selected: _filter,
        onSelect: (f) => setState(() => _filter = f),
      );

  // ---- Desktop -------------------------------------------------------------

  Widget _desktop(List<NoteRow> allNotes, List<NoteRow> filteredNotes) {
    final child = switch (_layout) {
      _DesktopLayout.sidebar =>
        _desktopSidebar(_visible(filteredNotes), allNotes),
      _DesktopLayout.tabs => _desktopTabs(_visible(allNotes), allNotes),
    };
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 220),
      child: KeyedSubtree(key: ValueKey(_layout), child: child),
    );
  }

  Widget _desktopSidebar(List<NoteRow> notes, List<NoteRow> allNotes) {
    final selected =
        allNotes.any((n) => n.id == _selectedId) ? _selectedId : null;
    final multiCount = _selectedIds.length;
    return Row(
      children: [
        SizedBox(
          width: _sidebarWidth,
          child: _Sidebar(
            notes: notes,
            selectedId: selected,
            selectedIds: _selectedIds,
            onSelect: (id) => _handleNoteSelect(id, notes),
            onBulkAction: _handleBulkAction,
            onNew: _newNote,
            repo: widget.repo,
            sync: widget.sync,
            onLayoutToggle: () {
              setState(() => _layout = _DesktopLayout.tabs);
              widget.repo.kvSet('pref.layout', 'tabs');
            },
            onNoteContextMenu: (note, pos) =>
                _showDesktopContextMenu(context, note, pos),
            searchController: _searchController,
            searchFocus: _searchFocus,
            onSearchChanged: _setQuery,
            hasQuery: _searchQuery.isNotEmpty || _filter != null,
            filterBar: _filterBar(allNotes),
          ),
        ),
        _ResizeHandle(
          onDrag: (dx) => setState(
            () => _sidebarWidth = (_sidebarWidth + dx).clamp(180.0, 600.0),
          ),
          onDragEnd: () => widget.repo.kvSet(
              'pref.sidebarWidth', _sidebarWidth.toStringAsFixed(1)),
        ),
        Expanded(
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 180),
            switchInCurve: Curves.easeOut,
            switchOutCurve: Curves.easeIn,
            child: multiCount > 1
                ? _MultiSelectPanel(
                    key: ValueKey('multi-$multiCount'),
                    count: multiCount,
                    onDelete: () =>
                        _handleBulkAction(_selectedIds, _BulkAction.archive),
                    onPin: () =>
                        _handleBulkAction(_selectedIds, _BulkAction.pin),
                    onUnpin: () =>
                        _handleBulkAction(_selectedIds, _BulkAction.unpin),
                  )
                : selected == null
                    ? const _EmptyEditor(key: ValueKey('empty'))
                    : NoteEditor(
                        key: ValueKey(selected),
                        repo: widget.repo,
                        noteId: selected,
                        onEdited: widget.sync.nudge,
                        onDeleted: () => setState(() => _selectedId = null),
                        autoFocus: _isNewNote,
                      ),
          ),
        ),
      ],
    );
  }

  Widget _desktopTabs(List<NoteRow> notes, List<NoteRow> allNotes) {
    final selected =
        allNotes.any((n) => n.id == _selectedId) ? _selectedId : null;
    return Column(
      children: [
        Container(
          height: 46,
          color: NotallyColors.surface,
          child: Row(
            children: [
              IconButton(
                icon: const Icon(Icons.view_sidebar_outlined),
                tooltip: 'Switch to sidebar layout',
                color: NotallyColors.textFaint,
                iconSize: 20,
                onPressed: () {
                  setState(() => _layout = _DesktopLayout.sidebar);
                  widget.repo.kvSet('pref.layout', 'sidebar');
                },
              ),
              Container(width: 1, color: NotallyColors.border),
              Expanded(
                child: notes.isEmpty
                    ? const SizedBox()
                    : Builder(builder: (context) {
                        final tabs = _orderedForTabs(notes);
                        final restIds =
                            tabs.rest.map((n) => n.id).toList();
                        void selectTab(String id) => setState(() {
                              _selectedId = id;
                              _isNewNote = false;
                            });
                        return SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(
                            children: [
                              // Pinned tabs are always first and never
                              // draggable — they're not wrapped in
                              // Draggable/DragTarget at all.
                              for (final n in tabs.pinned)
                                _NoteTab(
                                  key: ValueKey(n.id),
                                  note: n,
                                  selected: n.id == selected,
                                  onTap: () => selectTab(n.id),
                                  onSecondaryTap: (pos) =>
                                      _showDesktopContextMenu(
                                          context, n, pos),
                                ),
                              for (final n in tabs.rest)
                                _DraggableNoteTab(
                                  key: ValueKey(n.id),
                                  note: n,
                                  selected: n.id == selected,
                                  onTap: () => selectTab(n.id),
                                  onSecondaryTap: (pos) =>
                                      _showDesktopContextMenu(
                                          context, n, pos),
                                  onDroppedOnto: (draggedId) =>
                                      _reorderTab(draggedId, restIds,
                                          targetId: n.id),
                                ),
                            ],
                          ),
                        );
                      }),
              ),
              Container(width: 1, color: NotallyColors.border),
              IconButton(
                icon: const Icon(Icons.add),
                tooltip: 'New note',
                color: NotallyColors.accent,
                iconSize: 20,
                onPressed: _newNote,
              ),
              _SyncButton(sync: widget.sync),
            ],
          ),
        ),
        Container(height: 1, color: NotallyColors.border),
        Expanded(
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 180),
            switchInCurve: Curves.easeOut,
            switchOutCurve: Curves.easeIn,
            child: selected == null
                ? const _EmptyEditor(key: ValueKey('empty'))
                : NoteEditor(
                    key: ValueKey(selected),
                    repo: widget.repo,
                    noteId: selected,
                    onEdited: widget.sync.nudge,
                    onDeleted: () => setState(() => _selectedId = null),
                    autoFocus: _isNewNote,
                  ),
          ),
        ),
      ],
    );
  }

  // ---- Mobile --------------------------------------------------------------

  Widget _mobile(List<NoteRow> notes, int totalCount, List<NoteRow> allNotes) {
    final pinned = notes.where((n) => n.pinned).toList();
    final unpinned = notes.where((n) => !n.pinned).toList();
    final hasSections =
        pinned.isNotEmpty && unpinned.isNotEmpty && _searchQuery.isEmpty;

    return Scaffold(
      backgroundColor: NotallyColors.background,
      floatingActionButton: TweenAnimationBuilder<double>(
        tween: Tween(begin: 0, end: 1),
        duration: const Duration(milliseconds: 350),
        curve: Curves.easeOutBack,
        builder: (_, t, child) => Transform.scale(scale: t, child: child),
        child: FloatingActionButton.extended(
          backgroundColor: NotallyColors.accent,
          foregroundColor: Colors.white,
          onPressed: () async {
            final id = await widget.repo.createNote();
            if (!mounted) return;
            _openMobile(id);
          },
          icon: const Icon(Icons.add),
          label: const Text('New note'),
        ),
      ),
      body: SafeArea(
        child: RefreshIndicator(
          color: NotallyColors.accent,
          backgroundColor: NotallyColors.surface,
          onRefresh: widget.sync.syncNow,
          child: CustomScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            slivers: [
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(20, 24, 20, 8),
                sliver: SliverToBoxAdapter(
                  child: AnimatedSwitcher(
                    duration: const Duration(milliseconds: 220),
                    transitionBuilder: (child, animation) => FadeTransition(
                      opacity: animation,
                      child: SlideTransition(
                        position: Tween<Offset>(
                          begin: const Offset(0, -0.3),
                          end: Offset.zero,
                        ).animate(CurvedAnimation(
                            parent: animation, curve: Curves.easeOut)),
                        child: child,
                      ),
                    ),
                    child: _mobileSearchActive
                        ? Row(
                            key: const ValueKey('search'),
                            children: [
                              IconButton(
                                icon: const Icon(Icons.arrow_back),
                                color: NotallyColors.textFaint,
                                iconSize: 22,
                                padding: EdgeInsets.zero,
                                onPressed: () => setState(() {
                                  _mobileSearchActive = false;
                                  _searchQuery = '';
                                  _searchController.clear();
                                }),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: TextField(
                                  controller: _searchController,
                                  autofocus: true,
                                  onChanged: _setQuery,
                                  style: NotallyType.title.copyWith(
                                      color: NotallyColors.textPrimary,
                                      fontWeight: FontWeight.w400),
                                  decoration: InputDecoration(
                                    hintText: 'Search notes…',
                                    hintStyle: NotallyType.title.copyWith(
                                        color: NotallyColors.textFaint,
                                        fontWeight: FontWeight.w400),
                                    border: InputBorder.none,
                                    isDense: true,
                                    contentPadding: EdgeInsets.zero,
                                  ),
                                ),
                              ),
                              if (_searchQuery.isNotEmpty)
                                IconButton(
                                  icon: const Icon(Icons.close),
                                  color: NotallyColors.textFaint,
                                  iconSize: 20,
                                  padding: EdgeInsets.zero,
                                  onPressed: () => setState(() {
                                    _searchQuery = '';
                                    _searchController.clear();
                                  }),
                                ),
                            ],
                          )
                        : Row(
                            key: const ValueKey('title'),
                            children: [
                              Expanded(
                                child: Row(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.baseline,
                                  textBaseline: TextBaseline.alphabetic,
                                  children: [
                                    Text('Notes',
                                        style: NotallyType.display),
                                    const SizedBox(width: 10),
                                    if (totalCount > 0)
                                      Text(
                                        '$totalCount',
                                        style: NotallyType.label.copyWith(
                                            color: NotallyColors.textFaint),
                                      ),
                                  ],
                                ),
                              ),
                              IconButton(
                                icon: const Icon(Icons.search),
                                tooltip: 'Search',
                                color: NotallyColors.textFaint,
                                iconSize: 22,
                                onPressed: () =>
                                    setState(() => _mobileSearchActive = true),
                              ),
                              _MobileMoreButton(
                                repo: widget.repo,
                                onChanged: widget.sync.nudge,
                                listView: _mobileListView,
                                onToggleLayout: () {
                                  setState(() {
                                    _mobileListView = !_mobileListView;
                                    _listToggled = true;
                                  });
                                  widget.repo.kvSet('pref.mobileListView',
                                      _mobileListView ? '1' : '0');
                                },
                              ),
                              _SyncButton(sync: widget.sync),
                            ],
                          ),
                  ),
                ),
              ),
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: _filterBar(allNotes),
                ),
              ),
              if (notes.isEmpty && _searchQuery.isNotEmpty)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.search_off,
                            size: 52, color: NotallyColors.textFaint),
                        const SizedBox(height: 16),
                        Text(
                          'No notes match "$_searchQuery"',
                          style: TextStyle(
                              color: NotallyColors.textMuted, fontSize: 15),
                          textAlign: TextAlign.center,
                        ),
                      ],
                    ),
                  ),
                )
              else if (notes.isEmpty)
                const SliverFillRemaining(
                  hasScrollBody: false,
                  child: _EmptyHint(),
                )
              else
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 96),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (hasSections) ...[
                          const _SectionLabel('Pinned'),
                          const SizedBox(height: 8),
                          _masonryGrid(pinned),
                          const SizedBox(height: 4),
                          const _SectionLabel('Notes'),
                          const SizedBox(height: 8),
                          _masonryGrid(unpinned),
                        ] else
                          _masonryGrid(notes),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _masonryGrid(List<NoteRow> notes) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final cols = _mobileListView ? 1 : 2;
        final cardWidth = (constraints.maxWidth - 14 * (cols - 1)) / cols;

        Widget column(List<NoteRow> items) => SizedBox(
              width: cardWidth,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final note in items)
                    Padding(
                      key: ValueKey(note.id),
                      padding: const EdgeInsets.only(bottom: 14),
                      child: Dismissible(
                        key: ValueKey('d-${note.id}'),
                        direction: DismissDirection.horizontal,
                        background: _archiveSwipeBg(Alignment.centerLeft),
                        secondaryBackground:
                            _archiveSwipeBg(Alignment.centerRight),
                        onDismissed: (_) async {
                          await widget.repo.archiveNote(note.id);
                          widget.sync.nudge();
                        },
                        child: _NoteCard(
                          note: note,
                          index: notes.indexOf(note),
                          listMode: _mobileListView,
                          fillOnMount: _listToggled,
                          onTap: () => _openMobile(note.id),
                          onLongPress: () => _showMobileNoteActions(note),
                        ),
                      ),
                    ),
                ],
              ),
            );

        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (var c = 0; c < cols; c++) ...[
              if (c > 0) const SizedBox(width: 14),
              column([for (var i = c; i < notes.length; i += cols) notes[i]]),
            ],
          ],
        );
      },
    );
  }

  Widget _archiveSwipeBg(Alignment align) => Container(
        alignment: align,
        padding: const EdgeInsets.symmetric(horizontal: 20),
        decoration: BoxDecoration(
          color: const Color(0xFF2A4A3A),
          borderRadius: BorderRadius.circular(NotallyRadius.md),
        ),
        child: const Icon(Icons.archive_outlined,
            color: Colors.white70, size: 26),
      );

  void _openMobile(String id) {
    Navigator.of(context).push(
      _fadeSlideRoute(NoteEditorPage(
        repo: widget.repo,
        noteId: id,
        onEdited: widget.sync.nudge,
      )),
    );
  }

  // ---- Note context actions ------------------------------------------------

  Future<void> _showMobileNoteActions(NoteRow note) async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      barrierColor: Colors.black54,
      isScrollControlled: true,
      builder: (sheetCtx) => ClipRRect(
        borderRadius:
            const BorderRadius.vertical(top: Radius.circular(20)),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
          child: Container(
            decoration: BoxDecoration(
              color: NotallyColors.surface.withValues(alpha: 0.88),
              borderRadius:
                  const BorderRadius.vertical(top: Radius.circular(20)),
              border: Border(
                top: BorderSide(
                    color: NotallyColors.overlay.withValues(alpha: 0.1), width: 0.5),
              ),
            ),
            child: SafeArea(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // drag handle
                  Center(
                    child: Container(
                      width: 36,
                      height: 4,
                      margin: const EdgeInsets.symmetric(vertical: 12),
                      decoration: BoxDecoration(
                        color: NotallyColors.overlay.withValues(alpha: 0.18),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  // note title context
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
                    child: Text(
                      note.title.isEmpty ? 'Untitled' : note.title,
                      style: TextStyle(
                        color: NotallyColors.textBright,
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  Divider(
                      color: NotallyColors.overlay.withValues(alpha: 0.07), height: 1),
                  // inline color picker
                  Padding(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 20, vertical: 14),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [
                        ...kNoteColorHexes.map((hex) {
                          final color = noteDisplayColor(hex);
                          final selected = note.color == hex;
                          return GestureDetector(
                            onTap: () async {
                              Navigator.pop(sheetCtx);
                              await widget.repo
                                  .updateContent(note.id, color: hex);
                              widget.sync.nudge();
                            },
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 160),
                              width: selected ? 34 : 30,
                              height: selected ? 34 : 30,
                              decoration: BoxDecoration(
                                color: color,
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: selected
                                      ? NotallyColors.accent
                                      : NotallyColors.overlay.withValues(alpha: 0.24),
                                  width: selected ? 2.5 : 1,
                                ),
                                boxShadow: selected
                                    ? [
                                        BoxShadow(
                                          color: NotallyColors.accent
                                              .withValues(alpha: 0.45),
                                          blurRadius: 8,
                                          spreadRadius: 1,
                                        ),
                                      ]
                                    : null,
                              ),
                              child: selected
                                  ? Icon(Icons.check,
                                      size: 15, color: NotallyColors.overlay.withValues(alpha: 0.7))
                                  : null,
                            ),
                          );
                        }),
                        // Custom hex / gradient — the fixed presets above
                        // cover the fast path, this opens the full picker.
                        GestureDetector(
                          onTap: () async {
                            Navigator.pop(sheetCtx);
                            final result = await showDialog<String>(
                              context: context,
                              builder: (_) =>
                                  NoteColorPickerDialog(current: note.color),
                            );
                            if (result == null || !mounted) return;
                            await widget.repo
                                .updateContent(note.id, color: result);
                            widget.sync.nudge();
                          },
                          child: Container(
                            width: 30,
                            height: 30,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              border: Border.all(
                                  color: NotallyColors.overlay.withValues(alpha: 0.24), width: 1),
                            ),
                            child: Icon(Icons.more_horiz,
                                size: 16, color: NotallyColors.overlay.withValues(alpha: 0.7)),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Divider(
                      color: NotallyColors.overlay.withValues(alpha: 0.07), height: 1),
                  ListTile(
                    leading: Icon(
                      note.pinned
                          ? Icons.push_pin
                          : Icons.push_pin_outlined,
                      color: NotallyColors.textFaint,
                    ),
                    title: Text(
                      note.pinned ? 'Unpin' : 'Pin',
                      style: TextStyle(
                          color: NotallyColors.textPrimary),
                    ),
                    onTap: () async {
                      Navigator.pop(sheetCtx);
                      await widget.repo
                          .updateContent(note.id, pinned: !note.pinned);
                      widget.sync.nudge();
                    },
                  ),
                  ListTile(
                    leading: Icon(
                      note.expiresAt != null
                          ? Icons.hourglass_bottom
                          : Icons.hourglass_empty,
                      color: NotallyColors.textFaint,
                    ),
                    title: Text(
                      note.expiresAt != null
                          ? 'Change self-destruct timer'
                          : 'Self-destruct timer',
                      style: TextStyle(
                          color: NotallyColors.textPrimary),
                    ),
                    onTap: () async {
                      Navigator.pop(sheetCtx);
                      final result = await showDialog<NoteExpiryResult>(
                        context: context,
                        builder: (_) =>
                            NoteExpiryDialog(current: note.expiresAt),
                      );
                      if (result == null || !mounted) return;
                      await widget.repo
                          .setExpiry(note.id, result.at?.millisecondsSinceEpoch);
                      widget.sync.nudge();
                    },
                  ),
                  ListTile(
                    leading: Icon(Icons.archive_outlined,
                        color: NotallyColors.textFaint),
                    title: Text('Archive',
                        style:
                            TextStyle(color: NotallyColors.textPrimary)),
                    onTap: () async {
                      Navigator.pop(sheetCtx);
                      await widget.repo.archiveNote(note.id);
                      widget.sync.nudge();
                    },
                  ),
                  ListTile(
                    leading: Icon(Icons.delete_outline,
                        color: NotallyColors.textFaint),
                    title: Text('Move to Trash',
                        style:
                            TextStyle(color: NotallyColors.textPrimary)),
                    onTap: () async {
                      Navigator.pop(sheetCtx);
                      await widget.repo.deleteNote(note.id);
                      widget.sync.nudge();
                    },
                  ),
                  const SizedBox(height: 8),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _showDesktopContextMenu(
      BuildContext context, NoteRow note, Offset position) async {
    final result = await showMenu<_NoteAction>(
      context: context,
      position: RelativeRect.fromLTRB(
          position.dx, position.dy, position.dx + 1, position.dy + 1),
      items: [
        PopupMenuItem(
          value: _NoteAction.pin,
          child: _MenuRow(
            icon: note.pinned ? Icons.push_pin : Icons.push_pin_outlined,
            label: note.pinned ? 'Unpin' : 'Pin',
          ),
        ),
        PopupMenuItem(
          value: _NoteAction.timer,
          child: _MenuRow(
            icon: note.expiresAt != null
                ? Icons.hourglass_bottom
                : Icons.hourglass_empty,
            label: note.expiresAt != null
                ? 'Change self-destruct timer'
                : 'Self-destruct timer',
          ),
        ),
        const PopupMenuDivider(),
        const PopupMenuItem(
          value: _NoteAction.archive,
          child: _MenuRow(icon: Icons.archive_outlined, label: 'Archive'),
        ),
      ],
    );

    switch (result) {
      case _NoteAction.pin:
        await widget.repo.updateContent(note.id, pinned: !note.pinned);
        widget.sync.nudge();
      case _NoteAction.timer:
        if (!context.mounted) return;
        final result = await showDialog<NoteExpiryResult>(
          context: context,
          builder: (_) => NoteExpiryDialog(current: note.expiresAt),
        );
        if (result != null) {
          await widget.repo.setExpiry(note.id, result.at?.millisecondsSinceEpoch);
          widget.sync.nudge();
        }
      case _NoteAction.archive:
        await widget.repo.archiveNote(note.id);
        widget.sync.nudge();
        if (_selectedId == note.id) setState(() => _selectedId = null);
      case null:
        break;
    }
  }
}

// --- Update notice ----------------------------------------------------------

/// Non-blocking hint that the server supports features this app version
/// doesn't (see `SyncService.updateNotice`). Everything keeps working.
class _UpdateNotice extends StatelessWidget {
  const _UpdateNotice({required this.onDismiss});
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: NotallyColors.accent.withValues(alpha: 0.12),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 4, 8),
        child: Row(children: [
          const Icon(Icons.system_update_alt,
              size: 18, color: NotallyColors.accent),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              'Your sync server supports features this version of '
              "LibreNotes doesn't. Update the app when you can.",
              style: TextStyle(color: NotallyColors.textPrimary, fontSize: 13),
            ),
          ),
          TextButton(onPressed: onDismiss, child: const Text('Dismiss')),
        ]),
      ),
    );
  }
}

// --- Folder / tag filter ----------------------------------------------------

/// Horizontal chip row: All, then every folder and tag in use. Hidden when
/// no note has either.
class _FilterBar extends StatelessWidget {
  const _FilterBar({
    required this.notes,
    required this.selected,
    required this.onSelect,
  });

  final List<NoteRow> notes;
  final String? selected;
  final ValueChanged<String?> onSelect;

  /// Filter keys (`f:<folder>`, `t:<tag>`), folders first, each sorted.
  static List<String> keysOf(List<NoteRow> notes) {
    int cmp(String a, String b) => a.toLowerCase().compareTo(b.toLowerCase());
    final folders = notes.map((n) => n.folder).where((f) => f.isNotEmpty);
    final tags = notes.expand((n) => n.tags);
    return [
      ...(folders.toSet().toList()..sort(cmp)).map((f) => 'f:$f'),
      ...(tags.toSet().toList()..sort(cmp)).map((t) => 't:$t'),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final keys = keysOf(notes);
    if (keys.isEmpty) return const SizedBox.shrink();
    Widget chip(String? key, String label, [IconData? icon]) {
      final on = key == selected;
      return Padding(
        padding: const EdgeInsets.only(right: 6),
        child: ChoiceChip(
          selected: on,
          showCheckmark: false,
          visualDensity: VisualDensity.compact,
          avatar: icon == null
              ? null
              : Icon(icon,
                  size: 14,
                  color: on ? Colors.white : NotallyColors.textFaint),
          label: Text(label),
          labelStyle: TextStyle(
              fontSize: 12, color: on ? Colors.white : NotallyColors.textMuted),
          selectedColor: NotallyColors.accent,
          onSelected: (_) => onSelect(on ? null : key),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(children: [
          chip(null, 'All'),
          for (final k in keys)
            chip(k, k.substring(2),
                k.startsWith('f:') ? Icons.folder_outlined : Icons.sell_outlined),
        ]),
      ),
    );
  }
}

// --- Desktop sidebar --------------------------------------------------------

class _Sidebar extends StatelessWidget {
  const _Sidebar({
    required this.notes,
    required this.selectedId,
    required this.selectedIds,
    required this.onSelect,
    required this.onBulkAction,
    required this.onNew,
    required this.repo,
    required this.sync,
    required this.onLayoutToggle,
    this.onNoteContextMenu,
    required this.searchController,
    required this.searchFocus,
    required this.onSearchChanged,
    required this.hasQuery,
    this.filterBar,
  });

  final Widget? filterBar;
  final List<NoteRow> notes;
  final String? selectedId;
  final Set<String> selectedIds;
  final ValueChanged<String> onSelect;
  final void Function(Set<String>, _BulkAction) onBulkAction;
  final VoidCallback onNew;
  final NotesRepository repo;
  final SyncService sync;
  final VoidCallback onLayoutToggle;
  final void Function(NoteRow, Offset)? onNoteContextMenu;
  final TextEditingController searchController;
  final FocusNode searchFocus;
  final ValueChanged<String> onSearchChanged;
  final bool hasQuery;

  @override
  Widget build(BuildContext context) {
    return Container(
      color: NotallyColors.surface,
      child: Column(
        children: [
          Container(
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: NotallyColors.border)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text('Notes',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: NotallyType.title),
                    ),
                    _SidebarMoreButton(
                      repo: repo,
                      sync: sync,
                      onLayoutToggle: onLayoutToggle,
                    ),
                    _SyncButton(sync: sync),
                  ],
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: searchController,
                  focusNode: searchFocus,
                  onChanged: onSearchChanged,
                  style: NotallyType.label,
                  decoration: InputDecoration(
                    hintText: 'Search notes…',
                    hintStyle: NotallyType.label
                        .copyWith(color: NotallyColors.textFaint),
                    prefixIcon: Icon(Icons.search_outlined,
                        size: 18, color: NotallyColors.textFaint),
                    suffixIcon: hasQuery
                        ? IconButton(
                            icon: const Icon(Icons.close, size: 16),
                            color: NotallyColors.textFaint,
                            padding: EdgeInsets.zero,
                            onPressed: () {
                              searchController.clear();
                              onSearchChanged('');
                            },
                          )
                        : null,
                    filled: true,
                    fillColor: NotallyColors.background,
                    contentPadding: const EdgeInsets.symmetric(
                        vertical: 8, horizontal: 12),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(NotallyRadius.sm),
                      borderSide:
                          BorderSide(color: NotallyColors.border),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                      borderSide:
                          BorderSide(color: NotallyColors.border),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                      borderSide: const BorderSide(
                          color: NotallyColors.accent, width: 1.5),
                    ),
                  ),
                ),
                if (filterBar != null) filterBar!,
                const SizedBox(height: 12),
                FilledButton(
                  onPressed: onNew,
                  child: Padding(
                    padding: EdgeInsets.symmetric(vertical: 4),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(Icons.add, size: 18),
                        SizedBox(width: 6),
                        Text('New note',
                            style: NotallyType.label
                                .copyWith(color: Colors.white)),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: Column(
              children: [
                Expanded(
                  child: notes.isEmpty
                      ? Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                hasQuery
                                    ? Icons.search_off
                                    : Icons.note_add_outlined,
                                size: 36,
                                color: NotallyColors.textFaint
                                    .withValues(alpha: 0.5),
                              ),
                              const SizedBox(height: 10),
                              Text(
                                hasQuery ? 'No notes match' : 'No notes yet',
                                style: TextStyle(
                                    color: NotallyColors.textFaint,
                                    fontSize: 13),
                              ),
                            ],
                          ),
                        )
                      : _buildNoteList(
                          notes,
                          selectedId,
                          onSelect,
                          onNoteContextMenu,
                          hasQuery,
                          selectedIds,
                        ),
                ),
                if (selectedIds.length > 1)
                  _BulkActionBar(
                    count: selectedIds.length,
                    onAction: (a) => onBulkAction(selectedIds, a),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

Widget _buildNoteList(
  List<NoteRow> notes,
  String? selectedId,
  ValueChanged<String> onSelect,
  void Function(NoteRow, Offset)? onNoteContextMenu,
  bool hasQuery,
  Set<String> selectedIds,
) {
  final pinned = notes.where((n) => n.pinned).toList();
  final unpinned = notes.where((n) => !n.pinned).toList();
  final hasSections = !hasQuery && pinned.isNotEmpty && unpinned.isNotEmpty;

  Widget item(NoteRow n) => _NoteListItem(
        note: n,
        active: n.id == selectedId,
        isMultiSelected: selectedIds.contains(n.id),
        onTap: () => onSelect(n.id),
        onSecondaryTap: onNoteContextMenu == null
            ? null
            : (pos) => onNoteContextMenu(n, pos),
      );

  return ScrollbarTheme(
    data: ScrollbarThemeData(
      thickness: WidgetStateProperty.all(3),
      radius: const Radius.circular(3),
      thumbColor: WidgetStateProperty.all(
        NotallyColors.textFaint.withValues(alpha: 0.35),
      ),
    ),
    child: ListView(
      padding: const EdgeInsets.fromLTRB(10, 10, 10, 10),
      children: [
        if (hasSections) ...[
          _SidebarSectionLabel('Pinned'),
          ...pinned.map(item),
          const SizedBox(height: 4),
          _SidebarSectionLabel('Notes'),
          ...unpinned.map(item),
        ] else
          ...notes.map(item),
      ],
    ),
  );
}

class _SidebarSectionLabel extends StatelessWidget {
  const _SidebarSectionLabel(this.label);
  final String label;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 6, 4, 6),
      child: Text(
        label.toUpperCase(),
        style: NotallyType.caption.copyWith(
            fontWeight: FontWeight.w600, letterSpacing: 1.2),
      ),
    );
  }
}

class _NoteListItem extends StatelessWidget {
  const _NoteListItem({
    required this.note,
    required this.active,
    required this.isMultiSelected,
    required this.onTap,
    this.onSecondaryTap,
  });

  final NoteRow note;
  final bool active;
  final bool isMultiSelected;
  final VoidCallback onTap;
  final void Function(Offset)? onSecondaryTap;

  @override
  Widget build(BuildContext context) {
    final textColors = NoteTextColors.forBackground(note.color);
    final bases = noteBaseColors(note.color).map((c) =>
        isMultiSelected ? Color.lerp(c, NotallyColors.accent, 0.12)! : c);
    final List<Color> gradientColors;
    final List<double> gradientStops;
    if (bases.length > 1) {
      gradientColors = bases.toList();
      gradientStops =
          bases.length == 2 ? const [0.0, 1.0] : const [0.0, 0.5, 1.0];
    } else {
      final base = bases.first;
      gradientColors = [
        Color.lerp(base, Colors.white, 0.06)!,
        base,
        Color.lerp(base, Colors.black, NotallyColors.isLight ? 0.035 : 0.08)!,
      ];
      gradientStops = const [0.0, 0.5, 1.0];
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: GestureDetector(
        onSecondaryTapUp: onSecondaryTap == null
            ? null
            : (d) => onSecondaryTap!(d.globalPosition),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOut,
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: gradientColors,
              stops: gradientStops,
            ),
            borderRadius: BorderRadius.circular(NotallyRadius.md),
            border: Border.all(
              color: (active || isMultiSelected)
                  ? NotallyColors.accent
                      .withValues(alpha: active ? 1.0 : 0.65)
                  : Colors.transparent,
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: NotallyColors.isLight ? 0.08 : 0.25),
                blurRadius: 8,
                spreadRadius: -2,
                offset: const Offset(0, 3),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(NotallyRadius.md),
            child: CustomPaint(
            painter: cardPaperPainter(note, textColors),
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                onTap: onTap,
                hoverColor: NotallyColors.overlay.withValues(alpha: 0.06),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          if (isMultiSelected)
                            Padding(
                              padding: const EdgeInsets.only(right: 6),
                              child: Icon(
                                Icons.check_circle,
                                size: 13,
                                color: NotallyColors.accent
                                    .withValues(alpha: 0.9),
                              ),
                            ),
                          Expanded(
                            child: Text(
                              note.title.isNotEmpty
                                  ? note.title
                                  : _previewOrPlaceholder(note.body),
                              maxLines: note.title.isEmpty ? 2 : 1,
                              overflow: TextOverflow.ellipsis,
                              style: NotallyType.subtitle.copyWith(
                                // Title-less notes show the body as their
                                // primary line, so it gets full brightness
                                // like a real title would — no dimming even
                                // when the row isn't the active selection.
                                color: (active || note.title.isEmpty)
                                    ? textColors.bright
                                    : textColors.bright
                                        .withValues(alpha: 0.92),
                                // Only titles are bold, not body-as-fallback text.
                                fontWeight: note.title.isNotEmpty
                                    ? FontWeight.w600
                                    : FontWeight.w400,
                              ),
                            ),
                          ),
                          if (note.pinned)
                            Padding(
                              padding: const EdgeInsets.only(left: 6),
                              child: Icon(Icons.push_pin,
                                  size: 12,
                                  color: NotallyColors.accent
                                      .withValues(alpha: 0.8)),
                            ),
                        ],
                      ),
                      if (note.title.isNotEmpty) ...[
                        const SizedBox(height: 3),
                        Text(
                          _previewOrPlaceholder(note.body),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: NotallyType.label.copyWith(
                              color: textColors.muted,
                              fontWeight: FontWeight.w400),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
            ),
          ),
        ),
      ),
    );
  }
}

// --- Bulk selection UI ------------------------------------------------------

class _BulkActionBar extends StatelessWidget {
  const _BulkActionBar({required this.count, required this.onAction});
  final int count;
  final void Function(_BulkAction) onAction;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: NotallyColors.surface,
        border: Border(top: BorderSide(color: NotallyColors.border)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: NotallyColors.isLight ? 0.05 : 0.15),
            blurRadius: 6,
            offset: const Offset(0, -2),
          ),
        ],
      ),
      child: Row(
        children: [
          Text(
            '$count selected',
            style: TextStyle(
                color: NotallyColors.textMuted,
                fontSize: 12,
                fontWeight: FontWeight.w500),
          ),
          const Spacer(),
          IconButton(
            icon: const Icon(Icons.push_pin_outlined),
            tooltip: 'Pin selected',
            color: NotallyColors.textFaint,
            iconSize: 18,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
            onPressed: () => onAction(_BulkAction.pin),
          ),
          IconButton(
            icon: const Icon(Icons.push_pin),
            tooltip: 'Unpin selected',
            color: NotallyColors.textFaint,
            iconSize: 18,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
            onPressed: () => onAction(_BulkAction.unpin),
          ),
          IconButton(
            icon: const Icon(Icons.archive_outlined),
            tooltip: 'Archive selected',
            color: NotallyColors.accent,
            iconSize: 18,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
            onPressed: () => onAction(_BulkAction.archive),
          ),
        ],
      ),
    );
  }
}

class _MultiSelectPanel extends StatelessWidget {
  const _MultiSelectPanel({
    super.key,
    required this.count,
    required this.onDelete,
    required this.onPin,
    required this.onUnpin,
  });

  final int count;
  final VoidCallback onDelete;
  final VoidCallback onPin;
  final VoidCallback onUnpin;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 72,
            height: 72,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(
                colors: [
                  NotallyColors.accent.withValues(alpha: 0.15),
                  Colors.transparent,
                ],
              ),
              border: Border.all(
                color: NotallyColors.accent.withValues(alpha: 0.20),
                width: 1,
              ),
            ),
            child: Icon(
              Icons.checklist_rounded,
              size: 32,
              color: NotallyColors.accent.withValues(alpha: 0.55),
            ),
          ),
          const SizedBox(height: 18),
          Text(
            '$count notes selected',
            style: TextStyle(
                color: NotallyColors.textMuted,
                fontSize: 16,
                fontWeight: FontWeight.w500),
          ),
          const SizedBox(height: 6),
          Text(
            'Use the sidebar bar below to act on them',
            style: TextStyle(color: NotallyColors.textFaint, fontSize: 13),
          ),
          const SizedBox(height: 24),
          Wrap(
            spacing: 12,
            children: [
              OutlinedButton.icon(
                icon: const Icon(Icons.push_pin_outlined, size: 16),
                label: const Text('Pin'),
                onPressed: onPin,
              ),
              OutlinedButton.icon(
                icon: const Icon(Icons.push_pin, size: 16),
                label: const Text('Unpin'),
                onPressed: onUnpin,
              ),
              OutlinedButton.icon(
                icon: const Icon(Icons.archive_outlined, size: 16),
                label: const Text('Archive'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: NotallyColors.accent,
                  side: BorderSide(
                      color: NotallyColors.accent.withValues(alpha: 0.5)),
                ),
                onPressed: onDelete,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

// --- Desktop tabs layout ----------------------------------------------------

class _NoteTab extends StatelessWidget {
  const _NoteTab({
    super.key,
    required this.note,
    required this.selected,
    required this.onTap,
    this.onSecondaryTap,
  });

  final NoteRow note;
  final bool selected;
  final VoidCallback onTap;
  final void Function(Offset)? onSecondaryTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onSecondaryTapUp: onSecondaryTap == null
          ? null
          : (d) => onSecondaryTap!(d.globalPosition),
      child: InkWell(
        onTap: onTap,
        hoverColor: NotallyColors.overlay.withValues(alpha: 0.1),
        child: Container(
          constraints: const BoxConstraints(maxWidth: 180),
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                color: selected ? NotallyColors.accent : Colors.transparent,
                width: 2,
              ),
              right: BorderSide(color: NotallyColors.border),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (note.pinned)
                const Padding(
                  padding: EdgeInsets.only(right: 4),
                  child: Icon(Icons.push_pin,
                      size: 11, color: NotallyColors.accent),
                ),
              Flexible(
                child: Text(
                  note.title.isNotEmpty
                      ? note.title
                      : previewText(note.body).isNotEmpty
                          ? previewText(note.body)
                          : 'Untitled',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: selected
                        ? NotallyColors.textBright
                        : NotallyColors.textMuted,
                    fontSize: 13,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Wraps [_NoteTab] as both a drag source and a drop target, so dragging one
/// unpinned tab onto another reorders them — this is only ever used for
/// unpinned tabs (see [_HomeScreenState._orderedForTabs]/[_desktopTabs]);
/// pinned tabs render as a plain [_NoteTab] with no drag behavior at all, so
/// they can neither be dragged nor be dropped onto.
class _DraggableNoteTab extends StatelessWidget {
  const _DraggableNoteTab({
    super.key,
    required this.note,
    required this.selected,
    required this.onTap,
    required this.onDroppedOnto,
    this.onSecondaryTap,
  });

  final NoteRow note;
  final bool selected;
  final VoidCallback onTap;
  final void Function(Offset)? onSecondaryTap;

  /// Called with the dragged note's id when another tab is dropped onto
  /// this one.
  final void Function(String draggedId) onDroppedOnto;

  @override
  Widget build(BuildContext context) {
    final tab = _NoteTab(
      note: note,
      selected: selected,
      onTap: onTap,
      onSecondaryTap: onSecondaryTap,
    );
    return DragTarget<String>(
      onWillAcceptWithDetails: (details) => details.data != note.id,
      onAcceptWithDetails: (details) => onDroppedOnto(details.data),
      builder: (context, candidateData, rejectedData) {
        return Container(
          decoration: candidateData.isNotEmpty
              ? const BoxDecoration(
                  border: Border(
                      left: BorderSide(color: NotallyColors.accent, width: 2)),
                )
              : null,
          child: Draggable<String>(
            data: note.id,
            axis: Axis.horizontal,
            feedback: Material(
              color: Colors.transparent,
              child: Opacity(opacity: 0.85, child: tab),
            ),
            childWhenDragging: Opacity(opacity: 0.3, child: tab),
            child: tab,
          ),
        );
      },
    );
  }
}

// --- Mobile card ------------------------------------------------------------

class _NoteCard extends StatefulWidget {
  const _NoteCard({
    required this.note,
    required this.onTap,
    this.onLongPress,
    this.index = 0,
    this.listMode = false,
    this.fillOnMount = false,
  });

  final NoteRow note;
  final int index;
  final bool listMode;
  final bool fillOnMount;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  State<_NoteCard> createState() => _NoteCardState();
}

class _NoteCardState extends State<_NoteCard>
    with TickerProviderStateMixin {
  late final AnimationController _enterCtrl;
  // Grid -> list: the card starts at half width and fills out to full width.
  late final AnimationController _fillCtrl;
  late final Animation<double> _opacity;
  late final Animation<Offset> _slide;
  bool _pressed = false;

  @override
  void initState() {
    super.initState();
    // Stagger the first screenful: 40 ms per card, capped at 8 cards.
    final delayMs = widget.index.clamp(0, 8) * 40;
    final totalMs = 380 + delayMs;
    _enterCtrl = AnimationController(
      vsync: this,
      duration: Duration(milliseconds: totalMs),
    );
    _opacity = CurvedAnimation(
        parent: _enterCtrl,
        curve: Interval(delayMs / totalMs, 1, curve: Curves.easeOut));
    _slide = Tween<Offset>(
      begin: const Offset(0, 0.06),
      end: Offset.zero,
    ).animate(CurvedAnimation(
        parent: _enterCtrl,
        curve: Interval(delayMs / totalMs, 1, curve: Curves.easeOutCubic)));
    _enterCtrl.forward();
    _fillCtrl = AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 380),
        value: 1);
    if (widget.listMode && widget.fillOnMount) _fillCtrl.forward(from: 0);
  }

  @override
  void didUpdateWidget(_NoteCard old) {
    super.didUpdateWidget(old);
    if (widget.listMode && !old.listMode) _fillCtrl.forward(from: 0);
  }

  @override
  void dispose() {
    _fillCtrl.dispose();
    _enterCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bases = noteBaseColors(widget.note.color);
    final textColors = NoteTextColors.forBackground(widget.note.color);
    final List<Color> gradientColors;
    final List<double> gradientStops;
    final Color shadowTint;
    if (bases.length > 1) {
      gradientColors = bases;
      gradientStops =
          bases.length == 2 ? const [0.0, 1.0] : const [0.0, 0.45, 1.0];
      shadowTint = bases[bases.length ~/ 2];
    } else {
      final base = bases.first;
      gradientColors = [
        Color.lerp(base, Colors.white, 0.07)!,
        base,
        Color.lerp(base, Colors.black, NotallyColors.isLight ? 0.045 : 0.10)!,
      ];
      gradientStops = const [0.0, 0.45, 1.0];
      shadowTint = base;
    }

    return SizeTransition(
      axis: Axis.horizontal,
      axisAlignment: -1,
      sizeFactor: Tween<double>(begin: 0.5, end: 1)
          .animate(CurvedAnimation(parent: _fillCtrl, curve: Curves.easeOutCubic)),
      child: FadeTransition(
      opacity: _opacity,
      child: SlideTransition(
        position: _slide,
        child: Listener(
          onPointerDown: (_) => setState(() => _pressed = true),
          onPointerUp: (_) => setState(() => _pressed = false),
          onPointerCancel: (_) => setState(() => _pressed = false),
          child: AnimatedScale(
            scale: _pressed ? 0.97 : 1,
            duration: const Duration(milliseconds: 120),
            curve: Curves.easeOut,
            child: AnimatedContainer(
      duration: const Duration(milliseconds: 280),
      curve: Curves.easeOut,
      width: double.infinity,
      constraints: const BoxConstraints(minHeight: 100),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          stops: gradientStops,
          colors: gradientColors,
        ),
        borderRadius: BorderRadius.circular(NotallyRadius.md),
        border: Border.all(
          color: NotallyColors.overlay.withValues(alpha: 0.09),
          width: 0.5,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: NotallyColors.isLight ? 0.12 : 0.38),
            blurRadius: 14,
            spreadRadius: -2,
            offset: const Offset(0, 5),
          ),
          BoxShadow(
            color: shadowTint.withValues(alpha: 0.30),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(NotallyRadius.md),
        child: CustomPaint(
        painter: cardPaperPainter(widget.note, textColors),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: widget.onTap,
            onLongPress: widget.onLongPress,
            splashColor: NotallyColors.overlay.withValues(alpha: 0.24),
            highlightColor: NotallyColors.overlay.withValues(alpha: 0.1),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (widget.note.title.isNotEmpty) ...[
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Text(
                            widget.note.title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: NotallyType.subtitle
                                .copyWith(color: textColors.bright),
                          ),
                        ),
                        if (widget.note.pinned)
                          Padding(
                            padding: const EdgeInsets.only(left: 6, top: 2),
                            child: Icon(Icons.push_pin,
                                size: 13,
                                color: NotallyColors.accent
                                    .withValues(alpha: 0.85)),
                          ),
                      ],
                    ),
                    const SizedBox(height: 8),
                  ] else if (widget.note.pinned)
                    Align(
                      alignment: Alignment.centerRight,
                      child: Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: Icon(Icons.push_pin,
                            size: 13,
                            color:
                                NotallyColors.accent.withValues(alpha: 0.85)),
                      ),
                    ),
                  Text(
                    _previewOrPlaceholder(widget.note.body),
                    maxLines: widget.note.title.isEmpty ? 9 : 7,
                    overflow: TextOverflow.ellipsis,
                    style: NotallyType.label.copyWith(
                        // Title-less cards show only the body, so it's the
                        // primary text here and stays bright.
                        color: widget.note.title.isEmpty
                            ? textColors.bright
                            : textColors.muted,
                        fontWeight: FontWeight.w400,
                        height: 1.45),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      if (widget.note.expiresAt != null) ...[
                        Icon(Icons.hourglass_bottom,
                            size: 12,
                            color: textColors.faint.withValues(alpha: 0.75)),
                        const SizedBox(width: 2),
                        Text(
                          expiryRemainingLabel(widget.note.expiresAt!),
                          style: NotallyType.caption
                              .copyWith(color: textColors.faint),
                        ),
                        const SizedBox(width: 8),
                      ],
                      Text(
                        relativeTime(widget.note.updatedAt),
                        style: NotallyType.caption
                            .copyWith(color: textColors.faint),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
        ),
      ),
          ),
        ),
        ),
      ),
      ),
    );
  }
}

// --- Section header ---------------------------------------------------------

class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.label);
  final String label;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10, left: 2),
      child: Text(
        label.toUpperCase(),
        style: NotallyType.caption.copyWith(
            fontWeight: FontWeight.w600, letterSpacing: 1.2),
      ),
    );
  }
}

// --- Shared bits ------------------------------------------------------------

/// "Theme: …" menu row; selecting it calls [cycleThemeMode].
class _ThemeMenuRow extends StatelessWidget {
  const _ThemeMenuRow();

  @override
  Widget build(BuildContext context) {
    final (icon, name) = switch (themeModeNotifier.value) {
      ThemeMode.system => (Icons.brightness_auto_outlined, 'System'),
      ThemeMode.light => (Icons.light_mode_outlined, 'Light'),
      ThemeMode.dark => (Icons.dark_mode_outlined, 'Dark'),
    };
    return _MenuRow(icon: icon, label: 'Theme: $name');
  }
}

class _MenuRow extends StatelessWidget {
  const _MenuRow({required this.icon, required this.label});
  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(icon, size: 18, color: NotallyColors.textFaint),
        const SizedBox(width: 10),
        Text(label),
      ],
    );
  }
}

/// Collapses the less-frequently-used sidebar header actions (layout toggle,
/// archive, import/export, manual refresh) behind one overflow button so the
/// header doesn't run out of room and wrap the "Notes" title on a narrow
/// sidebar.
class _SidebarMoreButton extends StatelessWidget {
  const _SidebarMoreButton({
    required this.repo,
    required this.sync,
    required this.onLayoutToggle,
  });

  final NotesRepository repo;
  final SyncService sync;
  final VoidCallback onLayoutToggle;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<SyncStatus>(
      valueListenable: sync.status,
      builder: (context, status, __) {
        final syncReady = status.state != SyncState.notConfigured &&
            status.state != SyncState.locked;
        final syncing = status.state == SyncState.syncing;
        return PopupMenuButton<_SidebarMenuAction>(
          tooltip: 'More',
          icon: Icon(Icons.more_vert, color: NotallyColors.textFaint),
          onSelected: (action) {
            switch (action) {
              case _SidebarMenuAction.layout:
                onLayoutToggle();
              case _SidebarMenuAction.theme:
                cycleThemeMode();
              case _SidebarMenuAction.archive:
                Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) =>
                      ArchivePage(repo: repo, onChanged: sync.nudge),
                ));
              case _SidebarMenuAction.importExport:
                Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => ImportExportPage(repo: repo),
                ));
              case _SidebarMenuAction.refresh:
                sync.syncNow();
            }
          },
          itemBuilder: (context) => [
            const PopupMenuItem(
              value: _SidebarMenuAction.layout,
              child: _MenuRow(
                  icon: Icons.view_headline_outlined,
                  label: 'Switch to tabs layout'),
            ),
            const PopupMenuItem(
              value: _SidebarMenuAction.theme,
              child: _ThemeMenuRow(),
            ),
            const PopupMenuItem(
              value: _SidebarMenuAction.archive,
              child: _MenuRow(icon: Icons.archive_outlined, label: 'Archive'),
            ),
            const PopupMenuItem(
              value: _SidebarMenuAction.importExport,
              child: _MenuRow(
                  icon: Icons.import_export, label: 'Import / export'),
            ),
            if (syncReady)
              PopupMenuItem(
                enabled: !syncing,
                value: _SidebarMenuAction.refresh,
                child:
                    const _MenuRow(icon: Icons.refresh, label: 'Refresh now'),
              ),
          ],
        );
      },
    );
  }
}

enum _MobileMoreAction { layout, theme, archive, importExport }

/// Collapses the less-frequently-used mobile header actions (archive,
/// import/export) behind one overflow button, mirroring
/// [_SidebarMoreButton] on desktop.
class _MobileMoreButton extends StatelessWidget {
  const _MobileMoreButton({
    required this.repo,
    this.onChanged,
    required this.listView,
    required this.onToggleLayout,
  });

  final NotesRepository repo;
  final VoidCallback? onChanged;
  final bool listView;
  final VoidCallback onToggleLayout;

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<_MobileMoreAction>(
      tooltip: 'More',
      icon: Icon(Icons.more_vert, color: NotallyColors.textFaint),
      onSelected: (action) {
        switch (action) {
          case _MobileMoreAction.layout:
            onToggleLayout();
          case _MobileMoreAction.theme:
            cycleThemeMode();
          case _MobileMoreAction.archive:
            Navigator.of(context).push(MaterialPageRoute(
              builder: (_) => ArchivePage(repo: repo, onChanged: onChanged),
            ));
          case _MobileMoreAction.importExport:
            Navigator.of(context).push(MaterialPageRoute(
              builder: (_) => ImportExportPage(repo: repo),
            ));
        }
      },
      itemBuilder: (context) => [
        PopupMenuItem(
          value: _MobileMoreAction.layout,
          child: _MenuRow(
              icon: listView ? Icons.grid_view : Icons.view_agenda_outlined,
              label: listView ? 'Grid view' : 'List view'),
        ),
        const PopupMenuItem(
          value: _MobileMoreAction.theme,
          child: _ThemeMenuRow(),
        ),
        const PopupMenuItem(
          value: _MobileMoreAction.archive,
          child: _MenuRow(icon: Icons.archive_outlined, label: 'Archive'),
        ),
        const PopupMenuItem(
          value: _MobileMoreAction.importExport,
          child:
              _MenuRow(icon: Icons.import_export, label: 'Import / export'),
        ),
      ],
    );
  }
}

/// Sync status icon with conflict badge.
class _SyncButton extends StatelessWidget {
  const _SyncButton({required this.sync});

  final SyncService sync;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<SyncStatus>(
      valueListenable: sync.status,
      builder: (context, status, __) {
        final (icon, color) = _describe(status.state);
        return ValueListenableBuilder<List<SyncConflict>>(
          valueListenable: sync.conflicts,
          builder: (context, conflicts, __) {
            return Tooltip(
              message: _tooltip(status, conflicts.length),
              child: IconButton(
                icon: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Icon(icon, color: color, size: 22),
                    if (conflicts.isNotEmpty)
                      Positioned(
                        right: -4,
                        top: -4,
                        child: Container(
                          padding: const EdgeInsets.all(3),
                          decoration: const BoxDecoration(
                            color: NotallyColors.accent,
                            shape: BoxShape.circle,
                          ),
                          constraints:
                              const BoxConstraints(minWidth: 15, minHeight: 15),
                          child: Text(
                            '${conflicts.length}',
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                                color: Colors.white,
                                fontSize: 9,
                                fontWeight: FontWeight.bold,
                                height: 1),
                          ),
                        ),
                      ),
                  ],
                ),
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => SyncSettingsPage(service: sync),
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  (IconData, Color) _describe(SyncState state) {
    switch (state) {
      case SyncState.notConfigured:
        return (Icons.cloud_off, NotallyColors.textFaint);
      case SyncState.locked:
        return (Icons.lock_outline, NotallyColors.accent);
      case SyncState.syncing:
        return (Icons.sync, NotallyColors.accent);
      case SyncState.ok:
        return (Icons.cloud_done, NotallyColors.success);
      case SyncState.offline:
        return (Icons.cloud_off, NotallyColors.textMuted);
      case SyncState.error:
        return (Icons.error_outline, NotallyColors.accent);
    }
  }

  String _tooltip(SyncStatus s, int conflicts) {
    if (conflicts > 0) return '$conflicts conflict(s) to resolve';
    switch (s.state) {
      case SyncState.notConfigured:
        return 'Sync — not connected';
      case SyncState.locked:
        return 'Sync — locked';
      case SyncState.syncing:
        return s.message ?? 'Syncing…';
      case SyncState.ok:
        return 'Synced';
      case SyncState.offline:
        return 'Offline';
      case SyncState.error:
        return s.message ?? 'Sync error';
    }
  }
}

class _ResizeHandle extends StatelessWidget {
  const _ResizeHandle({required this.onDrag, this.onDragEnd});
  final ValueChanged<double> onDrag;
  final VoidCallback? onDragEnd;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.resizeLeftRight,
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onHorizontalDragUpdate: (d) => onDrag(d.delta.dx),
        onHorizontalDragEnd: (_) => onDragEnd?.call(),
        child: Container(width: 6, color: NotallyColors.border),
      ),
    );
  }
}

class _EmptyEditor extends StatelessWidget {
  const _EmptyEditor({super.key});
  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 72,
            height: 72,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(
                colors: [
                  NotallyColors.accent.withValues(alpha: 0.18),
                  Colors.transparent,
                ],
              ),
              border: Border.all(
                color: NotallyColors.accent.withValues(alpha: 0.20),
                width: 1,
              ),
            ),
            child: Icon(
              Icons.article_outlined,
              size: 32,
              color: NotallyColors.accent.withValues(alpha: 0.55),
            ),
          ),
          const SizedBox(height: 18),
          Text(
            'Select a note',
            style: TextStyle(
                color: NotallyColors.textMuted,
                fontSize: 16,
                fontWeight: FontWeight.w500),
          ),
          const SizedBox(height: 5),
          Text(
            'or create a new one',
            style:
                TextStyle(color: NotallyColors.textFaint, fontSize: 13),
          ),
        ],
      ),
    );
  }
}

class _EmptyHint extends StatelessWidget {
  const _EmptyHint();
  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.note_add_outlined,
              size: 56, color: NotallyColors.textFaint),
          SizedBox(height: 16),
          Text('No notes yet',
              style: TextStyle(color: NotallyColors.textMuted, fontSize: 17)),
          SizedBox(height: 6),
          Text('Tap "New note" to get started.',
              style: TextStyle(color: NotallyColors.textFaint, fontSize: 14)),
        ],
      ),
    );
  }
}

String _previewOrPlaceholder(String body) {
  final p = previewText(body);
  return p.isEmpty ? 'No additional text' : p;
}

/// Subtle slide-up + fade transition used for the mobile note-editor route.
/// opaque:false keeps the previous route rendered during the fade so there
/// is no black flash at opacity=0.
Route<void> _fadeSlideRoute(Widget page) => PageRouteBuilder<void>(
      opaque: false,
      pageBuilder: (_, __, ___) => page,
      transitionsBuilder: (_, animation, __, child) {
        final curved = CurvedAnimation(
          parent: animation,
          curve: Curves.easeOutCubic,
          reverseCurve: Curves.easeIn,
        );
        return FadeTransition(
          opacity: curved,
          child: SlideTransition(
            position: Tween<Offset>(
              begin: const Offset(0.0, 0.10),
              end: Offset.zero,
            ).animate(curved),
            child: child,
          ),
        );
      },
      transitionDuration: const Duration(milliseconds: 300),
      reverseTransitionDuration: const Duration(milliseconds: 220),
    );

/// A faint, unaligned paper texture for a note card / list row, or null
/// for plain paper.
PaperPainter? cardPaperPainter(NoteRow note, NoteTextColors textColors) {
  final paper = notePaperFrom(note.paper);
  return paper == null
      ? null
      : PaperPainter(paper, textColors.primary,
          row: 16, top: 4, marginX: 7, strength: 0.7);
}
