import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_download/live_download.dart';
import 'package:material_ui/material_ui.dart';
import 'package:swipe_flow/features/downloads/downloads_page.dart';
import 'package:swipe_flow/shared/downloads/offline_downloads.dart';

import '../../support.dart';

final class _MemoryStore implements DownloadStore {
  final Map<String, DownloadTask> rows = {};

  @override
  Future<List<DownloadTask>> loadAll() async => rows.values.toList();

  @override
  Future<void> save(DownloadTask task) async => rows[task.id] = task;

  @override
  Future<void> delete(String id) async => rows.remove(id);
}

void main() {
  testWidgets('manager lists tasks with usage and opens a downloaded chapter offline', (tester) async {
    final dir = await Directory.systemTemp.createTemp('downloads-page-test-');
    addTearDown(() => dir.delete(recursive: true));
    final store = _MemoryStore();
    final now = DateTime.now().millisecondsSinceEpoch;
    store.rows['paused-1'] = DownloadTask(
      id: 'paused-1',
      source: 'youtube',
      kind: DownloadKind.hls,
      title: '某剧 · 第 3 集',
      createdAt: now,
      updatedAt: now,
      url: 'https://example.invalid/ep3.m3u8',
      status: DownloadStatus.paused,
      downloadedBytes: 1024,
      segmentsDone: 2,
      segmentsTotal: 10,
    );
    final engine = DownloadEngine(http: NoNetworkHttp(), store: store, directory: Directory('${dir.path}/dl'));
    addTearDown(engine.dispose);
    await engine.enqueue(
      id: 'chapter-1',
      source: 'hongguo',
      kind: DownloadKind.text,
      title: '某书 · 第一章',
      text: '第一章\n\n正文内容在这里。',
    );
    // Let the text task finish writing.
    for (var i = 0; i < 50 && engine.tasks.firstWhere((t) => t.id == 'chapter-1').status != DownloadStatus.done; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(engine.tasks.firstWhere((t) => t.id == 'chapter-1').status, DownloadStatus.done);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [offlineDownloadsProvider.overrideWithValue(engine)],
        child: const MaterialApp(home: DownloadsPage()),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expect(find.text('downloads_title'), findsOneWidget);
    expect(find.text('某剧 · 第 3 集'), findsOneWidget);
    expect(find.text('某书 · 第一章'), findsOneWidget);
    expect(find.textContaining('downloads_status_paused'), findsOneWidget);
    expect(find.textContaining('downloads_status_done'), findsOneWidget);

    await tester.tap(find.text('某书 · 第一章'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.textContaining('正文内容在这里'), findsOneWidget);
  });

  test('kind detection and byte formatting', () {
    expect(offlineKindForUrl('https://cdn.example.invalid/a/b.m3u8?token=1'), DownloadKind.hls);
    expect(offlineKindForUrl('https://cdn.example.invalid/a/b.mp4'), DownloadKind.file);
    expect(offlineKindForUrl('resolve://ticket'), isNull);
    expect(offlineKindForUrl(''), isNull);
    expect(formatDownloadBytes(512), '512 B');
    expect(formatDownloadBytes(1536), '1.5 KB');
    expect(formatDownloadBytes(5 * 1024 * 1024), '5.0 MB');
    expect(offlineDownloadId('youtube', '剧|第1集'), offlineDownloadId('youtube', '剧|第1集'));
    expect(offlineDownloadId('youtube', '剧|第1集'), isNot(offlineDownloadId('youtube', '剧|第2集')));
  });
}
