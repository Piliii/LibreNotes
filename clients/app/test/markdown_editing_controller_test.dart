import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:librenotes/markdown_editing_controller.dart';
import 'package:librenotes/theme.dart';

void main() {
  testWidgets('spans always concatenate to the exact buffer text', (t) async {
    const samples = [
      '# H1\n## H2 with **bold**',
      '> quote *it*\n- [ ] todo\n- [x] done\n1. one\n---',
      '```dart\nvar a = **not bold**;\n```\nafter',
      '| a | b |\n|---|---|\n| 1 | 2 |',
      'a `code` ~~gone~~ ==mark==^orange [l](http://x) ![i](y.png) **b *i* b**',
      '**unclosed and * lone _ markers ``',
    ];
    late BuildContext ctx;
    await t.pumpWidget(Builder(builder: (c) {
      ctx = c;
      return const SizedBox();
    }));
    for (final s in samples) {
      final text = s;
      final c = MarkdownEditingController(text: text);
      final span =
          c.buildTextSpan(context: ctx, withComposing: false, style: const TextStyle());
      expect(span.toPlainText(), text, reason: s);
    }
  });

  testWidgets('snake_case and escapes are not styled as emphasis', (t) async {
    late BuildContext ctx;
    await t.pumpWidget(Builder(builder: (c) {
      ctx = c;
      return const SizedBox();
    }));
    bool anyItalic(String text) {
      final span = MarkdownEditingController(text: text).buildTextSpan(
          context: ctx, withComposing: false, style: const TextStyle());
      var found = false;
      span.visitChildren((s) {
        if (s is TextSpan && s.style?.fontStyle == FontStyle.italic) found = true;
        return true;
      });
      return found;
    }

    expect(anyItalic('use snake_case_name here'), isFalse);
    expect(anyItalic(r'\*not italic\*'), isFalse);
    expect(anyItalic('_real_ emphasis'), isTrue);
  });

  group('MarkdownListContinuation', () {
    String enter(String before) {
      final f = MarkdownListContinuation();
      final old = TextEditingValue(
          text: before, selection: TextSelection.collapsed(offset: before.length));
      final typed = TextEditingValue(
          text: '$before\n', selection: TextSelection.collapsed(offset: before.length + 1));
      return f.formatEditUpdate(old, typed).text;
    }

    test('continues bullets, numbers and tasks', () {
      expect(enter('- a'), '- a\n- ');
      expect(enter('2. a'), '2. a\n3. ');
      expect(enter('- [x] done'), '- [x] done\n- [ ] ');
    });

    test('empty item ends the list; plain lines untouched', () {
      expect(enter('- a\n- '), '- a\n');
      expect(enter('hello'), 'hello\n');
    });
  });

  group('checklists', () {
    String toggle(String text, [int? from, int? to]) {
      final c = MarkdownEditingController(text: text)
        ..selection = TextSelection(
            baseOffset: from ?? text.length, extentOffset: to ?? text.length);
      c.toggleChecklist();
      return c.text;
    }

    test('toggleChecklist adds and removes task markers', () {
      expect(toggle(''), '- [ ] ');
      expect(toggle('a\nmilk'), 'a\n- [ ] milk');
      expect(toggle('  - milk'), '  - [ ] milk');
      expect(toggle('- [x] milk'), 'milk');
      // Mixed selection: everything becomes a task, blank lines untouched.
      expect(toggle('- [ ] a\n\nb', 0), '- [ ] a\n\n- [ ] b');
      expect(toggle('- [ ] a\n- [x] b', 0), 'a\nb');
    });

    test('taskBoxOffsets finds tasks outside code fences', () {
      const text = '- [ ] a\n```\n- [ ] code\n```\n> 1. [x] b\n- [] no';
      final at = taskBoxOffsets(text);
      expect(at.map((i) => text[i]), [' ', 'x']);
      expect(at.first, 3);
    });
  });

  group('embedded images', () {
    const link = '![](attachment:abc-1.png)';
    MarkdownEditingController ctl(String text) =>
        MarkdownEditingController(text: text)..imageEmbed = (_) => const Text('IMG');

    testWidgets('the link renders as the widget, its text invisible', (t) async {
      late BuildContext ctx;
      await t.pumpWidget(Builder(builder: (c) {
        ctx = c;
        return const SizedBox();
      }));
      final span = ctl('before\n$link\nafter').buildTextSpan(
          context: ctx, withComposing: false, style: const TextStyle());
      // One placeholder char + the rest of the link = the buffer, exactly.
      final buf = StringBuffer();
      var widgets = 0;
      span.visitChildren((s) {
        if (s is WidgetSpan) {
          widgets++;
          buf.write('!');
        } else if (s is TextSpan && s.text != null) {
          if (s.text!.contains('attachment:')) {
            expect(s.style!.color, Colors.transparent);
            expect(s.style!.fontSize, lessThan(0.1));
          }
          buf.write(s.text);
        }
        return true;
      });
      expect(widgets, 1);
      expect(buf.toString(), 'before\n$link\nafter');
    });

    test('one Backspace after the image removes the whole link', () {
      final c = ctl('a\n$link\nb');
      final end = 2 + link.length;
      c.value = TextEditingValue(
          text: c.text, selection: TextSelection.collapsed(offset: end));
      c.value = TextEditingValue(
        text: c.text.replaceRange(end - 1, end, ''),
        selection: TextSelection.collapsed(offset: end - 1),
      );
      expect(c.text, 'a\n\nb');
      expect(c.selection.baseOffset, 2);
    });

    test('Delete before the image removes the whole link', () {
      final c = ctl('a\n$link\nb');
      c.value = TextEditingValue(
        text: c.text.replaceRange(2, 3, ''),
        selection: const TextSelection.collapsed(offset: 2),
      );
      expect(c.text, 'a\n\nb');
    });

    test('the caret skips over the link in the direction it moves', () {
      final c = ctl('a$link');
      final end = 1 + link.length;
      c.value = TextEditingValue(
          text: c.text, selection: const TextSelection.collapsed(offset: 1));
      c.selection = const TextSelection.collapsed(offset: 2); // → right
      expect(c.selection.baseOffset, end);
      c.selection = TextSelection.collapsed(offset: end - 1); // ← left
      expect(c.selection.baseOffset, 1);
    });

    test('a selection ending inside the link grows to cover it', () {
      final c = ctl('a$link b');
      c.selection = const TextSelection(baseOffset: 0, extentOffset: 5);
      expect(c.selection.extentOffset, 1 + link.length);
      expect(c.selection.baseOffset, 0);
    });

    test('without imageEmbed the controller is unchanged', () {
      final c = MarkdownEditingController(text: link);
      c.selection = const TextSelection.collapsed(offset: 5);
      expect(c.selection.baseOffset, 5);
    });
  });

  group('paper grid', () {
    const body = TextStyle(fontSize: 16, height: 1.5);

    testWidgets('every line is one 24px row, headings included',
        (t) async {
      late BuildContext ctx;
      await t.pumpWidget(Builder(builder: (c) {
        ctx = c;
        return const SizedBox();
      }));
      final c = MarkdownEditingController(
        text: '# Big title\nbody `code` text\n## Second\n### Third\n'
            '> quoted *it*\n| a | b |\n```\nfenced\n```\n'
            '${'a long wrapping line ' * 12}\nend',
      )..paperGrid = true;
      final painter = TextPainter(
        text: c.buildTextSpan(context: ctx, withComposing: false, style: body),
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: 2000); // test glyphs are 1em wide
      final lines = painter.computeLineMetrics();
      expect(lines.length, greaterThan(11)); // the long line wrapped
      var top = 0.0;
      for (final l in lines) {
        final rows = l.height / 24;
        expect(rows, closeTo(rows.roundToDouble(), 1e-6), reason: '$l');
        expect(l.baseline - l.ascent, closeTo(top, 1e-6), reason: '$l');
        top += l.height;
      }
      for (final l in lines) {
        expect(l.height, closeTo(24, 1e-6), reason: '$l');
      }
      painter.dispose();
    });

    testWidgets('Preview blocks on paper end on whole rows', (t) async {
      for (final data in [
        'a\n\nb', 'a\n\n---\n\nb', 'a\n\n```\nx\n```\n\nb',
        'a\n\n> q\n\nb', '# H\n\n## I\n\nb', '- [ ] t\n- i\n\nb',
      ]) {
        await t.pumpWidget(MaterialApp(
            home: Material(
                child: MarkdownBody(
                    data: data,
                    styleSheet: notallyMarkdownStyle(
                        paperScaler: TextScaler.noScaling)))));
        final top = t.getTopLeft(find.byType(MarkdownBody)).dy;
        final b = t.getRect(find.textContaining('b', findRichText: true).last);
        expect((b.top - top) % 24, 0, reason: data);
        expect(b.height, 24, reason: data);
      }
    });

    testWidgets('an image is padded to whole rows', (t) async {
      final c = MarkdownEditingController(
          text: 'a\n![](attachment:abc)\nb')
        ..paperGrid = true
        ..imageEmbed = (_) => const SizedBox(width: 50, height: 50);
      await t.pumpWidget(MaterialApp(
        home: Material(
          child: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 300,
              child: TextField(
                controller: c,
                maxLines: null,
                strutStyle: StrutStyle.disabled,
                style: body,
                decoration: const InputDecoration.collapsed(hintText: ''),
              ),
            ),
          ),
        ),
      ));
      final editable =
          t.allRenderObjects.whereType<RenderEditable>().first;
      // 24 (a) + 72 (50px image → 3 rows) + 24 (b).
      expect(editable.size.height, closeTo(120, 1e-6));
    });
  });
}
