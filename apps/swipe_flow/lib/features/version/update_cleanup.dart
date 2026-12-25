import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:swipe_flow/shared/version/app_version.dart';

/// Matches only SwipeFlow installer APKs, whatever their case
/// (`SwipeFlow-6.2.1-6042-android-arm64-v8a-release.apk`).
final RegExp swipeFlowUpdateApkName = RegExp(r'^swipeflow-.*\.apk$', caseSensitive: false);

/// The version and build carried by an installer name, or null when the name
/// does not have them.
({String version, int build})? parseSwipeFlowUpdateApkName(String name) {
  final match = RegExp(r'^swipeflow-([^-]+)-(\d+)-', caseSensitive: false).firstMatch(name);
  if (match == null) return null;
  final build = int.tryParse(match.group(2)!);
  if (build == null) return null;
  return (version: match.group(1)!, build: build);
}

/// Whether the installer [name] is the installed version/build or older.
/// A name without a parseable version is never treated as stale.
bool isStaleSwipeFlowUpdateApk(String name, {required String installedVersion, required int installedBuild}) {
  final parsed = parseSwipeFlowUpdateApkName(name);
  if (parsed == null) return false;
  final newerVersion = isNewerVersion(parsed.version, installedVersion);
  final sameOrNewerVersion = !isNewerVersion(installedVersion, parsed.version);
  final newerBuild = sameOrNewerVersion && parsed.build > installedBuild;
  return !(newerVersion || newerBuild);
}

/// Deletes stale SwipeFlow installer APKs from [directories] only: files
/// whose name matches [swipeFlowUpdateApkName] and whose version/build is at
/// or older than [installedVersion] / [installedBuild]. A newer package (for
/// example one downloaded but not installed yet) always stays. Only regular
/// files directly inside each directory are considered; `.part` files, paths
/// in [keepPaths] (the package being downloaded) and every file whose name
/// does not match are untouched. Failures are reported to [onLog] and never
/// thrown.
Future<int> cleanupStaleUpdateApks({
  required Iterable<Directory> directories,
  required String installedVersion,
  required int installedBuild,
  Set<String> keepPaths = const {},
  void Function(String message, [Object? error])? onLog,
}) async {
  final keep = {for (final path in keepPaths) p.normalize(File(path).absolute.path)};
  final visited = <String>{};
  var removed = 0;
  for (final directory in directories) {
    final normalized = p.normalize(directory.absolute.path);
    if (!visited.add(normalized)) continue;
    final List<FileSystemEntity> entries;
    try {
      if (!await directory.exists()) continue;
      entries = await directory.list(followLinks: false).toList();
    } on Object catch (error) {
      onLog?.call('Could not scan update folder $normalized', error);
      continue;
    }
    for (final entry in entries) {
      if (entry is! File) continue;
      final name = p.basename(entry.path);
      if (!swipeFlowUpdateApkName.hasMatch(name)) continue;
      final lower = name.toLowerCase();
      if (lower.endsWith('.part') || lower.endsWith('.part.meta')) continue;
      if (keep.contains(p.normalize(entry.absolute.path))) continue;
      if (!isStaleSwipeFlowUpdateApk(name, installedVersion: installedVersion, installedBuild: installedBuild)) {
        continue;
      }
      try {
        await entry.delete();
        removed++;
        onLog?.call('Deleted update package ${entry.path}');
      } on Object catch (error) {
        onLog?.call('Could not delete update package ${entry.path}', error);
      }
    }
  }
  return removed;
}
