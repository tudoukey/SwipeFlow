import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:live_download/live_download.dart';
import 'package:live_ui/live_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:swipe_flow/i18n/i18n.dart';
import 'package:swipe_flow/shared/downloads/offline_downloads.dart';
import 'package:swipe_flow/shared/film_player_page.dart';

/// Offline download manager (Android): the queue with progress,
/// pause/resume/retry/delete, total disk usage, and local playback or
/// reading of finished items. Finished video plays from the local file
/// through the shared film player; finished text opens a plain reader.
class DownloadsPage extends ConsumerStatefulWidget {
  /// Creates the manager page.
  const new({super.key});

  @override
  ConsumerState<DownloadsPage> createState() => _DownloadsPageState();
}

class _DownloadsPageState extends ConsumerState<DownloadsPage> {
  List<DownloadTask> _tasks = const [];
  int _usage = 0;
  StreamSubscription<List<DownloadTask>>? _subscription;
  Timer? _usageTimer;

  DownloadEngine get _engine => ref.read(offlineDownloadsProvider);

  @override
  void initState() {
    super.initState();
    _tasks = _engine.tasks;
    _subscription = _engine.changes.listen((tasks) {
      if (!mounted) return;
      setState(() => _tasks = tasks);
      _scheduleUsageRefresh();
    });
    unawaited(
      _engine.init().then((_) {
        if (mounted) setState(() => _tasks = _engine.tasks);
        return _refreshUsage();
      }),
    );
  }

  @override
  void dispose() {
    _usageTimer?.cancel();
    unawaited(_subscription?.cancel());
    super.dispose();
  }

  /// Coalesces the disk-usage rescan (which stats every file and .part on
  /// disk) instead of running it for every progress event.
  void _scheduleUsageRefresh() {
    if (_usageTimer != null) return;
    _usageTimer = Timer(const Duration(milliseconds: 500), () {
      _usageTimer = null;
      if (mounted) unawaited(_refreshUsage());
    });
  }

  Future<void> _refreshUsage() async {
    final usage = await _engine.diskUsageBytes();
    if (mounted) setState(() => _usage = usage);
  }

  void _open(DownloadTask task) {
    if (task.status != DownloadStatus.done || task.filePath.isEmpty) return;
    if (task.kind == DownloadKind.text) {
      Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => _LocalTextPage(task: task)));
    } else {
      Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => FilmPlayerPage(
            title: task.title,
            site: task.source,
            episodeCount: 1,
            startIndex: 0,
            episodeLabel: (_) => i18n('downloads_local'),
            downloadable: false,
            resolve: (_) async => FilmStream(url: Uri.file(task.filePath).toString()),
          ),
        ),
      );
    }
  }

  Future<void> _confirmDelete(DownloadTask task) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(i18n('downloads_delete_title')),
        content: Text(i18n('downloads_delete_body', args: {'title': task.title})),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(false), child: Text(i18n('cancel'))),
          FilledButton(onPressed: () => Navigator.of(dialogContext).pop(true), child: Text(i18n('delete'))),
        ],
      ),
    );
    if (confirmed == true) await _engine.remove(task.id);
  }

  String _statusText(DownloadTask task) => switch (task.status) {
    DownloadStatus.queued => i18n('downloads_status_queued'),
    DownloadStatus.running => i18n('downloads_status_running'),
    DownloadStatus.paused => i18n('downloads_status_paused'),
    DownloadStatus.done => i18n('downloads_status_done'),
    DownloadStatus.failed => downloadErrorText(task.error),
  };

  String _progressText(DownloadTask task) {
    final parts = <String>[
      if (task.kind == DownloadKind.hls && task.segmentsTotal > 0)
        i18n('downloads_segments', args: {'done': '${task.segmentsDone}', 'total': '${task.segmentsTotal}'}),
      if (task.totalBytes > 0)
        '${formatDownloadBytes(task.downloadedBytes)} / ${formatDownloadBytes(task.totalBytes)}'
      else if (task.downloadedBytes > 0)
        formatDownloadBytes(task.downloadedBytes),
      if (task.rangeUnsupported) i18n('downloads_range_unsupported'),
    ];
    return parts.join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    final tasks = [..._tasks]..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return Scaffold(
      appBar: AppBar(title: Text(i18n('downloads_title'))),
      body: Column(
        children: [
          ListTile(
            leading: const Icon(AppIcons.download),
            title: Text(i18n('downloads_usage', args: {'size': formatDownloadBytes(_usage)})),
            subtitle: Text(i18n('downloads_usage_hint')),
          ),
          const Divider(height: 1),
          Expanded(
            child: tasks.isEmpty
                ? Center(child: Text(i18n('downloads_empty')))
                : ListView.builder(
                    itemCount: tasks.length,
                    itemBuilder: (context, index) {
                      final task = tasks[index];
                      final progress = task.progress;
                      return ListTile(
                        key: ValueKey('download-${task.id}'),
                        leading: Icon(task.kind == DownloadKind.text ? AppIcons.backupFile : AppIcons.play),
                        title: Text(task.title, maxLines: 2, overflow: TextOverflow.ellipsis),
                        subtitle: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              [_statusText(task), if (_progressText(task).isNotEmpty) _progressText(task)].join(' · '),
                            ),
                            if (task.status == DownloadStatus.running || task.status == DownloadStatus.queued)
                              Padding(
                                padding: const EdgeInsets.only(top: 6),
                                child: LinearProgressIndicator(value: progress),
                              ),
                          ],
                        ),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (task.status == DownloadStatus.running || task.status == DownloadStatus.queued)
                              IconButton(
                                icon: const Icon(AppIcons.pause),
                                tooltip: i18n('downloads_pause'),
                                onPressed: () => unawaited(_engine.pause(task.id)),
                              ),
                            if (task.status == DownloadStatus.paused)
                              IconButton(
                                icon: const Icon(AppIcons.play),
                                tooltip: i18n('downloads_resume'),
                                onPressed: () => unawaited(_engine.resume(task.id)),
                              ),
                            if (task.status == DownloadStatus.failed)
                              IconButton(
                                icon: const Icon(AppIcons.retry),
                                tooltip: i18n('retry'),
                                onPressed: () => unawaited(_engine.resume(task.id)),
                              ),
                            IconButton(
                              icon: const Icon(AppIcons.delete),
                              tooltip: i18n('delete'),
                              onPressed: () => unawaited(_confirmDelete(task)),
                            ),
                          ],
                        ),
                        onTap: task.status == DownloadStatus.done ? () => _open(task) : null,
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

/// Plain offline reader for a downloaded chapter file.
class _LocalTextPage extends StatefulWidget {
  const new({required this.task});

  final DownloadTask task;

  @override
  State<_LocalTextPage> createState() => _LocalTextPageState();
}

class _LocalTextPageState extends State<_LocalTextPage> {
  String? _text;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final text = await File(widget.task.filePath).readAsString();
      if (mounted) setState(() => _text = text);
    } on Object catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(widget.task.title, maxLines: 1, overflow: TextOverflow.ellipsis)),
      body: switch ((_text, _error)) {
        (_, final String error) => Center(
          child: Padding(padding: const EdgeInsets.all(24), child: Text(error)),
        ),
        (final String text, _) => SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: SelectableText(text, style: Theme.of(context).textTheme.bodyLarge?.copyWith(height: 1.8)),
        ),
        _ => const Center(child: CircularProgressIndicator()),
      },
    );
  }
}
