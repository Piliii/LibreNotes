// Renders the Google Play phone screenshots (1080x1920, no alpha) from the
// real UI with demo notes, into build/play-screenshots/.
//
//   PHONE_FRAME=/path/to/pixel_11_pro/frame.png flutter test tool/play_screenshots.dart
//
// The frame is webmobilefirst.com's Pixel 11 Pro (379x800, transparent screen,
// free for commercial use). It isn't committed: its terms don't clearly allow
// redistributing the file itself.
// Needs the Noto fonts below for the code font and the ☐/☑ glyphs.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'package:librenotes/data/database.dart';
import 'package:librenotes/data/notes_repository.dart';
import 'package:librenotes/sync/note_crypto.dart';
import 'package:librenotes/sync/sync_service.dart';
import 'package:librenotes/theme.dart';
import 'package:librenotes/ui/conflicts_page.dart';
import 'package:librenotes/ui/home_screen.dart';
import 'package:librenotes/ui/note_editor.dart';
import 'package:librenotes/ui/sync_settings_page.dart';

const _noto = '/usr/share/fonts/noto';

Future<void> _loadFonts() async {
  final sdk =
      '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts';
  final fonts = {
    'Roboto': [
      for (final w in ['Regular', 'Italic', 'Medium', 'Bold', 'BoldItalic', 'Black'])
        '$sdk/Roboto-$w.ttf',
    ],
    'MaterialIcons': ['$sdk/MaterialIcons-Regular.otf'],
    'monospace': ['$_noto/NotoSansMono-Regular.ttf'],
    'Symbols': ['$_noto/NotoSansSymbols2-Regular.ttf'],
  };
  for (final MapEntry(key: family, value: files) in fonts.entries) {
    final loader = FontLoader(family);
    for (final f in files) {
      loader.addFont(
          Future.value(ByteData.sublistView(File(f).readAsBytesSync())));
    }
    await loader.load();
  }
}

typedef _Demo = ({
  String title,
  String body,
  String color,
  String paper,
  String folder,
  List<String> tags,
  bool pinned,
  Duration age,
});

_Demo _n(String title, String body, Duration age,
        {String color = '#2a2a2a',
        String paper = '',
        String folder = '',
        List<String> tags = const [],
        bool pinned = false}) =>
    (
      title: title,
      body: body,
      color: color,
      paper: paper,
      folder: folder,
      tags: tags,
      pinned: pinned,
      age: age
    );

const _tripBody = '''
Two nights on the ridge. Train out **Friday 07:40**, back Sunday evening.

## Pack
- Tent and pegs
- Stove, one gas can
- Rain jacket
- Head torch, spare batteries

## Route
1. Station to the lower hut
2. Over the pass before noon
3. Camp by the lake

> Water at the hut is fine, *no need to filter*.
''';

const _markdownBody = '''
Notes for the talk on **Thursday**. Keep it to *twenty minutes*.

## Outline
- Why files beat feeds
- Demo: sync on the train
- Questions

## Setup
Run `dart run bin/server.dart` on the home box first.

> Slow down on the second slide.

- [x] Book the room
- [ ] Print the handout
''';

final _notes = [
  _n('Ridge weekend', _tripBody, const Duration(minutes: 12),
      color: '#263d20', paper: 'lines', folder: 'Travel', tags: ['hiking'], pinned: true),
  _n('This week', '- [x] Call the dentist\n- [ ] Return library books\n- [ ] Fix the bike light\n- [ ] Book train seats\n- [ ] Water the tomatoes',
      const Duration(minutes: 40), color: '#3d3120', folder: 'Home', pinned: true),
  _n('Flatbread', '500 g flour, 320 g water, 10 g salt. Rest it an hour, then cook in a very hot dry pan.',
      const Duration(hours: 1), color: '#3d2020', folder: 'Recipes'),
  _n('Balcony plants', 'Basil every day, rosemary when dry, tomatoes in the morning only.',
      const Duration(hours: 2), color: '#20353d', paper: 'dots', folder: 'Home'),
  _n('', 'The best time to write it down is before you are sure it matters.',
      const Duration(hours: 3), color: '#2d203d', tags: ['quotes']),
  _n('Talk outline', _markdownBody, const Duration(hours: 5),
      folder: 'Work', tags: ['writing']),
  _n('Books to read', 'The Left Hand of Darkness, Piranesi, A Pattern Language.',
      const Duration(hours: 9), color: 'grad:#20273d,#2d203d', folder: 'Home'),
  _n('Paint for the hall', 'Two litres, matt. Sample the warm white next to the door first.',
      const Duration(days: 1), color: '#3d2020', folder: 'Home'),
  _n('Boiler', 'Serviced in October. Pressure should sit between 1 and 1.5 bar.',
      const Duration(days: 2), paper: 'grid', folder: 'Home'),
  _n('Standup', 'Ship the import fix, review the sync tests, plan Friday.',
      const Duration(days: 2), folder: 'Work'),
];

const _orange = NotallyColors.accent;
const _charcoal = Color(0xFF1A1A1A);

late final ui.Image _frame;

/// The frame PNG's size, and its screen opening plus 2px of bleed under the
/// bezel. [_k] scales the frame to sit in the 360x640 canvas, where the phone
/// runs off the bottom edge.
const _frameSize = Size(379, 800);
const _opening = Rect.fromLTWH(14, 14, 349, 772);
const _k = 322 / 379;

/// Logical size of the app's screen, in the opening's proportions.
const _screen = Size(384, 384 * 772 / 349);

/// Clears the camera, whose centre is [_cameraY] down the screen.
const _statusBar = 54.0;
const _cameraY = 32.0;

class _Poster extends StatelessWidget {
  const _Poster({required this.caption, required this.light, required this.child});

  final String caption;
  final bool light;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final fg = light ? Colors.white : _charcoal;
    return Directionality(
      textDirection: TextDirection.ltr,
      child: ColoredBox(
        color: light ? _charcoal : _orange,
        child: Stack(clipBehavior: Clip.hardEdge, children: [
          Positioned(
            left: 28,
            right: 20,
            top: 34,
            child: Text(caption,
                style: TextStyle(
                    fontFamily: 'Roboto',
                    fontWeight: FontWeight.w900,
                    fontSize: 33,
                    height: 1.08,
                    letterSpacing: -0.8,
                    color: fg)),
          ),
          Positioned(
            top: 126,
            left: (360 - _frameSize.width * _k) / 2,
            width: _frameSize.width * _k,
            height: _frameSize.height * _k,
            child: Stack(children: [
              Positioned.fromRect(
                rect: Rect.fromLTWH(_opening.left * _k, _opening.top * _k,
                    _opening.width * _k, _opening.height * _k),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(44 * _k),
                  child: FittedBox(
                    child: SizedBox.fromSize(size: _screen, child: child),
                  ),
                ),
              ),
              Positioned.fill(
                child: IgnorePointer(
                  child: RawImage(
                      image: _frame,
                      fit: BoxFit.fill,
                      filterQuality: FilterQuality.high),
                ),
              ),
            ]),
          ),
        ]),
      ),
    );
  }
}

/// The app on a phone: status bar inset reported through MediaQuery, as the
/// OS does, with a plain clock/signal row drawn in it.
class _Phone extends StatelessWidget {
  const _Phone({required this.home});
  final Widget home;

  @override
  Widget build(BuildContext context) {
    final ink = NotallyColors.textPrimary;
    final base = buildNotallyTheme();
    return MediaQuery(
      data: const MediaQueryData(
        size: _screen,
        devicePixelRatio: 3,
        padding: EdgeInsets.only(top: _statusBar),
        viewPadding: EdgeInsets.only(top: _statusBar),
      ),
      child: Stack(children: [
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: base.copyWith(
            textTheme: base.textTheme
                .apply(fontFamily: 'Roboto', fontFamilyFallback: ['Symbols']),
          ),
          // A route underneath, so sub-pages show their back arrow.
          onGenerateRoute: (_) => null,
          onGenerateInitialRoutes: (_) => [
            if (home is! HomeScreen)
              MaterialPageRoute<void>(builder: (_) => const SizedBox()),
            MaterialPageRoute<void>(builder: (_) => home),
          ],
        ),
        Positioned(
          left: 34,
          right: 30,
          top: _cameraY - 10,
          height: 20,
          child: Row(children: [
            Text('9:41',
                style: TextStyle(
                    fontFamily: 'Roboto',
                    fontWeight: FontWeight.w500,
                    fontSize: 14,
                    color: ink)),
            const Spacer(),
            for (final i in [Icons.wifi, Icons.signal_cellular_alt, Icons.battery_full])
              Padding(
                  padding: const EdgeInsets.only(left: 4),
                  child: Icon(i, size: 15, color: ink)),
          ]),
        ),
      ]),
    );
  }
}

void main() {
  setUpAll(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    await _loadFonts();
    final path = Platform.environment['PHONE_FRAME'];
    if (path == null) fail('Set PHONE_FRAME to the phone frame PNG.');
    final codec =
        await ui.instantiateImageCodec(File(path).readAsBytesSync());
    _frame = (await codec.getNextFrame()).image;
  });

  void shot(
    String name,
    String caption, {
    required bool light,
    required Widget Function(NotesRepository, SyncService, Map<String, String> ids) page,
    Future<void> Function(NotesRepository, SyncService, Map<String, String> ids)? setUp,
    Future<void> Function(WidgetTester)? act,
  }) {
    testWidgets(name, (tester) async {
      NotallyColors.use(light ? Brightness.light : Brightness.dark);
      debugDisableShadows = false;
      tester.view.physicalSize = const Size(1080, 1920);
      tester.view.devicePixelRatio = 3;

      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final repo = NotesRepository(db, await NoteCrypto.generateLocal());
      final sync = SyncService(repo);
      final ids = <String, String>{};
      await tester.runAsync(() async {
        await repo.kvSet('notice.trashPurge', '1'); // skip the one-time dialog
        final now = DateTime.now();
        for (final n in _notes) {
          final id = ids[n.title] = await repo.createNote();
          await repo.updateContent(id,
              title: n.title, body: n.body, pinned: n.pinned, color: n.color);
          await repo.setPaper(id, n.paper);
          await repo.setFolder(id, n.folder);
          await repo.setTags(id, n.tags);
          await db.customStatement('UPDATE notes SET updated_at = ? WHERE id = ?',
              [now.subtract(n.age).millisecondsSinceEpoch, id]);
        }
        await sync.init();
        await setUp?.call(repo, sync, ids);
      });
      sync.status.value = SyncStatus(SyncState.ok, lastSyncedAt: DateTime.now());
      sync.pending.value = 0;

      Future<void> settle() async {
        for (var i = 0; i < 4; i++) {
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 150)));
          await tester.pump(const Duration(milliseconds: 500));
        }
      }

      // Newer SDKs assert (debug only) that a ListTile's ink is hidden by the
      // conflict card's background. It doesn't affect the picture.
      final onError = FlutterError.onError;
      FlutterError.onError = (d) {
        if (!d.exceptionAsString().contains('ListTile background color')) {
          onError?.call(d);
        }
      };

      final boundary = GlobalKey();
      await tester.pumpWidget(RepaintBoundary(
        key: boundary,
        child: _Poster(
          caption: caption,
          light: light,
          child: _Phone(home: page(repo, sync, ids)),
        ),
      ));
      await settle();
      if (act != null) {
        await act(tester);
        await settle();
      }

      await tester.runAsync(() async {
        final image = await (boundary.currentContext!.findRenderObject()!
                as RenderRepaintBoundary)
            .toImage(pixelRatio: 3);
        final rgba =
            (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
        // Play rejects PNGs with an alpha channel.
        final rgb = img.Image.fromBytes(
                width: image.width,
                height: image.height,
                bytes: rgba.buffer,
                numChannels: 4)
            .convert(numChannels: 3);
        File('build/play-screenshots/$name.png')
          ..createSync(recursive: true)
          ..writeAsBytesSync(img.encodePng(rgb));
      });

      FlutterError.onError = onError;
      debugDisableShadows = true; // checked before tearDown runs
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(() async {
        sync.dispose();
        await db.close();
      });
      tester.view.reset();
      NotallyColors.use(Brightness.dark);
    });
  }

  shot('1-home', 'Private notes on your own server',
      light: false,
      page: (repo, sync, _) => HomeScreen(repo: repo, sync: sync));

  shot('2-markdown', 'Markdown, styled as you type',
      light: true,
      page: (repo, _, ids) =>
          NoteEditorPage(repo: repo, noteId: ids['Talk outline']!));

  shot('3-paper', 'Give a note its own color and paper',
      light: false,
      page: (repo, _, ids) =>
          NoteEditorPage(repo: repo, noteId: ids['Ridge weekend']!),
      act: (t) => t.tap(find.byIcon(Icons.visibility_outlined)));

  shot('4-folders', 'Sort with folders and tags, light or dark',
      light: true,
      page: (repo, sync, _) => HomeScreen(repo: repo, sync: sync),
      act: (t) => t.tap(find.widgetWithText(ChoiceChip, 'Home')));

  shot('5-conflict', 'Edited on two devices? You pick',
      light: false,
      setUp: (repo, sync, ids) async {
        final local = (await repo.getNote(ids['This week']!))!;
        sync.conflicts.value = [
          SyncConflict(
              local,
              RemoteNote(
                title: local.title,
                body: '- [x] Call the dentist\n- [x] Return library books\n'
                    '- [ ] Fix the bike light\n- [ ] Buy stamps',
                pinned: true,
                color: local.color,
                createdAt: local.createdAt,
                updatedAt: DateTime.now()
                    .subtract(const Duration(minutes: 25))
                    .millisecondsSinceEpoch,
                rev: 2,
                seq: 2,
                deleted: false,
              )),
        ];
      },
      page: (_, sync, __) => ConflictsPage(service: sync),
      act: (t) => t.tap(find.text('Show differences')));

  shot('6-sync', 'Encrypted before it leaves your phone',
      light: true,
      setUp: (repo, _, __) async {
        await repo.kvSet('baseUrl', 'http://192.168.1.20:8787');
        await repo.kvSet('token', 'your-server-token');
      },
      page: (_, sync, __) => SyncSettingsPage(service: sync),
      act: (t) => t.enterText(
          find.widgetWithText(TextField, 'Passphrase'), 'correct horse battery'));
}
