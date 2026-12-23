import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:live_download/live_download.dart';
import 'package:live_store/live_store.dart';
import 'package:path/path.dart' as p;
import 'package:swipe_flow/app/downloads.dart';
import 'package:swipe_flow/app/services.dart';
import 'package:swipe_flow/i18n/i18n.dart';
import 'package:swipe_flow/routes/app_navigator.dart';

/// Offline downloads are Android-only this stage: the queue, its entry
/// points and the manager page all check this first.
bool get offlineDownloadsSupported => Platform.isAndroid;

/// The `downloads` table (schema 10) as the engine's store.
final class _DownloadsTableStore implements DownloadStore {
  new(this._db);

  final StoreDatabase _db;

  @override
  Future<List<DownloadTask>> loadAll() async {
    final rows = await _db.rows('SELECT * FROM downloads ORDER BY created_at ASC');
    return [
      for (final row in rows)
        DownloadTask.fromStored(
          id: row.read<String>('id'),
          source: row.read<String>('source'),
          kind: row.read<String>('kind'),
          title: row.read<String>('title'),
          payload: row.read<String>('payload'),
          status: row.read<String>('status'),
          downloadedBytes: row.read<int>('downloaded_bytes'),
          totalBytes: row.read<int>('total_bytes'),
          filePath: row.read<String>('file_path'),
          createdAt: row.read<int>('created_at'),
          updatedAt: row.read<int>('updated_at'),
        ),
    ];
  }

  @override
  Future<void> save(DownloadTask task) => _db.write({StoreTables.downloads}, () async {
    await _db.run(
      'INSERT INTO downloads (id, source, kind, title, payload, status, downloaded_bytes, total_bytes, '
      'file_path, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(id) DO UPDATE SET source = excluded.source, kind = excluded.kind, title = excluded.title, '
      'payload = excluded.payload, status = excluded.status, downloaded_bytes = excluded.downloaded_bytes, '
      'total_bytes = excluded.total_bytes, file_path = excluded.file_path, updated_at = excluded.updated_at',
      [
        task.id,
        task.source,
        task.kind.name,
        task.title,
        task.payloadJson,
        task.status.name,
        task.downloadedBytes,
        task.totalBytes,
        task.filePath,
        task.createdAt,
        task.updatedAt,
      ],
    );
  });

  @override
  Future<void> delete(String id) => _db.write({StoreTables.downloads}, () async {
    await _db.run('DELETE FROM downloads WHERE id = ?', [id]);
  });
}

/// The one offline download engine of the app. New Android downloads go to
/// the public `Download/SwipeFlow` when the app may write there (the same
/// folder as backups), so finished files are visible in the file manager;
/// without storage access they stay in the app-private data folder. Existing
/// tasks keep their stored `filePath`.
final Provider<DownloadEngine> offlineDownloadsProvider = Provider((ref) {
  final services = ref.watch(appServicesProvider);
  final fallback = Directory(p.join(services.dataRoot.path, 'offline_downloads'));
  final engine = DownloadEngine(
    http: services.http,
    store: _DownloadsTableStore(services.store.database),
    directory: fallback,
    resolveDirectory: () => _resolveOfflineDownloadDirectory(fallback),
  );
  unawaited(engine.init());
  final keepAlive = _OfflineDownloadKeepAlive(engine);
  ref.onDispose(() {
    keepAlive.dispose();
    unawaited(engine.dispose());
  });
  return engine;
});

Future<Directory> _resolveOfflineDownloadDirectory(Directory fallback) async {
  if (Platform.isAndroid) {
    final public = Directory(androidPublicDownloadPath);
    if (await canWriteDirectory(public)) return public;
  }
  return fallback;
}

/// Stable dedupe id for one downloadable item of one source.
String offlineDownloadId(String source, String itemKey) =>
    '$source-${crypto.sha256.convert(utf8.encode(itemKey)).toString().substring(0, 24)}';

/// The kind a stream URL downloads as, or null when it is not an
/// http(s) media URL at all (a proxy ticket, a spider id, ...).
DownloadKind? offlineKindForUrl(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https') || uri.host.isEmpty) return null;
  return uri.path.toLowerCase().endsWith('.m3u8') ? DownloadKind.hls : DownloadKind.file;
}

/// Queues [url] for offline download and tells the user what happened.
/// Returns false (with an honest toast) when the URL cannot be
/// downloaded offline at all.
Future<bool> enqueueOfflineStream(
  WidgetRef ref, {
  required String source,
  required String itemKey,
  required String title,
  required String url,
  Map<String, String> headers = const {},
}) async {
  final kind = offlineKindForUrl(url);
  if (kind == null) {
    AppNavigator.toast(i18n('downloads_unsupported_url'));
    return false;
  }
  final engine = ref.read(offlineDownloadsProvider);
  final task = await engine.enqueue(
    id: offlineDownloadId(source, itemKey),
    source: source,
    kind: kind,
    title: title,
    url: url,
    headers: headers,
  );
  AppNavigator.toast(
    i18n(switch (task.status) {
      DownloadStatus.done => 'downloads_already_done',
      DownloadStatus.queued || DownloadStatus.running => 'downloads_queued',
      DownloadStatus.paused => 'downloads_already_paused',
      DownloadStatus.failed => 'downloads_queued',
    }),
  );
  return true;
}

/// Queues already-fetched [text] (a novel chapter) as a local file.
Future<void> enqueueOfflineText(
  WidgetRef ref, {
  required String source,
  required String itemKey,
  required String title,
  required String text,
}) async {
  final engine = ref.read(offlineDownloadsProvider);
  final task = await engine.enqueue(
    id: offlineDownloadId(source, itemKey),
    source: source,
    kind: DownloadKind.text,
    title: title,
    text: text,
  );
  AppNavigator.toast(i18n(task.status == DownloadStatus.done ? 'downloads_already_done' : 'downloads_queued'));
}

/// Human byte size for the manager page.
String formatDownloadBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  const units = ['KB', 'MB', 'GB', 'TB'];
  var value = bytes / 1024;
  var unit = units.first;
  for (final next in units.skip(1)) {
    if (value < 1024) break;
    value /= 1024;
    unit = next;
  }
  return '${value.toStringAsFixed(value >= 100 ? 0 : 1)} $unit';
}

/// The user-facing words for a task's failure code.
String downloadErrorText(String code) => switch (code) {
  'encrypted_hls' => i18n('downloads_error_encrypted'),
  'live_hls' => i18n('downloads_error_live'),
  'not_http' => i18n('downloads_unsupported_url'),
  'disk' => i18n('downloads_error_disk'),
  _ when code.startsWith('http_') => i18n('downloads_error_http', args: {'code': code.substring(5)}),
  _ => i18n('downloads_error_network'),
};

const MethodChannel _offlineDownloadChannel = MethodChannel('swipe_flow/offline_download');

/// Android foreground service for offline downloads: while any task is
/// queued or running it keeps the process (and CPU) alive in the
/// background or with the screen off and shows aggregate progress in
/// the notification shade; when the last active task finishes it posts
/// a completion notification and stops. Best effort: failures never
/// break the downloads, which stay resumable from their .part files.
final class _OfflineDownloadKeepAlive {
  new(this._engine) {
    if (!Platform.isAndroid) return;
    _subscription = _engine.changes.listen(_onTasks);
    _onTasks(_engine.tasks);
  }

  final DownloadEngine _engine;
  StreamSubscription<List<DownloadTask>>? _subscription;
  var _active = false;
  var _notifiedPercent = -2;
  final Set<String> _knownDone = {};
  final List<String> _pendingDoneTitles = [];

  void dispose() {
    unawaited(_subscription?.cancel());
    if (_active) unawaited(_call('stop'));
  }

  Future<void> _call(String method, {String? title, int? percent}) async {
    try {
      await _offlineDownloadChannel.invokeMethod<void>(method, {'title': ?title, 'percent': ?percent});
    } on Object {
      // No service (tests, restrictions): downloads continue regardless.
    }
  }

  void _onTasks(List<DownloadTask> tasks) {
    final active = tasks
        .where((t) => t.status == DownloadStatus.queued || t.status == DownloadStatus.running)
        .toList();
    final newlyDone = tasks
        .where((t) => t.status == DownloadStatus.done && !_knownDone.contains(t.id))
        .toList();
    if (_active) _pendingDoneTitles.addAll(newlyDone.map((t) => t.title));
    for (final task in tasks) {
      if (task.status == DownloadStatus.done) _knownDone.add(task.id);
    }
    if (active.isEmpty) {
      if (_active) {
        _active = false;
        _notifiedPercent = -2;
        if (_pendingDoneTitles.isNotEmpty) {
          final title = _pendingDoneTitles.last;
          _pendingDoneTitles.clear();
          unawaited(_call('complete', title: i18n('downloads_complete_notification', args: {'title': title})));
        } else {
          unawaited(_call('stop'));
        }
      }
      return;
    }
    _active = true;
    var downloaded = 0;
    var total = 0;
    var known = true;
    for (final task in active) {
      final progress = task.progress;
      if (progress == null) {
        known = false;
      } else {
        downloaded += (progress * 1000).round();
        total += 1000;
      }
    }
    final percent = known && total > 0 ? (downloaded * 100 ~/ total).clamp(0, 100) : -1;
    if (percent == _notifiedPercent) return;
    _notifiedPercent = percent;
    final title = active.length == 1
        ? i18n('downloads_downloading_notification', args: {'title': active.first.title})
        : i18n('downloads_downloading_many_notification', args: {'count': '${active.length}'});
    unawaited(_call('progress', title: title, percent: percent));
  }
}
