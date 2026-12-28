import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:live_download/src/hls_playlist.dart';
import 'package:live_net/live_net.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

/// What one offline download fetches.
enum DownloadKind {
  /// One direct media file (MP4 and friends), resumed with HTTP Range.
  file,

  /// An unencrypted VOD HLS stream, merged segment by segment.
  hls,

  /// Plain text already in hand (a novel chapter), written to a file.
  text,
}

/// Where one download stands.
enum DownloadStatus {
  /// Waiting for a free slot.
  queued,

  /// Fetching now.
  running,

  /// Stopped by the user (or by an app restart); resumable.
  paused,

  /// Gave up after retries, or refused as unsupported; retryable by hand.
  failed,

  /// Finished; [DownloadTask.filePath] is the local file.
  done,
}

/// One queued/finished offline download. Immutable; the engine replaces
/// tasks as they progress and persists every meaningful change.
@immutable
final class DownloadTask {
  /// Creates a task.
  const new({
    required this.id,
    required this.source,
    required this.kind,
    required this.title,
    required this.createdAt,
    required this.updatedAt,
    this.url = '',
    this.headers = const {},
    this.text = '',
    this.status = DownloadStatus.queued,
    this.downloadedBytes = 0,
    this.totalBytes = 0,
    this.filePath = '',
    this.error = '',
    this.rangeUnsupported = false,
    this.segmentsDone = 0,
    this.segmentsTotal = 0,
  });

  /// Rebuilds a task from its stored columns plus [payloadJson].
  factory fromStored({
    required String id,
    required String source,
    required String kind,
    required String title,
    required String payload,
    required String status,
    required int downloadedBytes,
    required int totalBytes,
    required String filePath,
    required int createdAt,
    required int updatedAt,
  }) {
    var map = const <String, Object?>{};
    try {
      final decoded = jsonDecode(payload);
      if (decoded is Map<String, Object?>) map = decoded;
    } on FormatException {
      // A corrupt payload loses the URL; the task then fails honestly
      // as not_http instead of crashing the queue.
    }
    final rawHeaders = map['headers'];
    return DownloadTask(
      id: id,
      source: source,
      kind: DownloadKind.values.firstWhere((k) => k.name == kind, orElse: () => DownloadKind.file),
      title: title,
      createdAt: createdAt,
      updatedAt: updatedAt,
      url: '${map['url'] ?? ''}',
      headers: rawHeaders is Map ? {for (final e in rawHeaders.entries) '${e.key}': '${e.value}'} : const {},
      text: '${map['text'] ?? ''}',
      status: DownloadStatus.values.firstWhere((s) => s.name == status, orElse: () => DownloadStatus.paused),
      downloadedBytes: downloadedBytes,
      totalBytes: totalBytes,
      filePath: filePath,
      error: '${map['error'] ?? ''}',
      rangeUnsupported: map['rangeUnsupported'] == true,
      segmentsDone: (map['segmentsDone'] as num?)?.toInt() ?? 0,
      segmentsTotal: (map['segmentsTotal'] as num?)?.toInt() ?? 0,
    );
  }

  /// Stable id chosen by the caller (dedupe key, e.g. source + work +
  /// episode); also the local file's base name after sanitising.
  final String id;

  /// Source id (`youtube`, `hongguo`, ...);
  /// doubles as the transport site for proxy routing.
  final String source;

  /// What is fetched.
  final DownloadKind kind;

  /// Display title (work + episode/chapter).
  final String title;

  /// Source URL for [DownloadKind.file]/[DownloadKind.hls]; may expire,
  /// a failed task re-queued by hand should be given a fresh one.
  final String url;

  /// Headers the media CDN requires.
  final Map<String, String> headers;

  /// Body for [DownloadKind.text].
  final String text;

  /// Current state.
  final DownloadStatus status;

  /// Bytes on disk so far.
  final int downloadedBytes;

  /// Whole size when known, 0 when unknown (HLS, chunked files).
  final int totalBytes;

  /// Finished file path; for an unfinished task, the path it will land
  /// at (the partial is that path plus `.part`), empty until known.
  final String filePath;

  /// Failure code of the last attempt (`http_404`, `network`,
  /// `encrypted_hls`, `live_hls`, `not_http`, `disk`, ...), empty when
  /// none. The UI maps known codes to words.
  final String error;

  /// The server ignored a Range request, so a resume had to restart
  /// from zero; shown in the UI instead of pretending to resume.
  final bool rangeUnsupported;

  /// HLS segments merged so far.
  final int segmentsDone;

  /// HLS segments in total, 0 until the playlist is read.
  final int segmentsTotal;

  /// When the task was queued (epoch milliseconds).
  final int createdAt;

  /// When the task last changed (epoch milliseconds).
  final int updatedAt;

  /// 0..1 progress when a total is known, else null (indeterminate).
  double? get progress {
    if (status == DownloadStatus.done) return 1;
    if (kind == DownloadKind.hls && segmentsTotal > 0) return segmentsDone / segmentsTotal;
    if (totalBytes > 0) return (downloadedBytes / totalBytes).clamp(0, 1);
    return null;
  }

  /// A copy with the given fields replaced.
  DownloadTask copyWith({
    String? url,
    Map<String, String>? headers,
    DownloadStatus? status,
    int? downloadedBytes,
    int? totalBytes,
    String? filePath,
    String? error,
    bool? rangeUnsupported,
    int? segmentsDone,
    int? segmentsTotal,
    int? updatedAt,
  }) => DownloadTask(
    id: id,
    source: source,
    kind: kind,
    title: title,
    createdAt: createdAt,
    updatedAt: updatedAt ?? DateTime.now().millisecondsSinceEpoch,
    url: url ?? this.url,
    headers: headers ?? this.headers,
    text: text,
    status: status ?? this.status,
    downloadedBytes: downloadedBytes ?? this.downloadedBytes,
    totalBytes: totalBytes ?? this.totalBytes,
    filePath: filePath ?? this.filePath,
    error: error ?? this.error,
    rangeUnsupported: rangeUnsupported ?? this.rangeUnsupported,
    segmentsDone: segmentsDone ?? this.segmentsDone,
    segmentsTotal: segmentsTotal ?? this.segmentsTotal,
  );

  /// The engine bookkeeping persisted alongside the row (the store keeps
  /// the display columns; this JSON is the rest).
  String get payloadJson => jsonEncode({
    'url': url,
    'headers': headers,
    'text': text,
    'error': error,
    'rangeUnsupported': rangeUnsupported,
    'segmentsDone': segmentsDone,
    'segmentsTotal': segmentsTotal,
  });
}

/// Persistence the engine needs; the app implements it over the
/// `downloads` table, tests over a map.
abstract interface class DownloadStore {
  /// Every stored task, any order.
  Future<List<DownloadTask>> loadAll();

  /// Inserts or replaces [task].
  Future<void> save(DownloadTask task);

  /// Drops the row of [id] (files are the engine's job).
  Future<void> delete(String id);
}

/// A download that can never succeed as asked (encrypted/live HLS, a
/// non-HTTP URL); not retried automatically.
final class DownloadUnsupported implements Exception {
  /// Creates the refusal with a stable [code] for the UI.
  const new(this.code);

  /// `encrypted_hls`, `live_hls` or `not_http`.
  final String code;

  @override
  String toString() => 'DownloadUnsupported($code)';
}

final class _Failure implements Exception {
  const new(this.code);
  final String code;
  @override
  String toString() => code;
}

/// The offline download queue: at most [maxConcurrent] fetches at once,
/// pause/resume (HTTP Range for files, segment index for HLS), bounded
/// automatic retries, delete with files, and disk-usage accounting.
///
/// Platform gating (Android only) is the app's job; this engine is plain
/// Dart over the injected transport, so the app proxy applies per site.
final class DownloadEngine {
  /// Creates an engine writing into [directory] (created on demand). If
  /// [resolveDirectory] is given, [init] awaits it before loading tasks and
  /// uses its result as the folder; [directory] stays the fallback.
  new({
    required this.http,
    required this.store,
    required Directory directory,
    Future<Directory> Function()? resolveDirectory,
    this.maxConcurrent = 2,
    this.maxAttempts = 3,
    this.retryDelay = const Duration(seconds: 2),
    this.requestTimeout = const Duration(seconds: 30),
  }) : _directory = directory,
       _resolveDirectory = resolveDirectory;

  /// Transport (the app's client, so the app proxy applies).
  final LiveHttp http;

  /// Row persistence.
  final DownloadStore store;

  Directory _directory;
  final Future<Directory> Function()? _resolveDirectory;

  /// Folder finished files and `.part` partials live in.
  Directory get directory => _directory;

  /// Fetches at once; kept small so playback keeps its bandwidth.
  final int maxConcurrent;

  /// Automatic attempts per run before a task is marked failed.
  final int maxAttempts;

  /// Base delay between automatic attempts (multiplied by attempt).
  final Duration retryDelay;

  /// Header/gap timeout of each request.
  final Duration requestTimeout;

  final Map<String, DownloadTask> _tasks = {};
  final Map<String, CancelToken> _running = {};
  final Map<String, Future<void>> _runs = {};
  final Set<String> _removed = {};
  final StreamController<List<DownloadTask>> _changes = StreamController.broadcast();

  /// Unpersisted chunk progress is throttled: one change event at most every
  /// [_progressEmitInterval] or [_progressEmitBytes] per task, so a 64 KB
  /// chunk loop no longer rebuilds the download page and stats files per chunk.
  static const Duration _progressEmitInterval = Duration(milliseconds: 200);
  static const int _progressEmitBytes = 256 * 1024;
  final Map<String, ({int bytes, int atMs})> _lastProgressEmit = {};
  var _initialised = false;
  Future<void>? _initializing;
  var _disposed = false;

  /// All tasks, oldest first.
  List<DownloadTask> get tasks {
    final list = _tasks.values.toList()..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    return List.unmodifiable(list);
  }

  /// The task list after every change.
  Stream<List<DownloadTask>> get changes => _changes.stream;

  /// Loads stored tasks. A task left `running` by a previous process
  /// becomes `paused` (its partial is kept for resume); `queued` tasks
  /// start again on their own.
  Future<void> init() {
    if (_initialised) return Future.value();
    return _initializing ??= _initialize();
  }

  Future<void> _initialize() async {
    final resolve = _resolveDirectory;
    if (resolve != null) {
      try {
        _directory = await resolve();
      } on Object {
        // Keep the directory passed to the constructor.
      }
    }
    for (final task in await store.loadAll()) {
      final restored = task.status == DownloadStatus.running ? task.copyWith(status: DownloadStatus.paused) : task;
      _tasks[task.id] = restored;
      if (restored.status != task.status) await store.save(restored);
    }
    _initialised = true;
    _emit();
    _pump();
  }

  /// Queues a download, or returns the existing task with [id] when it
  /// is already queued/running/paused/done. A failed task is re-queued
  /// with the fresh [url]/[headers] (source URLs expire).
  Future<DownloadTask> enqueue({
    required String id,
    required String source,
    required DownloadKind kind,
    required String title,
    String url = '',
    Map<String, String> headers = const {},
    String text = '',
  }) async {
    await init();
    final existing = _tasks[id];
    if (existing != null && existing.status != DownloadStatus.failed) return existing;
    final now = DateTime.now().millisecondsSinceEpoch;
    final task = existing == null
        ? DownloadTask(
            id: id,
            source: source,
            kind: kind,
            title: title,
            createdAt: now,
            updatedAt: now,
            url: url,
            headers: headers,
            text: text,
          )
        : existing.copyWith(url: url, headers: headers, status: DownloadStatus.queued, error: '');
    _removed.remove(id);
    await _put(task, persist: true);
    _pump();
    return task;
  }

  /// Pauses [id]: a running fetch stops and keeps its partial; a queued
  /// task simply waits. No-op for done/failed tasks.
  Future<void> pause(String id) async {
    final task = _tasks[id];
    if (task == null || task.status == DownloadStatus.done || task.status == DownloadStatus.failed) return;
    if (task.status == DownloadStatus.running) {
      _running[id]?.cancel();
      await _runs[id];
    } else if (task.status == DownloadStatus.queued) {
      await _put(task.copyWith(status: DownloadStatus.paused), persist: true);
    }
  }

  /// Resumes or retries [id] (paused/failed tasks), optionally with a
  /// fresh [url]/[headers] when the stored ones expired.
  Future<void> resume(String id, {String? url, Map<String, String>? headers}) async {
    final task = _tasks[id];
    if (task == null || task.status == DownloadStatus.done || task.status == DownloadStatus.running) return;
    await _put(task.copyWith(url: url, headers: headers, status: DownloadStatus.queued, error: ''), persist: true);
    _pump();
  }

  /// Deletes [id] entirely: stops a running fetch, removes the finished
  /// file and any partial, and drops the row.
  Future<void> remove(String id) async {
    final task = _tasks[id];
    if (task == null) return;
    _removed.add(id);
    _lastProgressEmit.remove(id);
    if (task.status == DownloadStatus.running) {
      _running[id]?.cancel();
      await _runs[id];
    }
    _tasks.remove(id);
    await store.delete(id);
    for (final path in [task.filePath, if (task.filePath.isNotEmpty) '${task.filePath}.part']) {
      if (path.isEmpty) continue;
      try {
        final file = File(path);
        if (file.existsSync()) await file.delete();
      } on FileSystemException {
        // Already gone or locked; the row is dropped either way.
      }
    }
    _emit();
    _pump();
  }

  /// Bytes the downloads folder holds for these tasks (finished files
  /// plus partials), measured on disk.
  Future<int> diskUsageBytes() async {
    var total = 0;
    for (final task in _tasks.values) {
      for (final path in [task.filePath, if (task.filePath.isNotEmpty) '${task.filePath}.part']) {
        if (path.isEmpty) continue;
        final file = File(path);
        if (file.existsSync()) total += await file.length();
      }
    }
    return total;
  }

  /// Stops everything without changing stored states (app shutdown);
  /// running tasks come back as paused on the next [init].
  Future<void> dispose() async {
    _disposed = true;
    for (final token in _running.values) {
      token.cancel();
    }
    await Future.wait(_runs.values.toList());
    await _changes.close();
  }

  void _emit() {
    if (!_changes.isClosed) _changes.add(tasks);
  }

  Future<void> _put(DownloadTask task, {bool persist = false}) async {
    if (_removed.contains(task.id)) return;
    final previous = _tasks[task.id];
    _tasks[task.id] = task;
    if (persist) {
      _lastProgressEmit.remove(task.id);
      _emit();
      await store.save(task);
      return;
    }
    // Progress-only update: emit on the first change, a state change, a
    // backward jump (restart), or once the throttle window or byte step opens;
    // the task map itself always holds the latest bytes.
    final now = DateTime.now().millisecondsSinceEpoch;
    final last = _lastProgressEmit[task.id];
    final changedState = previous != null && previous.status != task.status;
    final bytes = task.downloadedBytes;
    if (last == null ||
        changedState ||
        now - last.atMs >= _progressEmitInterval.inMilliseconds ||
        bytes - last.bytes >= _progressEmitBytes ||
        bytes < last.bytes) {
      _lastProgressEmit[task.id] = (bytes: bytes, atMs: now);
      _emit();
    }
  }

  void _pump() {
    if (_disposed || !_initialised) return;
    var running = _running.length;
    for (final task in tasks) {
      if (running >= maxConcurrent) return;
      if (task.status != DownloadStatus.queued || _running.containsKey(task.id)) continue;
      running++;
      final token = CancelToken();
      _running[task.id] = token;
      final run = _run(task.id, token).whenComplete(() {
        _running.remove(task.id);
        _runs.remove(task.id)?.ignore();
        _pump();
      });
      _runs[task.id] = run;
      unawaited(run);
    }
  }

  Future<void> _run(String id, CancelToken token) async {
    var task = _tasks[id];
    if (task == null) return;
    await _put(task.copyWith(status: DownloadStatus.running, error: ''), persist: true);
    Object? lastError;
    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
      if (token.isCancelled) break;
      try {
        task = _tasks[id]!;
        final done = await switch (task.kind) {
          DownloadKind.file => _downloadFile(task, token),
          DownloadKind.hls => _downloadHls(task, token),
          DownloadKind.text => _writeText(task),
        };
        if (_removed.contains(id)) return;
        await _put(done.copyWith(status: DownloadStatus.done, error: ''), persist: true);
        return;
      } on DownloadUnsupported catch (e) {
        if (_removed.contains(id)) return;
        await _put(_tasks[id]!.copyWith(status: DownloadStatus.failed, error: e.code), persist: true);
        return;
      } on Object catch (e) {
        lastError = e;
        if (token.isCancelled) break;
        if (attempt < maxAttempts) {
          await _wait(retryDelay * attempt, token);
        }
      }
    }
    if (_removed.contains(id) || _disposed) return;
    final current = _tasks[id];
    if (current == null) return;
    if (token.isCancelled) {
      await _put(current.copyWith(status: DownloadStatus.paused), persist: true);
    } else {
      await _put(current.copyWith(status: DownloadStatus.failed, error: _errorCode(lastError)), persist: true);
    }
  }

  Future<void> _wait(Duration delay, CancelToken token) async {
    if (delay <= Duration.zero) return;
    await Future.any([Future<void>.delayed(delay), token.whenCancelled]);
  }

  String _errorCode(Object? error) => switch (error) {
    _Failure(:final code) => code,
    TransportFailure() => 'network',
    TimeoutException() => 'network',
    FileSystemException() => 'disk',
    _ => 'network',
  };

  String _filePathFor(DownloadTask task, String extension) {
    final safe = task.id.replaceAll(RegExp('[^A-Za-z0-9._-]'), '_');
    return p.join(directory.path, '$safe.$extension');
  }

  Future<DownloadTask> _writeText(DownloadTask task) async {
    await directory.create(recursive: true);
    final path = task.filePath.isNotEmpty ? task.filePath : _filePathFor(task, 'txt');
    final bytes = utf8.encode(task.text);
    await File(path).writeAsBytes(bytes, flush: true);
    return task.copyWith(filePath: path, downloadedBytes: bytes.length, totalBytes: bytes.length);
  }

  Uri _httpUri(DownloadTask task) {
    final uri = Uri.tryParse(task.url);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https') || uri.host.isEmpty) {
      throw const DownloadUnsupported('not_http');
    }
    return uri;
  }

  Future<LiveStreamedResponse> _open(
    DownloadTask task,
    Uri url,
    CancelToken token, {
    Map<String, String> extra = const {},
  }) {
    return http.open(
      LiveRequest(
        site: task.source,
        url: url,
        headers: {...task.headers, ...extra},
        timeout: requestTimeout,
        cancel: token,
      ),
    );
  }

  /// Body chunks, stopping promptly when [token] cancels even if the
  /// server stalls between chunks.
  Stream<List<int>> _chunks(Stream<List<int>> body, CancelToken token) async* {
    final iterator = StreamIterator(body);
    Completer<bool>? cancelled;
    final cancelWatch = token.whenCancelled.asStream().listen((_) {
      final pending = cancelled;
      cancelled = null;
      if (pending != null && !pending.isCompleted) pending.complete(false);
    });
    try {
      while (true) {
        if (token.isCancelled) throw const _Failure('cancelled');
        final move = iterator.moveNext();
        // If cancellation wins the race, a late error from the response is
        // dropped rather than left unhandled.
        unawaited(move.catchError((Object _) => false));
        final race = cancelled ??= Completer<bool>();
        final hasNext = await Future.any([move, race.future]);
        if (identical(cancelled, race)) cancelled = null;
        if (token.isCancelled) throw const _Failure('cancelled');
        if (!hasNext) break;
        yield iterator.current;
      }
    } finally {
      await cancelWatch.cancel();
      // Do not await: cancelling a stalled response can wait for the
      // server, and pause must stop now. Late chunks are dropped.
      unawaited(iterator.cancel().catchError((Object _) {}));
    }
  }

  /// Direct file with Range resume. A server that answers 200 to a
  /// Range request restarts the file and sets `rangeUnsupported` so the
  /// UI can say so; a short body is a retryable failure and the next
  /// attempt resumes from the partial.
  Future<DownloadTask> _downloadFile(DownloadTask task, CancelToken token) async {
    final uri = _httpUri(task);
    await directory.create(recursive: true);
    var current = task;
    if (current.filePath.isEmpty) {
      final ext = p.extension(uri.path).replaceFirst('.', '').toLowerCase();
      const known = {'mp4', 'mkv', 'webm', 'mov', 'm4v', 'ts', 'mp3', 'm4a'};
      current = current.copyWith(filePath: _filePathFor(current, known.contains(ext) ? ext : 'mp4'));
      await _put(current, persist: true);
    }
    final part = File('${current.filePath}.part');
    var have = part.existsSync() ? await part.length() : 0;
    final response = await _open(current, uri, token, extra: {if (have > 0) 'range': 'bytes=$have-'});
    var subscribed = false;
    try {
      if (response.status == 416 && have > 0 && current.totalBytes > 0 && have >= current.totalBytes) {
        await response.discard();
        subscribed = true;
        return await _promote(current, part, have);
      }
      if (response.status != 200 && response.status != 206) {
        throw _Failure('http_${response.status}');
      }
      var total = current.totalBytes;
      var append = false;
      if (response.status == 206) {
        final range = response.header('content-range') ?? '';
        final match = RegExp(r'^bytes (\d+)-(\d+)/(\d+|\*)$').firstMatch(range);
        final start = int.tryParse(match?.group(1) ?? '');
        if (start != have) throw const _Failure('bad_range');
        final whole = int.tryParse(match?.group(3) ?? '');
        if (whole != null) total = whole;
        append = have > 0;
      } else {
        // 200: whole file. With a partial in hand the server ignored
        // Range — restart honestly and flag it.
        if (have > 0) {
          current = current.copyWith(rangeUnsupported: true);
          have = 0;
        }
        total = response.contentLength ?? total;
      }
      current = current.copyWith(downloadedBytes: have, totalBytes: total);
      await _put(current, persist: true);
      var received = have;
      var lastPersisted = received;
      final sink = await part.open(mode: append ? FileMode.append : FileMode.write);
      subscribed = true;
      try {
        await for (final chunk in _chunks(response.body, token)) {
          await sink.writeFrom(chunk);
          received += chunk.length;
          if (received - lastPersisted >= 512 * 1024) {
            lastPersisted = received;
            current = current.copyWith(downloadedBytes: received);
            await _put(current, persist: true);
          } else {
            current = current.copyWith(downloadedBytes: received);
            await _put(current);
          }
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      if (token.isCancelled) throw const _Failure('cancelled');
      if (received == 0) throw const _Failure('empty_body');
      if (total > 0 && received < total) throw const _Failure('short_body');
      return await _promote(
        current.copyWith(downloadedBytes: received, totalBytes: total > 0 ? total : received),
        part,
        received,
      );
    } finally {
      if (!subscribed) await response.discard();
      final latest = _tasks[task.id];
      if (latest != null && part.existsSync()) {
        await _put(latest.copyWith(downloadedBytes: await part.length()), persist: true);
      }
    }
  }

  Future<DownloadTask> _promote(DownloadTask task, File part, int bytes) async {
    final target = File(task.filePath);
    if (target.existsSync()) await target.delete();
    await part.rename(target.path);
    return task.copyWith(downloadedBytes: bytes, totalBytes: task.totalBytes > 0 ? task.totalBytes : bytes);
  }

  /// Unencrypted VOD HLS: fetch the (variant) playlist, then append
  /// segments in order. Resume re-reads the playlist and continues at
  /// the recorded segment, truncating any half-written segment first.
  /// Encrypted and live playlists are refused, never faked.
  Future<DownloadTask> _downloadHls(DownloadTask task, CancelToken token) async {
    var uri = _httpUri(task);
    await directory.create(recursive: true);
    var playlist = await _fetchPlaylist(task, uri, token);
    if (playlist.isMaster) {
      uri = playlist.variantUrl!;
      playlist = await _fetchPlaylist(task, uri, token);
    }
    if (playlist.encrypted) throw const DownloadUnsupported('encrypted_hls');
    if (playlist.live) throw const DownloadUnsupported('live_hls');
    if (playlist.segments.isEmpty) throw const _Failure('empty_playlist');

    var current = task;
    if (current.filePath.isEmpty) {
      final first = playlist.segments.first.url.path.toLowerCase();
      final ext = first.endsWith('.m4s') || first.endsWith('.mp4') ? 'mp4' : 'ts';
      current = current.copyWith(filePath: _filePathFor(current, ext));
    }
    final part = File('${current.filePath}.part');
    var done = current.segmentsDone.clamp(0, playlist.segments.length);
    if (done > 0 && (!part.existsSync() || await part.length() < current.downloadedBytes)) {
      // Partial vanished or shrank: start over rather than splice.
      done = 0;
      current = current.copyWith(downloadedBytes: 0, segmentsDone: 0);
    }
    if (part.existsSync() && await part.length() > current.downloadedBytes) {
      final raf = await part.open(mode: FileMode.append);
      try {
        await raf.truncate(current.downloadedBytes);
      } finally {
        await raf.close();
      }
    }
    current = current.copyWith(segmentsTotal: playlist.segments.length, segmentsDone: done);
    await _put(current, persist: true);

    final sink = await part.open(mode: done > 0 ? FileMode.append : FileMode.write);
    try {
      for (var i = done; i < playlist.segments.length; i++) {
        if (token.isCancelled) throw const _Failure('cancelled');
        final segment = playlist.segments[i];
        final extra = <String, String>{
          if (segment.byteRangeOffset != null && segment.byteRangeLength != null)
            'range': 'bytes=${segment.byteRangeOffset}-${segment.byteRangeOffset! + segment.byteRangeLength! - 1}',
        };
        final response = await _open(current, segment.url, token, extra: extra);
        var subscribed = false;
        try {
          if (response.status != 200 && response.status != 206) {
            throw _Failure('http_${response.status}');
          }
          subscribed = true;
          await for (final chunk in _chunks(response.body, token)) {
            await sink.writeFrom(chunk);
            current = current.copyWith(downloadedBytes: current.downloadedBytes + chunk.length);
          }
        } finally {
          if (!subscribed) await response.discard();
        }
        await sink.flush();
        current = current.copyWith(segmentsDone: i + 1);
        await _put(current, persist: true);
      }
    } finally {
      await sink.close();
      final latest = _tasks[task.id];
      if (latest != null && current.segmentsDone > latest.segmentsDone) {
        await _put(
          latest.copyWith(segmentsDone: current.segmentsDone, downloadedBytes: current.downloadedBytes),
          persist: true,
        );
      }
    }
    if (token.isCancelled) throw const _Failure('cancelled');
    if (current.downloadedBytes == 0) throw const _Failure('empty_body');
    return await _promote(current, part, current.downloadedBytes);
  }

  Future<HlsPlaylist> _fetchPlaylist(DownloadTask task, Uri uri, CancelToken token) async {
    final response = await _open(task, uri, token);
    if (response.status != 200) {
      await response.discard();
      throw _Failure('http_${response.status}');
    }
    final collected = await response.collect();
    try {
      return parseHlsPlaylist(utf8.decode(collected.bytes, allowMalformed: true), collected.url);
    } on FormatException {
      throw const _Failure('bad_playlist');
    }
  }
}
