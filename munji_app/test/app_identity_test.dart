import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

/// I1-I9: the app's name and icons, read from the project's own files. The
/// pictures come from tool/make_brand_icons.py (the two 1024 sources and
/// ic_stat_munji) and flutter_launcher_icons (the launcher icons).
void main() {
  const res = 'android/app/src/main/res';
  const brandBlue = 0x00537A;
  const white = 0xFFFFFF;

  String read(String path) => File(path).readAsStringSync();

  /// Width, height and straight (not premultiplied) RGBA bytes of a PNG.
  Future<(int, int, Uint8List)> decode(WidgetTester w, String path) async =>
      (await w.runAsync(() async {
        final codec = await ui.instantiateImageCodec(File(path).readAsBytesSync());
        final image = (await codec.getNextFrame()).image;
        final data = await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
        final result = (image.width, image.height, data!.buffer.asUint8List());
        image.dispose();
        codec.dispose();
        return result;
      }))!;

  /// The PNG's colour type, from its IHDR (2 RGB, 3 palette, 6 RGBA).
  int colourType(String path) {
    final bytes = File(path).readAsBytesSync();
    expect(String.fromCharCodes(bytes.sublist(12, 16)), 'IHDR', reason: path);
    return bytes[25];
  }

  /// The most common colour (0xRRGGBB) of the fully opaque pixels that are
  /// not white.
  int mostCommonOpaque(Uint8List rgba) {
    final counts = <int, int>{};
    for (var i = 0; i < rgba.length; i += 4) {
      if (rgba[i + 3] != 255) continue;
      final c = (rgba[i] << 16) | (rgba[i + 1] << 8) | rgba[i + 2];
      if (c == white) continue;
      counts[c] = (counts[c] ?? 0) + 1;
    }
    return counts.entries.reduce((a, b) => a.value >= b.value ? a : b).key;
  }

  test('I1 Android: the app is called منجي', () {
    // Expected (before the first run): android:label is "منجي".
    // Result: as expected, first run (1 Jan 2027).
    final manifest = read('android/app/src/main/AndroidManifest.xml');
    expect(RegExp(r'android:label="([^"]*)"').firstMatch(manifest)?.group(1), 'منجي');
  });

  test('I2 iOS: the app is called منجي; CFBundleName unchanged', () {
    // Expected (before the first run): CFBundleDisplayName is "منجي", and
    // CFBundleName is still munji_app.
    // Result: as expected, first run (1 Jan 2027).
    final plist = read('ios/Runner/Info.plist');
    String? value(String key) =>
        RegExp('<key>$key</key>\\s*<string>([^<]*)</string>').firstMatch(plist)?.group(1);
    expect(value('CFBundleDisplayName'), 'منجي');
    expect(value('CFBundleName'), 'munji_app');
  });

  test('I3 a push shown by FCM with the app closed has the alert icon', () {
    // Expected (before the first run): inside <application>, a meta-data
    // com.google.firebase.messaging.default_notification_icon whose
    // resource is @drawable/ic_alert (which exists).
    // Result: as expected, first run (1 Jan 2027).
    final manifest = read('android/app/src/main/AndroidManifest.xml');
    final app = manifest.substring(
        manifest.indexOf('<application'), manifest.indexOf('</application>'));
    expect(
        RegExp(r'<meta-data\s+android:name="com\.google\.firebase\.messaging\.default_notification_icon"\s+android:resource="@drawable/ic_alert"\s*/>')
            .hasMatch(app),
        isTrue);
    expect(File('$res/drawable/ic_alert.xml').existsSync(), isTrue);
  });

  test("I4 the monitoring notification's icon is ic_stat_munji", () {
    // Expected (before the first run): MonitorService.kt sets
    // R.drawable.ic_stat_munji, and no setSmallIcon(R.mipmap.ic_launcher).
    // Result: as expected, first run (1 Jan 2027).
    final kt = read('android/app/src/main/kotlin/co/munji/munji_app/MonitorService.kt');
    expect(kt, contains('.setSmallIcon(R.drawable.ic_stat_munji)'));
    expect(kt, isNot(contains('setSmallIcon(R.mipmap.ic_launcher)')));
  });

  testWidgets('I5 ic_stat_munji: five sizes, every pixel white or transparent', (w) async {
    // Expected (before the first run): drawable-mdpi..xxxhdpi each have
    // ic_stat_munji.png, 24, 36, 48, 72 and 96 px square; every pixel that
    // is not fully transparent is white; the shape is no taller than 22/24
    // of the icon, and not empty.
    // Result: as expected, first run (1 Jan 2027).
    const sizes = {'mdpi': 24, 'hdpi': 36, 'xhdpi': 48, 'xxhdpi': 72, 'xxxhdpi': 96};
    for (final e in sizes.entries) {
      final path = '$res/drawable-${e.key}/ic_stat_munji.png';
      final (width, height, rgba) = await decode(w, path);
      expect((width, height), (e.value, e.value), reason: path);
      var shown = 0, top = height, bottom = -1;
      for (var i = 0; i < rgba.length; i += 4) {
        if (rgba[i + 3] == 0) continue;
        shown++;
        expect([rgba[i], rgba[i + 1], rgba[i + 2]], [255, 255, 255],
            reason: '$path pixel ${i ~/ 4}');
        final y = (i ~/ 4) ~/ width;
        if (y < top) top = y;
        if (y > bottom) bottom = y;
      }
      expect(shown, greaterThan(0), reason: path);
      expect(bottom - top + 1, lessThanOrEqualTo((e.value * 22 / 24).round()), reason: path);
    }
  });

  test('I6 the adaptive icon: white background, no monochrome', () {
    // Expected (before the first run): mipmap-anydpi-v26/ic_launcher.xml
    // exists, has no <monochrome>, and its background is a colour that is
    // #FFFFFF; its foreground is ic_launcher_foreground, with no inset.
    // Result: first run (1 Jan 2027): the XML, colour and inset checks as
    // expected; the last check failed on the test itself: it looked for
    // "adaptive_icon_monochrome:" anywhere in pubspec.yaml and found the
    // comment that explains why there is none. It now looks for the key
    // only; the expected is the same. Second run: as expected.
    final xml = read('$res/mipmap-anydpi-v26/ic_launcher.xml');
    expect(xml, isNot(contains('<monochrome')));
    final bg = RegExp(r'<background android:drawable="@color/([a-z_]+)"\s*/>').firstMatch(xml);
    expect(bg, isNotNull);
    final colors = read('$res/values/colors.xml');
    expect(
        RegExp('<color name="${bg!.group(1)}">(#[0-9A-Fa-f]+)</color>')
            .firstMatch(colors)
            ?.group(1)
            ?.toUpperCase(),
        '#FFFFFF');
    expect(xml, contains('@drawable/ic_launcher_foreground'));
    expect(xml, contains('android:inset="0%"'));
    // a key, not the comment that says why there is none
    expect(read('pubspec.yaml'),
        isNot(matches(RegExp(r'^\s*adaptive_icon_monochrome\s*:', multiLine: true))));
  });

  test('I7 the iOS 1024 icon has no alpha', () {
    // Expected (before the first run): Icon-App-1024x1024@1x.png is a PNG
    // whose IHDR colour type is not 6 (RGBA) (nor 4, grey with alpha).
    // Result: as expected, first run (1 Jan 2027).
    final type = colourType('ios/Runner/Assets.xcassets/AppIcon.appiconset/Icon-App-1024x1024@1x.png');
    expect(type, isNot(anyOf(6, 4)));
  });

  testWidgets("I8 the Android launcher icon is Munji's, not Flutter's", (w) async {
    // Expected (before the first run): mipmap-xxxhdpi/ic_launcher.png is
    // no longer Flutter's (a 192 px palette PNG, colour type 3, on
    // transparent): it is 192 px, not a palette PNG, its corners are
    // opaque white, and its most common opaque colour other than white is
    // #00537A. (The sha256 before and after are in the review.)
    // Result: as expected, first run (1 Jan 2027).
    const path = '$res/mipmap-xxxhdpi/ic_launcher.png';
    expect(colourType(path), isNot(3));
    final (width, height, rgba) = await decode(w, path);
    expect((width, height), (192, 192));
    for (final p in [0, width - 1, (height - 1) * width, height * width - 1]) {
      expect(rgba.sublist(p * 4, p * 4 + 4), [255, 255, 255, 255], reason: 'corner $p');
    }
    expect(mostCommonOpaque(rgba), brandBlue);
  });

  testWidgets('I9 the 1024 sources: right size, the logo colour unchanged', (w) async {
    // Expected (before the first run): assets/brand/icon_full.png and
    // icon_foreground.png are 1024x1024; in each, the most common colour of
    // the opaque heart pixels is #00537A. icon_full has no alpha and opaque
    // white corners; icon_foreground's corners are transparent. Neither is
    // an app asset (pubspec.yaml lists no assets/brand/).
    // Result: as expected, first run (1 Jan 2027).
    for (final name in ['icon_full', 'icon_foreground']) {
      final path = 'assets/brand/$name.png';
      final (width, height, rgba) = await decode(w, path);
      expect((width, height), (1024, 1024), reason: path);
      expect(mostCommonOpaque(rgba), brandBlue, reason: path);
      expect(rgba[3], name == 'icon_full' ? 255 : 0, reason: '$path corner alpha');
    }
    expect(colourType('assets/brand/icon_full.png'), 2);
    expect(read('pubspec.yaml'), isNot(matches(RegExp(r'^\s*- assets/brand', multiLine: true))));
  });
}
