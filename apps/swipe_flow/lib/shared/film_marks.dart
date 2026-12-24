import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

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

/// Whether [url] is an inline `data:` image URI.
bool _isCoverDataUri(String url) => url.length >= 5 && url.substring(0, 5).toLowerCase() == 'data:';

/// Decodes an inline `data:image/...;base64,...` cover to bytes; null when
/// malformed. Non-base64 payloads (e.g. `data:image/svg+xml,...`) are
/// percent-decoded instead.
Uint8List? _decodeCoverDataUri(String url) {
  if (!_isCoverDataUri(url)) return null;
  final comma = url.indexOf(',');
  if (comma < 0) return null;
  final meta = url.substring(5, comma).toLowerCase();
  final payload = url.substring(comma + 1).trim();
  if (payload.isEmpty) return null;
  try {
    if (meta.contains(';base64')) {
      final normalized = payload.replaceAll(RegExp(r'\s+'), '').replaceAll('-', '+').replaceAll('_', '/');
      return base64.decode(base64.normalize(normalized));
    }
    return Uint8List.fromList(utf8.encode(Uri.decodeComponent(payload)));
  } on Object {
    return null;
  }
}

/// Cache key of a cover: the URL plus the request headers that select what
/// the CDN serves. Inline data URIs are keyed by a short fingerprint so the
/// whole payload is not kept a second time as a map key.
String _coverCacheKey(String url, Map<String, String> headers) {
  if (_isCoverDataUri(url)) return 'data:${url.length}:${url.hashCode}';
  if (headers.isEmpty) return url;
  final names = headers.keys.toList()..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
  final parts = [for (final name in names) '${name.toLowerCase()}=${headers[name]}'];
  return '$url|${parts.join('&')}';
}

/// Small bounded LRU of fetched cover bytes: keeps scrolling grids from
/// re-downloading and re-decoding posters, without growing without limit.
abstract final class _CoverBytesCache {
  static const int _maxEntries = 80;
  static const int _maxTotalBytes = 32 * 1024 * 1024;
  static const int _maxEntryBytes = 2 * 1024 * 1024;
  static final LinkedHashMap<String, Uint8List> _entries = LinkedHashMap<String, Uint8List>();
  static int _totalBytes = 0;

  static Uint8List? get(String key) {
    final bytes = _entries.remove(key);
    if (bytes != null) _entries[key] = bytes;
    return bytes;
  }

  static void put(String key, Uint8List bytes) {
    if (bytes.isEmpty || bytes.length > _maxEntryBytes) return;
    final previous = _entries.remove(key);
    if (previous != null) _totalBytes -= previous.length;
    _entries[key] = bytes;
    _totalBytes += bytes.length;
    while (_entries.isNotEmpty && (_entries.length > _maxEntries || _totalBytes > _maxTotalBytes)) {
      final oldest = _entries.keys.first;
      final removed = _entries.remove(oldest);
      if (removed != null) _totalBytes -= removed.length;
    }
  }

  static void remove(String key) {
    final removed = _entries.remove(key);
    if (removed != null) _totalBytes -= removed.length;
  }
}

/// Trust-all HTTP client used only for cover art: many TVBox poster CDNs
/// serve self-signed or expired certificates, which Flutter's default
/// `Image.network` rejects. The app-wide [HttpOverrides] is left untouched.
abstract final class _TrustAllCoverClient {
  static const Duration requestTimeout = Duration(seconds: 12);
  static const int maxBytes = 10 * 1024 * 1024;

  static final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 8)
    ..badCertificateCallback = (_, __, ___) => true;

  /// Fetches [url] with [headers]; null on any failure, oversize or timeout.
  static Future<Uint8List?> fetch(String url, Map<String, String> headers) async {
    HttpClientRequest? opened;
    try {
      return await _download(url, headers, (request) => opened = request).timeout(requestTimeout);
    } on Object {
      // TimeoutException, HandshakeException, SocketException and aborts.
      try {
        opened?.abort();
      } on Object {
        // Already closed.
      }
      return null;
    }
  }

  static Future<Uint8List?> _download(
    String url,
    Map<String, String> headers,
    void Function(HttpClientRequest request) onRequest,
  ) async {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || uri.host.isEmpty || (uri.scheme != 'http' && uri.scheme != 'https')) return null;
    final request = await _client.getUrl(uri);
    onRequest(request);
    request
      ..followRedirects = true
      ..maxRedirects = 5;
    headers.forEach((name, value) {
      final key = name.trim();
      final text = value.trim();
      // Let dart:io negotiate compression and uncompress it itself.
      if (key.isEmpty || text.isEmpty || key.toLowerCase() == 'accept-encoding') return;
      request.headers.set(key, text);
    });
    final response = await request.close();
    if (response.statusCode < 200 || response.statusCode >= 300 || response.contentLength > maxBytes) {
      try {
        await response.drain<void>();
      } on Object {
        // Ignore a broken body on a rejected response.
      }
      return null;
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response) {
      builder.add(chunk);
      if (builder.length > maxBytes) {
        request.abort();
        return null;
      }
    }
    if (builder.isEmpty) return null;
    return builder.takeBytes();
  }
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

  /// Decoded bytes of the current cover and the load key they belong to.
  Uint8List? _bytes;
  String _loadKey = '';
  int _loadEpoch = 0;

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
      _bytes = null;
      _loadKey = '';
      _loadEpoch++;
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

  Map<String, String> _headersFor(String url) {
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
    return headers;
  }

  /// Starts loading the cover for [url] when it differs from the current
  /// load; inline data URIs decode at once, network covers use the trust-all
  /// client off the frame.
  void _ensureLoaded(String url, Map<String, String> headers) {
    final key = _coverCacheKey(url, headers);
    if (_loadKey == key) return;
    _loadKey = key;
    final epoch = ++_loadEpoch;
    final cached = _CoverBytesCache.get(key);
    if (cached != null) {
      _bytes = cached;
      return;
    }
    _bytes = null;
    if (_isCoverDataUri(url)) {
      final inline = _decodeCoverDataUri(url);
      if (inline == null || inline.isEmpty) {
        _handleFailed(url);
        return;
      }
      _CoverBytesCache.put(key, inline);
      _bytes = inline;
      return;
    }
    unawaited(
      _TrustAllCoverClient.fetch(url, headers).then((bytes) {
        if (!mounted || epoch != _loadEpoch) return;
        if (bytes == null) {
          _handleFailed(url);
          return;
        }
        _CoverBytesCache.put(key, bytes);
        setState(() => _bytes = bytes);
      }),
    );
  }

  /// A cover failed to load or decode: fill the poster by title when the
  /// URL came from the list, and retry an `http` URL over `https` once.
  void _handleFailed(String url) {
    if (_filledUrl == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _fill());
    }
    if (!_httpsRetry && url.startsWith('http://')) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() => _httpsRetry = true);
      });
    }
  }

  Widget _placeholder(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return ColoredBox(
      color: colors.surfaceContainerHighest,
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.movie_outlined, size: 34, color: colors.onSurfaceVariant),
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
  }

  @override
  Widget build(BuildContext context) {
    var url = (_filledUrl ?? widget.url).trim();
    if (url.startsWith('//')) url = 'https:$url';
    if (_httpsRetry && url.startsWith('http://')) url = 'https://${url.substring(7)}';
    if (url.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _fill());
      return _placeholder(context);
    }
    final headers = _headersFor(url);
    _ensureLoaded(url, headers);
    final bytes = _bytes;
    if (bytes == null) return _placeholder(context);
    return Image.memory(
      bytes,
      fit: BoxFit.cover,
      frameBuilder: (context, child, frame, wasSynchronouslyLoaded) =>
          frame == null && !wasSynchronouslyLoaded ? _placeholder(context) : child,
      errorBuilder: (context, error, stack) {
        _CoverBytesCache.remove(_loadKey);
        _handleFailed(url);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _bytes != null) setState(() => _bytes = null);
        });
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
