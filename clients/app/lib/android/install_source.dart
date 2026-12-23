import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';

/// Where the running APK was installed from, via the native
/// `getInstallerPackageName` (MainActivity.kt). Local only, no network.
enum InstallSource { fdroid, play, other, unknown }

const _channel = MethodChannel('dev.librenotes.app/install');

/// Maps an installer package name to a source. Null/unrecognised (sideloaded
/// APK, `adb install`, platform without the API) is [InstallSource.unknown]
/// or [InstallSource.other] — never throws.
InstallSource classifyInstaller(String? pkg) {
  switch (pkg) {
    case null:
    case '':
      return InstallSource.unknown;
    case 'org.fdroid.fdroid':
    case 'org.fdroid.basic':
    case 'org.fdroid.fdroid.privileged':
      return InstallSource.fdroid;
    case 'com.android.vending':
      return InstallSource.play;
    default:
      return InstallSource.other;
  }
}

/// The signing-split warning for [source]. F-Droid, Google Play and the
/// GitHub APK each use a different signing key, so none updates over another.
String signingSplitNote(InstallSource source) {
  final from = switch (source) {
    InstallSource.fdroid => 'Installed from F-Droid. ',
    InstallSource.play => 'Installed from Google Play. ',
    _ => '',
  };
  return '${from}F-Droid, Google Play and the GitHub APK are signed with '
      'different keys, so an update from one won’t install over another — '
      'switching means uninstalling first (export your notes or sync them '
      'before you do). Pick one source and stay with it.';
}

/// Null off Android, where there's no install source to report.
Future<InstallSource?> detectInstallSource() async {
  if (kIsWeb || !Platform.isAndroid) return null;
  try {
    return classifyInstaller(
        await _channel.invokeMethod<String>('getInstallerPackageName'));
  } catch (_) {
    return InstallSource.unknown;
  }
}
