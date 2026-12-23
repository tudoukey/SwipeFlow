import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:live_store/live_store.dart';
import 'package:live_ui/live_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:swipe_flow/app/services.dart';
import 'package:swipe_flow/i18n/i18n.dart';
import 'package:swipe_flow/shared/images.dart';

/// On-device TVBox marks (follow / collect / progress and
/// the TVBox subscription source). They live in `film_local_marks`
/// (schema 8), keyed by platform + item id; payloads carry display data
/// only, never media URLs or credentials.
abstract final class FilmMarks {
  /// Whether [itemId] of [platform] carries mark [kind].
  static Future<bool> isMarked(WidgetRef ref, String kind, String platform, String itemId) async {
    final rows = await _db(ref).rows(
      'SELECT item_id FROM film_local_marks WHERE kind = ? AND platform = ? AND item_id = ?',
      [kind, platform, itemId],
    );
    return rows.isNotEmpty;
  }

  /// Toggles mark [kind] on [itemId], storing [payload]; returns the new
  /// state.
  static Future<bool> toggle(
    WidgetRef ref,
    String kind,
    String platform,
    String itemId,
    Map<String, Object?> payload,
  ) async {
    if (await isMarked(ref, kind, platform, itemId)) {
      await remove(ref, kind, platform, itemId);
      return false;
    }
    await put(ref, kind, platform, itemId, payload);
    return true;
  }

  /// Payloads of mark [kind] on [platform], newest first.
  static Future<List<Map<String, Object?>>> list(WidgetRef ref, String kind, String platform) async {
    final rows = await _db(
      ref,
    ).rows('SELECT payload FROM film_local_marks WHERE kind = ? AND platform = ? ORDER BY at DESC', [kind, platform]);
    return [
      for (final row in rows)
        if (jsonDecode(row.read<String>('payload')) case final Map<String, Object?> json) json,
    ];
  }

  /// The payload of one mark, or null.
  static Future<Map<String, Object?>?> get(WidgetRef ref, String kind, String platform, String itemId) async {
    final rows = await _db(ref).rows(
      'SELECT payload FROM film_local_marks WHERE kind = ? AND platform = ? AND item_id = ?',
      [kind, platform, itemId],
    );
    if (rows.isEmpty) return null;
    final json = jsonDecode(rows.single.read<String>('payload'));
    return json is Map<String, Object?> ? json : null;
  }

  /// Stores (or replaces) one mark.
  static Future<void> put(
    WidgetRef ref,
    String kind,
    String platform,
    String itemId,
    Map<String, Object?> payload,
  ) async {
    final db = _db(ref);
    await db.write({StoreTables.filmLocalMarks}, () async {
      await db.run(
        'INSERT OR REPLACE INTO film_local_marks (kind, platform, item_id, payload, at) VALUES (?, ?, ?, ?, ?)',
        [kind, platform, itemId, jsonEncode(payload), DateTime.now().millisecondsSinceEpoch],
      );
    });
  }

  /// Removes one mark.
  static Future<void> remove(WidgetRef ref, String kind, String platform, String itemId) async {
    final db = _db(ref);
    await db.write({StoreTables.filmLocalMarks}, () async {
      await db.run('DELETE FROM film_local_marks WHERE kind = ? AND platform = ? AND item_id = ?', [
        kind,
        platform,
        itemId,
      ]);
    });
  }

  static StoreDatabase _db(WidgetRef ref) => ref.read(storeProvider).database;
}

/// A film cover; [headers] for CDNs that want a referer.
class FilmCover extends StatefulWidget {
  /// Creates a cover for [url].
  const new({required this.url, this.headers = const {}, this.title = '', super.key});

  /// Cover URL, empty for the placeholder.
  final String url;

  /// Headers the image CDN requires.
  final Map<String, String> headers;

  /// Title for poster fill when [url] is empty or fails to load.
  final String title;

  @override
  State<FilmCover> createState() => _FilmCoverState();
}

class _FilmCoverState extends State<FilmCover> {
  bool _httpsRetry = false;
  String? _filledUrl;
  String _fillNote = '';
  bool _fillStarted = false;

  /// title -> (url, at); failures expire after 2 minutes so a
  /// transient rate-limit does not pin placeholders all session
  /// (the old cache remembered null forever).
  static final _fillCache = <String, ({String? url, DateTime at})>{};
  static final _fillInflight = <String, Future<String?>>{};

  // Bounded fill concurrency: a grid page mounting 30 covers at
  // once used to fire 30 Douban searches simultaneously and trip
  // rate limits, leaving most of the page blank.
  static int _fillRunning = 0;
  static final _fillQueue = <void Function()>[];

  static Future<T> _fillSlot<T>(Future<T> Function() task) async {
    if (_fillRunning >= 6) {
      final gate = Completer<void>();
      _fillQueue.add(gate.complete);
      await gate.future;
    }
    _fillRunning++;
    try {
      return await task();
    } finally {
      _fillRunning--;
      if (_fillQueue.isNotEmpty) _fillQueue.removeAt(0)();
    }
  }

  @override
  void didUpdateWidget(FilmCover oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Grid cells recycle: without this reset a reused state kept
    // the previous vod's fill state and never filled the new one.
    if (oldWidget.url != widget.url || oldWidget.title != widget.title) {
      _httpsRetry = false;
      _filledUrl = null;
      _fillNote = '';
      _fillStarted = false;
    }
  }

  static String _cleanTitle(String title) => title
      .replaceAll(RegExp(r'[【\[（(].*?[】\]）)]'), '')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();

  Future<void> _fill() async {
    final title = _cleanTitle(widget.title);
    if (title.isEmpty || _fillStarted) return;
    _fillStarted = true;
    final cached = _fillCache[title];
    if (cached != null &&
        (cached.url != null || DateTime.now().difference(cached.at) < const Duration(minutes: 2))) {
      if (mounted) {
        setState(() {
          _filledUrl = cached.url;
          _fillNote = cached.url == null ? '补图失败（稍后重试）' : '';
        });
      }
      return;
    }
    final notes = <String>[];
    final pic = await _fillInflight.putIfAbsent(
      title,
      () => _fillSlot(() async {
        try {
          for (var attempt = 0; attempt < 2; attempt++) {
            // Douban and Maoyan in parallel; first hit wins.
            final results = await Future.wait([
              _doubanPic(title).then<({String source, String? pic})>((v) => (source: 'douban', pic: v), onError: (Object e) {
                notes.add('douban:$e');
                return (source: 'douban', pic: null);
              }),
              _maoyanPic(title).then<({String source, String? pic})>((v) => (source: 'maoyan', pic: v), onError: (Object e) {
                notes.add('maoyan:$e');
                return (source: 'maoyan', pic: null);
              }),
            ]);
            for (final result in results) {
              if (result.pic != null && result.pic!.isNotEmpty) return result.pic;
            }
            if (attempt == 0) await Future<void>.delayed(const Duration(milliseconds: 600));
          }
          notes.add('无结果');
          return null;
        } finally {
          _fillInflight.remove(title);
        }
      }),
    );
    _fillCache[title] = (url: pic, at: DateTime.now());
    if (mounted) {
      setState(() {
        _filledUrl = pic;
        _fillNote = pic == null ? '补图失败 ${notes.join(' ')}' : '';
      });
    }
  }

  static Future<String?> _getJson(Uri uri, Map<String, String> headers) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 6);
    try {
      final request = await client.getUrl(uri).timeout(const Duration(seconds: 8));
      headers.forEach(request.headers.set);
      final response = await request.close().timeout(const Duration(seconds: 8));
      final body = await response.transform(const Utf8Decoder(allowMalformed: true)).join();
      if (response.statusCode >= 400) throw 'HTTP ${response.statusCode}';
      return body;
    } finally {
      client.close(force: true);
    }
  }

  static const _mobileUa =
      'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36';

  static Future<String?> _doubanPic(String title) async {
    final body = await _getJson(
      Uri.https('m.douban.com', '/rexxar/api/v2/search/movie', {'q': title, 'start': '0', 'count': '5'}),
      const {'User-Agent': _mobileUa, 'Referer': 'https://m.douban.com/movie/', 'Accept': 'application/json'},
    );
    final root = jsonDecode(body!) as Map<String, Object?>;
    String? fallback;
    for (final raw in (root['items'] as List? ?? const [])) {
      final target = (raw as Map)['target'] as Map?;
      final cover = target?['cover_url']?.toString() ?? '';
      if (cover.isEmpty) continue;
      if (target?['title']?.toString() != title) {
        fallback ??= cover;
        continue;
      }
      final match = RegExp(r'/view/photo/[^/]+/public/(p\d+\.(?:jpg|png|webp))').firstMatch(cover);
      return match != null
          ? 'https://img9.doubanio.com/view/photo/m_ratio_poster/public/${match.group(1)}'
          : cover;
    }
    if (fallback == null) return null;
    final match = RegExp(r'/view/photo/[^/]+/public/(p\d+\.(?:jpg|png|webp))').firstMatch(fallback);
    return match != null
        ? 'https://img9.doubanio.com/view/photo/m_ratio_poster/public/${match.group(1)}'
        : fallback;
  }

  static Future<String?> _maoyanPic(String title) async {
    final body = await _getJson(
      Uri.https('m.maoyan.com', '/ajax/search', {'kw': title, 'cityId': '1', 'stype': '-1'}),
      const {'User-Agent': _mobileUa, 'Referer': 'https://m.maoyan.com/', 'Accept': 'application/json'},
    );
    final root = jsonDecode(body!) as Map<String, Object?>;
    final list = ((root['movies'] as Map?)?['list'] as List?) ?? const [];
    for (final raw in list) {
      final img = (raw as Map)['img']?.toString() ?? '';
      if (img.isNotEmpty) return img;
    }
    return null;
  }

  Widget _placeholder(BuildContext context) => ColoredBox(
    color: Theme.of(context).colorScheme.surfaceContainerHighest,
    child: Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.movie_outlined, color: Theme.of(context).colorScheme.onSurfaceVariant),
          if (_fillNote.isNotEmpty)
            Padding(
              padding: const EdgeInsets.all(4),
              child: Text(
                _fillNote,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.labelSmall,
              ),
            ),
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    var url = (_filledUrl ?? widget.url).trim();
    if (url.startsWith('//')) url = 'https:$url';
    if (_httpsRetry && url.startsWith('http://')) url = 'https://${url.substring(7)}';
    if (url.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _fill());
      return _placeholder(context);
    }
    final headers = <String, String>{...?networkImageHeaders(url), ...widget.headers};
    if (!headers.keys.any((k) => k.toLowerCase() == 'referer')) {
      final uri = Uri.tryParse(url);
      if (uri != null && uri.host.isNotEmpty) {
        // Douban's image CDN 403s unless the referer is Douban itself;
        // spider home lists commonly carry doubanio posters.
        headers['Referer'] = uri.host.contains('doubanio.com')
            ? 'https://movie.douban.com/'
            : '${uri.scheme}://${uri.host}/';
      }
    }
    return Image.network(
      url,
      headers: headers,
      fit: BoxFit.cover,
      frameBuilder: (context, child, frame, wasSynchronouslyLoaded) =>
          frame == null && !wasSynchronouslyLoaded ? _placeholder(context) : child,
      errorBuilder: (context, error, stack) {
        if (_filledUrl == null) {
          WidgetsBinding.instance.addPostFrameCallback((_) => _fill());
        }
        if (!_httpsRetry && url.startsWith('http://')) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) setState(() => _httpsRetry = true);
          });
        }
        return _placeholder(context);
      },
    );
  }
}

/// One poster card in a film grid: cover, title, meta line.
class FilmCard extends StatelessWidget {
  /// Creates a card.
  const new({
    required this.title,
    required this.coverUrl,
    required this.onTap,
    this.subtitle = '',
    this.coverHeaders = const {},
    super.key,
  });

  /// Title.
  final String title;

  /// Meta line under the title (score, status, year).
  final String subtitle;

  /// Cover URL.
  final String coverUrl;

  /// Headers the cover CDN requires.
  final Map<String, String> coverHeaders;

  /// Opens the item.
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return GestureDetector(
      onTap: onTap,
      child: GlassPane(
        radius: AppRadii.cardRadius,
        tint: colors.surfaceContainerLow,
        padding: const EdgeInsets.fromLTRB(6, 6, 6, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(14),
                child: FilmCover(key: ValueKey('$title|$coverUrl'), url: coverUrl, headers: coverHeaders, title: title),
              ),
            ),
            const SizedBox(height: 6),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: Text(title, maxLines: 2, overflow: TextOverflow.ellipsis),
            ),
            if (subtitle.isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Poster grid with an optional load-more footer, shared by the film
/// pages.
class FilmGrid extends StatelessWidget {
  /// Creates the grid.
  const new({required this.cards, this.hasMore = false, this.onMore, super.key});

  /// The cards.
  final List<Widget> cards;

  /// Whether another page exists.
  final bool hasMore;

  /// Loads the next page; null disables the footer button.
  final VoidCallback? onMore;

  @override
  Widget build(BuildContext context) {
    return CustomScrollView(
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.all(12),
          sliver: SliverGrid.builder(
            gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
              maxCrossAxisExtent: 150,
              childAspectRatio: 0.56,
              crossAxisSpacing: 10,
              mainAxisSpacing: 12,
            ),
            itemCount: cards.length,
            itemBuilder: (context, index) => cards[index],
          ),
        ),
        if (hasMore)
          SliverToBoxAdapter(
            child: TextButton(onPressed: onMore, child: Text(i18n('load_more'))),
          ),
      ],
    );
  }
}

/// Empty/error body with retry, shared by the film pages.
class FilmErrorView extends StatelessWidget {
  /// Creates the view.
  const new({required this.message, required this.onRetry, super.key});

  /// Message shown.
  final String message;

  /// Retry action.
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(message, textAlign: TextAlign.center),
          const SizedBox(height: 12),
          FilledButton(onPressed: onRetry, child: Text(i18n('retry'))),
        ],
      ),
    ),
  );
}

/// A horizontal chip row (channels, categories, filters).
class FilmChipRow extends StatelessWidget {
  /// Creates the row.
  const new({required this.labels, required this.selected, required this.onSelected, super.key});

  /// Chip labels in order.
  final List<String> labels;

  /// Index of the selected chip.
  final int selected;

  /// Picks a chip by index.
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 44,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        children: [
          for (var i = 0; i < labels.length; i++)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: ChoiceChip(label: Text(labels[i]), selected: i == selected, onSelected: (_) => onSelected(i)),
            ),
        ],
      ),
    );
  }
}
