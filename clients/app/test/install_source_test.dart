import 'package:flutter_test/flutter_test.dart';
import 'package:librenotes/android/install_source.dart';

void main() {
  test('classifyInstaller maps known installers, never throws', () {
    expect(classifyInstaller('org.fdroid.fdroid'), InstallSource.fdroid);
    expect(classifyInstaller('com.android.vending'), InstallSource.play);
    expect(classifyInstaller('com.google.android.packageinstaller'),
        InstallSource.other);
    expect(classifyInstaller(null), InstallSource.unknown);
    expect(classifyInstaller(''), InstallSource.unknown);
  });

  test('signingSplitNote warns for every source, naming all three', () {
    for (final src in InstallSource.values) {
      final note = signingSplitNote(src);
      expect(note, contains('F-Droid'));
      expect(note, contains('Google Play'));
      expect(note, contains('GitHub'));
      expect(note, contains('uninstall'));
    }
    expect(signingSplitNote(InstallSource.play), startsWith('Installed from Google Play'));
  });
}
