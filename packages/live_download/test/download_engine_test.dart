import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:live_download/live_download.dart';
import 'package:live_net/live_net.dart';
import 'package:test/test.dart';

/// LiveHttp over dart:io, so the engine talks to a real local HttpServer.
final class IoHttp implements LiveHttp {
  final HttpClient _client = HttpClient();

  @override
  Future<LiveStreamedResponse> open(LiveRequest request) async {
    final req = await _client.openUrl(request.method, request.url);
    request.headers.forEach(req.headers.set);
    final res = await req.close();
    final headers = <String, List<String>>{};
    res.headers.forEach((name, values) => headers[name.toLowerCase()] = values);
    return LiveStreamedResponse(
      status: res.statusCode,
      body: res,
      url: request.url,
      headers: headers,
      contentLength: res.contentLength < 0 ? null : res.contentLength,
    );
  }

  @override
  Future<LiveResponse> send(LiveRequest request) => open(request).then((r) => r.collect());

  @override
  void close() => _client.close(force: true);
}

final class MemoryStore implements DownloadStore {
  final Map<String, DownloadTask> rows = {};

  @override
  Future<List<DownloadTask>> loadAll() async => rows.values.toList();

  @override
  Future<void> save(DownloadTask task) async => rows[task.id] = task;

  @override
  Future<void> delete(String id) async => rows.remove(id);
}

Future<DownloadTask> untilStatus(DownloadEngine engine, String id, DownloadStatus status) async {
  final deadline = DateTime.now().add(const Duration(seconds: 20));
  while (true) {
    final task = engine.tasks.where((t) => t.id == id).firstOrNull;
    if (task != null && task.status == status) return task;
    if (DateTime.now().isAfter(deadline)) {
      throw StateError('task $id never reached $status (now ${task?.status}, error ${task?.error})');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  late HttpServer server;
  late Directory dir;
  late MemoryStore store;
  late IoHttp http;
  late DownloadEngine engine;
  late Uri base;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = Uri.parse('http://127.0.0.1:${server.port}');
    dir = await Directory.systemTemp.createTemp('live-download-test-');
    store = MemoryStore();
    http = IoHttp();
    engine = DownloadEngine(
      http: http,
      store: store,
      directory: Directory('${dir.path}/downloads'),
      retryDelay: const Duration(seconds: 1),
    );
  });

  tearDown(() async {
    await engine.dispose();
    http.close();
    await server.close(force: true);
    await dir.delete(recursive: true);
  });

  void serve(FutureOr<void> Function(HttpRequest request) handler) {
    server.listen((request) async {
      try {
        await handler(request);
      } on Object {
        // Client went away mid-answer (pause tests); nothing to do.
      }
    });
  }

  test('direct file downloads and lands on disk', () async {
    final body = List<int>.generate(100000, (i) => i % 251);
    serve((request) async {
      request.response
        ..headers.contentLength = body.length
        ..add(body);
      await request.response.close();
    });
    await engine.enqueue(id: 'a', source: 'youtube', kind: DownloadKind.file, title: 'A', url: '$base/movie.mp4');
    final done = await untilStatus(engine, 'a', DownloadStatus.done);
    expect(done.downloadedBytes, body.length);
    expect(await File(done.filePath).readAsBytes(), body);
    expect(store.rows['a']!.status, DownloadStatus.done);
  });

  test('pause keeps the partial and resume sends Range', () async {
    final body = List<int>.generate(60000, (i) => i % 253);
    final ranges = <String?>[];
    final gate = Completer<void>();
    var first = true;
    serve((request) async {
      ranges.add(request.headers.value('range'));
      final range = request.headers.value('range');
      if (range == null) {
        request.response.headers.contentLength = body.length;
        request.response.add(body.sublist(0, 20000));
        await request.response.flush();
        if (first) {
          first = false;
          await gate.future; // Stall so the test can pause mid-file.
        }
        request.response.add(body.sublist(20000));
      } else {
        final start = int.parse(RegExp(r'bytes=(\d+)-').firstMatch(range)!.group(1)!);
        request.response
          ..statusCode = 206
          ..headers.set('content-range', 'bytes $start-${body.length - 1}/${body.length}')
          ..headers.contentLength = body.length - start
          ..add(body.sublist(start));
      }
      await request.response.close();
    });
    await engine.enqueue(id: 'b', source: 'youtube', kind: DownloadKind.file, title: 'B', url: '$base/b.mp4');
    // Wait until some bytes are on disk, then pause.
    while (engine.tasks.single.downloadedBytes == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    await engine.pause('b');
    gate.complete();
    final paused = engine.tasks.single;
    expect(paused.status, DownloadStatus.paused);
    expect(paused.downloadedBytes, greaterThan(0));
    expect(paused.downloadedBytes, lessThan(body.length));

    await engine.resume('b');
    final done = await untilStatus(engine, 'b', DownloadStatus.done);
    expect(ranges.last, 'bytes=${paused.downloadedBytes}-');
    expect(done.rangeUnsupported, isFalse);
    expect(await File(done.filePath).readAsBytes(), body);
  });

  test('a server ignoring Range restarts and flags rangeUnsupported', () async {
    final body = utf8.encode('x' * 50000);
    final gate = Completer<void>();
    var calls = 0;
    serve((request) async {
      calls++;
      // Always 200 with the whole body, Range or not. First call stalls
      // after a prefix so the task can be paused with a partial.
      request.response.headers.contentLength = body.length;
      if (calls == 1) {
        request.response.add(body.sublist(0, 20000));
        await request.response.flush();
        await gate.future;
      }
      try {
        request.response.add(calls == 1 ? body.sublist(20000) : body);
        await request.response.close();
      } on Object {
        // Paused client is gone.
      }
    });
    await engine.enqueue(id: 'c', source: 'youtube', kind: DownloadKind.file, title: 'C', url: '$base/c.mp4');
    while (engine.tasks.single.downloadedBytes == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    await engine.pause('c');

    gate.complete();
    await engine.resume('c');

    final done = await untilStatus(engine, 'c', DownloadStatus.done);
    expect(done.rangeUnsupported, isTrue);
    expect(await File(done.filePath).readAsBytes(), body);
  });

  test('a failing server is retried and then succeeds', () async {
    var calls = 0;
    serve((request) async {
      calls++;
      if (calls < 3) {
        request.response.statusCode = 500;
      } else {
        final body = utf8.encode('recovered');
        request.response
          ..headers.contentLength = body.length
          ..add(body);
      }
      await request.response.close();
    });
    await engine.enqueue(id: 'd', source: 'youtube', kind: DownloadKind.file, title: 'D', url: '$base/d.mp4');
    final done = await untilStatus(engine, 'd', DownloadStatus.done);
    expect(calls, 3);
    expect(await File(done.filePath).readAsString(), 'recovered');
  });

  test('a permanently failing server ends failed with the http code', () async {
    serve((request) async {
      request.response.statusCode = 404;
      await request.response.close();
    });
    await engine.enqueue(id: 'e', source: 'youtube', kind: DownloadKind.file, title: 'E', url: '$base/e.mp4');
    final failed = await untilStatus(engine, 'e', DownloadStatus.failed);
    expect(failed.error, 'http_404');
  });

  test('HLS master picks a variant and merges segments in order', () async {
    final seg1 = utf8.encode('segment-one-');
    final seg2 = utf8.encode('segment-two');
    serve((request) async {
      final path = request.uri.path;
      final text = switch (path) {
        '/master.m3u8' =>
          '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=100\nlow.m3u8\n'
              '#EXT-X-STREAM-INF:BANDWIDTH=900\nhigh.m3u8\n',
        '/high.m3u8' => '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\ns1.ts\n#EXTINF:4,\ns2.ts\n#EXT-X-ENDLIST\n',
        '/low.m3u8' => '#EXTM3U\n#EXTINF:4,\nlow.ts\n#EXT-X-ENDLIST\n',
        _ => null,
      };
      if (text != null) {
        request.response.write(text);
      } else if (path == '/s1.ts') {
        request.response.add(seg1);
      } else if (path == '/s2.ts') {
        request.response.add(seg2);
      } else {
        request.response.statusCode = 404;
      }
      await request.response.close();
    });
    await engine.enqueue(id: 'f', source: 'youtube', kind: DownloadKind.hls, title: 'F', url: '$base/master.m3u8');
    final done = await untilStatus(engine, 'f', DownloadStatus.done);
    expect(done.segmentsDone, 2);
    expect(done.segmentsTotal, 2);
    expect(done.filePath.endsWith('.ts'), isTrue);
    expect(await File(done.filePath).readAsBytes(), [...seg1, ...seg2]);
  });

  test('encrypted and live HLS are refused honestly, not retried into a fake file', () async {
    serve((request) async {
      final text = request.uri.path.contains('enc')
          ? '#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI="key.bin"\n#EXTINF:4,\ns.ts\n#EXT-X-ENDLIST\n'
          : '#EXTM3U\n#EXTINF:4,\ns.ts\n';
      request.response.write(text);
      await request.response.close();
    });
    await engine.enqueue(id: 'g', source: 'youtube', kind: DownloadKind.hls, title: 'G', url: '$base/enc.m3u8');
    await engine.enqueue(id: 'h', source: 'youtube', kind: DownloadKind.hls, title: 'H', url: '$base/live.m3u8');
    expect((await untilStatus(engine, 'g', DownloadStatus.failed)).error, 'encrypted_hls');
    expect((await untilStatus(engine, 'h', DownloadStatus.failed)).error, 'live_hls');
    expect(engine.tasks.every((t) => t.filePath.isEmpty || !File(t.filePath).existsSync()), isTrue);
  });

  test('text tasks write a local file; delete removes file and row; usage counts bytes', () async {
    await engine.enqueue(id: 'i', source: 'youtube', kind: DownloadKind.text, title: '第一章', text: '正文内容');
    final done = await untilStatus(engine, 'i', DownloadStatus.done);
    expect(await File(done.filePath).readAsString(), '正文内容');
    expect(await engine.diskUsageBytes(), done.downloadedBytes);
    await engine.remove('i');
    expect(engine.tasks, isEmpty);
    expect(store.rows, isEmpty);
    expect(File(done.filePath).existsSync(), isFalse);
    expect(await engine.diskUsageBytes(), 0);
  });

  test('a running task restored from the store comes back paused', () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    store.rows['j'] = DownloadTask(
      id: 'j',
      source: 'youtube',
      kind: DownloadKind.file,
      title: 'J',
      createdAt: now,
      updatedAt: now,
      url: '$base/j.mp4',
      status: DownloadStatus.running,
      downloadedBytes: 10,
      totalBytes: 100,
    );
    await engine.init();
    expect(engine.tasks.single.status, DownloadStatus.paused);
    expect(store.rows['j']!.status, DownloadStatus.paused);
  });

  test('payload round-trips through fromStored', () {
    final now = DateTime.now().millisecondsSinceEpoch;
    final task = DownloadTask(
      id: 'k',
      source: 'youtube',
      kind: DownloadKind.hls,
      title: 'K',
      createdAt: now,
      updatedAt: now,
      url: 'https://example.invalid/k.m3u8',
      headers: const {'referer': 'https://example.invalid/'},
      status: DownloadStatus.paused,
      downloadedBytes: 5,
      filePath: '/tmp/k.ts',
      rangeUnsupported: true,
      segmentsDone: 2,
      segmentsTotal: 9,
    );
    final restored = DownloadTask.fromStored(
      id: task.id,
      source: task.source,
      kind: task.kind.name,
      title: task.title,
      payload: task.payloadJson,
      status: task.status.name,
      downloadedBytes: task.downloadedBytes,
      totalBytes: task.totalBytes,
      filePath: task.filePath,
      createdAt: task.createdAt,
      updatedAt: task.updatedAt,
    );
    expect(restored.url, task.url);
    expect(restored.headers, task.headers);
    expect(restored.rangeUnsupported, isTrue);
    expect(restored.segmentsDone, 2);
    expect(restored.segmentsTotal, 9);
    expect(restored.progress, closeTo(2 / 9, 0.001));
  });
}
