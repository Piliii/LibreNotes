import 'dart:ffi';
import 'dart:io';

import 'package:librenotes_cli/librenotes_cli.dart';
import 'package:sqlite3/open.dart';

Future<void> main(List<String> args) async {
  // Installed next to the app (/opt/librenotes), so use the app's own bundled
  // SQLite; otherwise the system one. The sqlite3 package alone only tries
  // `libsqlite3.so`, which Debian/Ubuntu ship only in the -dev package.
  open.overrideFor(OperatingSystem.linux, () {
    final bundled = '${File(Platform.resolvedExecutable).parent.path}'
        '/lib/libsqlite3_flutter_libs_plugin.so';
    for (final lib in [bundled, 'libsqlite3.so.0', 'libsqlite3.so']) {
      try {
        return DynamicLibrary.open(lib);
      } on ArgumentError {
        continue;
      }
    }
    throw StateError('SQLite not found: install libsqlite3.');
  });
  // `lnotes list | head` closes the pipe early: stop quietly, like other
  // Unix tools, instead of dying with a broken-pipe stack trace.
  stdout.done.catchError((_) => exit(0));
  exitCode = await run(args, out: stdout.writeln, err: stderr.writeln);
}
