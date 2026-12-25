import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:swipe_flow/features/version/update_cleanup.dart';

Directory _temp() {
  final directory = Directory.systemTemp.createTempSync('update_cleanup_');
  addTearDown(() => directory.deleteSync(recursive: true));
  return directory;
}

File _touch(Directory directory, String name) =>
    File(p.join(directory.path, name))..writeAsStringSync('x');

void main() {
  test('parses and compares installer names', () {
    expect(parseSwipeFlowUpdateApkName('SwipeFlow-6.2.1-6042-android-arm64-v8a-release.apk'),
        (version: '6.2.1', build: 6042));
    expect(parseSwipeFlowUpdateApkName('swipeflow-6.2.1-6041-android-arm64-v8a-release.apk'),
        (version: '6.2.1', build: 6041));
    expect(parseSwipeFlowUpdateApkName('SwipeFlow-test.apk'), isNull);
    expect(swipeFlowUpdateApkName.hasMatch('SwipeFlow-6.2.1-6042-android-arm64-v8a-release.apk'), isTrue);
    expect(swipeFlowUpdateApkName.hasMatch('swipeflow-anything.apk'), isTrue);
    expect(swipeFlowUpdateApkName.hasMatch('Other-6.2.1.apk'), isFalse);
    expect(swipeFlowUpdateApkName.hasMatch('SwipeFlow-6.2.1-6042.apk.part'), isFalse);
    expect(
      isStaleSwipeFlowUpdateApk('SwipeFlow-6.2.1-6041-android-arm64-v8a-release.apk',
          installedVersion: '6.2.1', installedBuild: 6042),
      isTrue,
    );
    expect(
      isStaleSwipeFlowUpdateApk('SwipeFlow-6.2.1-6042-android-arm64-v8a-release.apk',
          installedVersion: '6.2.1', installedBuild: 6042),
      isTrue,
    );
    expect(
      isStaleSwipeFlowUpdateApk('SwipeFlow-6.2.1-6043-android-arm64-v8a-release.apk',
          installedVersion: '6.2.1', installedBuild: 6042),
      isFalse,
    );
    expect(
      isStaleSwipeFlowUpdateApk('SwipeFlow-6.3.0-1-android-arm64-v8a-release.apk',
          installedVersion: '6.2.1', installedBuild: 6042),
      isFalse,
    );
    expect(
      isStaleSwipeFlowUpdateApk('SwipeFlow-weird.apk', installedVersion: '6.2.1', installedBuild: 6042),
      isFalse,
    );
  });

  test('deletes only matching SwipeFlow APKs at or older than installed, skipping active and non-matching files', () async {
    final folder = _temp();
    final stale = _touch(folder, 'SwipeFlow-6.2.1-6041-android-arm64-v8a-release.apk');
    final current = _touch(folder, 'SwipeFlow-6.2.1-6042-android-arm64-v8a-release.apk');
    final lowercase = _touch(folder, 'swipeflow-6.2.1-6040-android-arm64-v8a-release.apk');
    final newer = _touch(folder, 'SwipeFlow-6.2.1-6043-android-arm64-v8a-release.apk');
    final active = _touch(folder, 'SwipeFlow-6.2.1-6000-android-arm64-v8a-release.apk');
    final part = _touch(folder, 'SwipeFlow-6.2.1-6041-android-arm64-v8a-release.apk.part');
    final otherApk = _touch(folder, 'OtherApp-1.0.apk');
    final video = _touch(folder, 'SwipeFlow-recording.mp4');

    final removed = await cleanupStaleUpdateApks(
      directories: [folder, folder, Directory(p.join(folder.path, 'missing'))],
      installedVersion: '6.2.1',
      installedBuild: 6042,
      keepPaths: {active.path},
    );

    expect(removed, 3);
    expect(stale.existsSync(), isFalse);
    expect(current.existsSync(), isFalse);
    expect(lowercase.existsSync(), isFalse);
    expect(newer.existsSync(), isTrue);
    expect(active.existsSync(), isTrue);
    expect(part.existsSync(), isTrue);
    expect(otherApk.existsSync(), isTrue);
    expect(video.existsSync(), isTrue);
  });

  test('cleans both the dedicated update folder and the legacy public folder', () async {
    final root = _temp();
    final updates = Directory(p.join(root.path, 'updates'))..createSync();
    final legacy = Directory(p.join(root.path, 'legacy'))..createSync();
    final updateOld = _touch(updates, 'SwipeFlow-6.2.1-6041-android-arm64-v8a-release.apk');
    final legacyOld = _touch(legacy, 'SwipeFlow-6.2.1-6030-android-arm64-v8a-release.apk');
    final legacyNew = _touch(legacy, 'SwipeFlow-6.2.1-6043-android-arm64-v8a-release.apk');
    final legacyUser = _touch(legacy, 'backup.zip');

    final removed = await cleanupStaleUpdateApks(
      directories: [updates, legacy],
      installedVersion: '6.2.1',
      installedBuild: 6042,
    );

    expect(removed, 2);
    expect(updateOld.existsSync(), isFalse);
    expect(legacyOld.existsSync(), isFalse);
    expect(legacyNew.existsSync(), isTrue);
    expect(legacyUser.existsSync(), isTrue);
  });
}
