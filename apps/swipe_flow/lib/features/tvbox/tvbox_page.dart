import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:live_ui/live_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:swipe_flow/app/film_gateway.dart';
import 'package:swipe_flow/features/tvbox/tvbox_detail_page.dart';
import 'package:swipe_flow/features/tvbox/tvbox_widgets.dart';
import 'package:swipe_flow/i18n/i18n.dart';
import 'package:swipe_flow/platform/tvbox_spider.dart';
import 'package:swipe_flow/shared/adaptive/adaptive_list_detail.dart';
import 'package:swipe_flow/shared/adaptive/glass_app_bar.dart';
import 'package:swipe_flow/shared/background/custom_background.dart';
import 'package:swipe_flow/shared/film_marks.dart';
import 'package:vod_tvbox/vod_tvbox.dart';

/// TVBox (stage 5, Android only): user-supplied subscription config
/// (URL or pasted JSON, kept as a local mark), site picker with type-3
/// spiders marked unavailable, category browsing with filters, search
/// and the on-device follow list.
class TvBoxPage extends ConsumerStatefulWidget {
  /// Creates the page.
  const new({super.key});

  @override
  ConsumerState<TvBoxPage> createState() => _TvBoxPageState();
}

enum _Tab { browse, followed, history }

class _TvBoxPageState extends ConsumerState<TvBoxPage> {
  _Tab _tab = _Tab.browse;
  bool _loading = false;
  String? _error;
  bool _configChecked = false;

  TvBoxLoadedConfig? _config;
  TvBoxSite? _site;
  List<TvBoxCategory> _categories = const [];
  int _categoryIndex = -1;
  final Map<String, String> _filters = {};
  List<TvBoxVod> _items = const [];
  int _page = 0;
  bool _hasMore = false;

  List<({TvBoxSite site, TvBoxVod vod})> _followed = const [];
  List<Map<String, Object?>> _history = const [];
  ({TvBoxSite site, TvBoxVod vod})? _selected;

  TvBoxClient get _client => ref.read(tvboxClientProvider);

  @override
  void initState() {
    super.initState();
    unawaited(_restoreConfig());
  }

  Future<void> _restoreConfig() async {
    final saved = await FilmMarks.get(ref, 'config', 'tvbox', 'source');
    if (saved == null) {
      if (mounted) setState(() => _configChecked = true);
      return;
    }
    await _applySource(saved, save: false);
    if (mounted) setState(() => _configChecked = true);
  }

  /// Loads a subscription source ({mode, value, depotUrl, siteKey}).
  Future<void> _applySource(Map<String, Object?> source, {bool save = true}) async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final mode = '${source['mode'] ?? 'url'}';
      final value = '${source['value'] ?? ''}';
      final config = mode == 'text'
          ? await _client.parseTextConfig(value)
          : await _client.loadConfig(value, depotUrl: '${source['depotUrl'] ?? ''}');
      if (!mounted) return;
      final wantedKey = '${source['siteKey'] ?? ''}';
      bool runnable(TvBoxSite s) =>
          s.type.supported ||
          (s.isJarSpider && _client.jarSpiderSupported) ||
          (s.isJsSpider && _client.jsSpiderSupported) ||
          (s.isPySpider && _client.pySpiderSupported);
      final site =
          config.sites.where((s) => s.key == wantedKey && runnable(s)).firstOrNull ??
          config.sites.where(runnable).firstOrNull;
      setState(() {
        _config = config;
        _site = site;
        _loading = false;
      });
      if (save) await FilmMarks.put(ref, 'config', 'tvbox', 'source', source);
      if (site != null) await _loadHome();
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  Future<void> _loadHome() async {
    final site = _site;
    if (site == null || _loading) return;
    setState(() {
      _loading = true;
      _error = null;
      _categoryIndex = -1;
      _filters.clear();
    });
    try {
      final home = await _client.home(site);
      if (!mounted) return;
      setState(() {
        _categories = home.categories;
        _items = home.items;
        _page = 1;
        _hasMore = false;
        _loading = false;
      });
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  Future<void> _loadCategory({bool reset = false}) async {
    final site = _site;
    if (site == null || _categoryIndex < 0 || _loading) return;
    setState(() {
      _loading = true;
      _error = null;
      if (reset) {
        _items = const [];
        _page = 0;
      }
    });
    try {
      final result = await _client.category(site, _categories[_categoryIndex].id, page: _page + 1, filters: _filters);
      if (!mounted) return;
      setState(() {
        _page = result.page;
        _items = reset ? result.items : [..._items, ...result.items];
        _hasMore = result.hasMore;
        _loading = false;
      });
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  Future<void> _loadFollowed() async {
    final payloads = await FilmMarks.list(ref, 'follow', 'tvbox');
    if (mounted) {
      setState(() => _followed = [for (final payload in payloads) tvboxFromPayload(payload)]);
    }
  }

  Future<void> _loadHistory() async {
    final payloads = await FilmMarks.list(ref, 'progress', 'tvbox');
    if (mounted) setState(() => _history = payloads);
  }

  String? _historyItemId(Map<String, Object?> payload) {
    final siteKey = '${payload['siteKey'] ?? ''}'.trim();
    final id = '${payload['id'] ?? ''}'.trim();
    if (siteKey.isEmpty || id.isEmpty) return null;
    return '$siteKey:$id';
  }

  Future<void> _removeHistory(Map<String, Object?> payload) async {
    final itemId = _historyItemId(payload);
    if (itemId == null) return;
    await FilmMarks.remove(ref, 'progress', 'tvbox', itemId);
    if (!mounted) return;
    await _loadHistory();
  }

  Future<void> _confirmClearHistory() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(i18n('tvbox_history_clear')),
        content: Text(i18n('tvbox_history_clear_confirm')),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(false), child: Text(i18n('cancel'))),
          FilledButton(onPressed: () => Navigator.of(dialogContext).pop(true), child: Text(i18n('clear'))),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    for (final payload in List<Map<String, Object?>>.of(_history)) {
      final itemId = _historyItemId(payload);
      if (itemId != null) await FilmMarks.remove(ref, 'progress', 'tvbox', itemId);
    }
    if (!mounted) return;
    await _loadHistory();
  }

  void _openHistory(Map<String, Object?> payload) {
    final entry = tvboxFromPayload(payload);
    if (adaptiveTwoPaneActive(context)) {
      setState(() => _selected = (site: entry.site, vod: entry.vod));
      return;
    }
    unawaited(
      Navigator.of(context)
          .push<void>(
            MaterialPageRoute(
              builder: (_) => TvBoxDetailPage(
                site: entry.site,
                vod: entry.vod,
                autoResume: true,
                fallbackSites: _config?.sites ?? const [],
              ),
            ),
          )
          .then((_) {
            if (_tab == _Tab.history) unawaited(_loadHistory());
          }),
    );
  }

  void _openVod(TvBoxSite site, TvBoxVod vod) {
    if (vod.folder) {
      Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => TvBoxCategoryPage(site: site, categoryId: vod.id, title: vod.title, fallbackSites: _config?.sites ?? const []),
        ),
      );
      return;
    }
    if (adaptiveTwoPaneActive(context)) {
      setState(() => _selected = (site: site, vod: vod));
      return;
    }
    unawaited(
      Navigator.of(context)
          .push<void>(
            MaterialPageRoute(
              builder: (_) => TvBoxDetailPage(site: site, vod: vod, fallbackSites: _config?.sites ?? const []),
            ),
          )
          .then((_) {
            if (_tab == _Tab.followed) unawaited(_loadFollowed());
            if (_tab == _Tab.history) unawaited(_loadHistory());
          }),
    );
  }

  Future<void> _pickSite() async {
    final config = _config;
    if (config == null) return;
    final picked = await showModalBottomSheet<TvBoxSite>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(i18n('tvbox_sites'), style: Theme.of(sheetContext).textTheme.titleMedium),
            ),
            for (final site in config.sites)
              Builder(
                builder: (context) {
                  final runnable =
                      site.type.supported ||
                      (site.isJarSpider && _client.jarSpiderSupported) ||
                      (site.isJsSpider && _client.jsSpiderSupported) ||
                      (site.isPySpider && _client.pySpiderSupported);
                  return ListTile(
                    title: Text(site.name),
                    subtitle: Text(
                      runnable
                          ? site.kindLabel
                          : '${site.kindLabel} · ${site.isJsSpider ? i18n('tvbox_site_js_unsupported') : site.isPySpider ? i18n('tvbox_site_py_unsupported') : i18n('tvbox_site_unsupported')}',
                    ),
                    trailing: site.key == _site?.key ? const Icon(AppIcons.checkPassed) : null,
                    enabled: runnable,
                    onTap: runnable ? () => Navigator.of(sheetContext).pop(site) : null,
                  );
                },
              ),
          ],
        ),
      ),
    );
    if (picked == null || !mounted) return;
    setState(() => _site = picked);
    final saved = await FilmMarks.get(ref, 'config', 'tvbox', 'source');
    if (saved != null) {
      await FilmMarks.put(ref, 'config', 'tvbox', 'source', {...saved, 'siteKey': picked.key});
    }
    await _loadHome();
  }

  Future<void> _openConfig() async {
    final source = await Navigator.of(context)
        .push<Map<String, Object?>?>(MaterialPageRoute(builder: (_) => TvBoxConfigPage(config: _config)));
    if (source == null || !mounted) return;
    if (source.isEmpty) {
      await FilmMarks.remove(ref, 'config', 'tvbox', 'source');
      setState(() {
        _config = null;
        _site = null;
        _items = const [];
        _categories = const [];
        _error = null;
      });
      return;
    }
    await _applySource(source);
  }

  Future<void> _useBuiltin() async {
    final config = _client.builtinConfig();
    setState(() {
      _config = config;
      _site = config.sites.firstOrNull;
      _error = null;
    });
    await _loadHome();
  }

  void _closeDetail() {
    setState(() => _selected = null);
    if (_tab == _Tab.followed) unawaited(_loadFollowed());
    if (_tab == _Tab.history) unawaited(_loadHistory());
  }

  Future<void> _showSpiderLog() async {
    final log = await tvBoxSpiderLog();
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(i18n('tvbox_log')),
        content: SizedBox(
          width: double.maxFinite,
          child: SingleChildScrollView(
            child: SelectableText(log.isEmpty ? i18n('tvbox_log_empty') : log),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => unawaited(Clipboard.setData(ClipboardData(text: log))),
            child: Text(i18n('tvbox_log_copy')),
          ),
          TextButton(onPressed: () => Navigator.of(context).pop(), child: Text(i18n('close'))),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final site = _site;
    final glass = vodGlassTopBarEnabled(ref);
    final selected = _selected;
    final page = Scaffold(
      backgroundColor: Colors.transparent,
      extendBodyBehindAppBar: glass,
      appBar: GlassAppBar(
        glass: glass,
        title: Text(i18n('tvbox_title')),
        actions: [
          IconButton(
            icon: const Icon(AppIcons.search),
            tooltip: i18n('film_search'),
            onPressed: _config == null
                ? null
                : () => Navigator.of(context).push<void>(
                    MaterialPageRoute(
                      builder: (_) => TvBoxSearchPage(config: _config!, site: site),
                    ),
                  ),
          ),
          if (_tab == _Tab.history)
            IconButton(
              icon: const Icon(AppIcons.localClearHistory),
              tooltip: i18n('tvbox_history_clear'),
              onPressed: _history.isEmpty ? null : () => unawaited(_confirmClearHistory()),
            ),
          IconButton(
            icon: const Icon(AppIcons.settings),
            tooltip: i18n('tvbox_config'),
            onPressed: () => unawaited(_openConfig()),
          ),
        ],
      ),
      body: GlassAppBarInset(
        glass: glass,
        child: AdaptiveListDetail(
          list: Column(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                child: Row(
                  children: [
                    SegmentedButton<_Tab>(
                      segments: [
                        ButtonSegment(value: _Tab.browse, label: Text(i18n('tvbox_tab_browse'))),
                        ButtonSegment(value: _Tab.followed, label: Text(i18n('film_tab_followed'))),
                        ButtonSegment(value: _Tab.history, label: Text(i18n('tvbox_tab_history'))),
                      ],
                      selected: {_tab},
                      onSelectionChanged: (selection) {
                        setState(() => _tab = selection.single);
                        if (_tab == _Tab.followed) unawaited(_loadFollowed());
                        if (_tab == _Tab.history) unawaited(_loadHistory());
                      },
                    ),
                    const Spacer(),
                    if (site != null)
                      TextButton.icon(
                        onPressed: () => unawaited(_pickSite()),
                        icon: const Icon(AppIcons.platformSettings),
                        label: Text(site.name, overflow: TextOverflow.ellipsis),
                      ),
                  ],
                ),
              ),
              if (_tab == _Tab.browse && _categories.isNotEmpty)
                FilmChipRow(
                  labels: [i18n('tvbox_tab_recommend'), for (final category in _categories) category.name],
                  selected: _categoryIndex + 1,
                  onSelected: (index) {
                    if (index == 0) {
                      unawaited(_loadHome());
                    } else {
                      setState(() {
                        _categoryIndex = index - 1;
                        _filters.clear();
                      });
                      unawaited(_loadCategory(reset: true));
                    }
                  },
                ),
              if (_tab == _Tab.browse && _categoryIndex >= 0 && _categoryIndex < _categories.length)
                for (final filter in _categories[_categoryIndex].filters)
                  FilmChipRow(
                    labels: [for (final option in filter.options) option.name],
                    selected: filter.options.indexWhere((option) => option.value == (_filters[filter.key] ?? '')),
                    onSelected: (index) {
                      setState(() => _filters[filter.key] = filter.options[index].value);
                      unawaited(_loadCategory(reset: true));
                    },
                  ),
              if (_tab == _Tab.browse && (_config?.diag.hint.isNotEmpty ?? false))
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                  child: Text(
                    _config!.diag.hint,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              Expanded(child: _body()),
            ],
          ),
          detail: selected == null
              ? null
              : TvBoxDetailPage(
                  key: ValueKey('${selected.site.key}/${selected.vod.id}'),
                  site: selected.site,
                  vod: selected.vod,
                  fallbackSites: _config?.sites ?? const [],
                ),
          onCloseDetail: _closeDetail,
        ),
      ),
    );
    return glassBackdropFor(context, page);
  }

  Widget _body() {
    if (_tab == _Tab.followed) {
      if (_followed.isEmpty) return Center(child: Text(i18n('tvbox_followed_empty')));
      return FilmGrid(
        cards: [
          for (final entry in _followed) TvBoxVodCard(vod: entry.vod, onTap: () => _openVod(entry.site, entry.vod)),
        ],
      );
    }
    if (_tab == _Tab.history) return _historyBody();
    if (!_configChecked || (_loading && _items.isEmpty && _config == null)) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_config == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(_error ?? i18n('tvbox_no_config'), textAlign: TextAlign.center),
              const SizedBox(height: 12),
              FilledButton(onPressed: () => unawaited(_useBuiltin()), child: Text(i18n('tvbox_use_builtin'))),
              const SizedBox(height: 8),
              OutlinedButton(onPressed: () => unawaited(_openConfig()), child: Text(i18n('tvbox_config'))),
            ],
          ),
        ),
      );
    }
    if (_site == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(i18n('tvbox_no_supported_site'), textAlign: TextAlign.center),
              if (_config!.diag.hint.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(_config!.diag.hint, textAlign: TextAlign.center),
              ],
              const SizedBox(height: 12),
              FilledButton(onPressed: () => unawaited(_useBuiltin()), child: Text(i18n('tvbox_use_builtin'))),
            ],
          ),
        ),
      );
    }
    if (_loading && _items.isEmpty) return const Center(child: CircularProgressIndicator());
    if (_error case final error?) {
      return Column(
        children: [
          Expanded(
            child: FilmErrorView(
              message: error,
              onRetry: () => unawaited(_categoryIndex < 0 ? _loadHome() : _loadCategory(reset: true)),
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(bottom: 24),
            child: OutlinedButton(
              onPressed: () => unawaited(_showSpiderLog()),
              child: Text(i18n('tvbox_log')),
            ),
          ),
        ],
      );
    }
    if (_items.isEmpty) return Center(child: Text(i18n('film_empty')));
    return FilmGrid(
      cards: [for (final vod in _items) TvBoxVodCard(vod: vod, onTap: () => _openVod(_site!, vod))],
      hasMore: _hasMore,
      onMore: _loading ? null : () => unawaited(_loadCategory()),
    );
  }

  Widget _historyBody() {
    if (_history.isEmpty) return Center(child: Text(i18n('tvbox_history_empty')));
    return ListView.separated(
      padding: const EdgeInsets.symmetric(vertical: 8),
      itemCount: _history.length,
      separatorBuilder: (_, _) => const Divider(height: 1),
      itemBuilder: (context, index) {
        final payload = _history[index];
        final entry = tvboxFromPayload(payload);
        final episodeIndex = (payload['episodeIndex'] as num?)?.toInt();
        final routeFlag = '${payload['routeFlag'] ?? ''}'.trim();
        final parts = <String>[
          if (entry.site.name.isNotEmpty) entry.site.name,
          if (episodeIndex != null)
            i18n('tvbox_history_episode', args: {'n': '${(episodeIndex < 0 ? 0 : episodeIndex) + 1}'}),
          if (routeFlag.isNotEmpty) i18n('tvbox_history_route', args: {'route': routeFlag}),
        ];
        return ListTile(
          leading: SizedBox(
            width: 44,
            height: 60,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: FilmCover(url: entry.vod.coverUrl, title: entry.vod.title),
            ),
          ),
          title: Text(entry.vod.title, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text(parts.join(' · '), maxLines: 2, overflow: TextOverflow.ellipsis),
          trailing: IconButton(
            icon: const Icon(AppIcons.delete),
            tooltip: i18n('tvbox_history_remove'),
            onPressed: () => unawaited(_removeHistory(payload)),
          ),
          onTap: () => _openHistory(payload),
          onLongPress: () => unawaited(_removeHistory(payload)),
        );
      },
    );
  }
}

/// Subscription source management: a URL or pasted config text, depot
/// （仓库） choice and clearing. Returns the source map, an empty map for
/// clear, or null when backed out.
class TvBoxConfigPage extends ConsumerStatefulWidget {
  /// Creates the page with the currently loaded [config], when any.
  const new({required this.config, super.key});

  /// Currently loaded config (for depots/notice), or null.
  final TvBoxLoadedConfig? config;

  @override
  ConsumerState<TvBoxConfigPage> createState() => _TvBoxConfigPageState();
}

class _TvBoxConfigPageState extends ConsumerState<TvBoxConfigPage> {
  final TextEditingController _url = TextEditingController();
  final TextEditingController _text = TextEditingController();

  @override
  void initState() {
    super.initState();
    unawaited(_restore());
  }

  @override
  void dispose() {
    _url.dispose();
    _text.dispose();
    super.dispose();
  }

  Future<void> _restore() async {
    final saved = await FilmMarks.get(ref, 'config', 'tvbox', 'source');
    if (!mounted || saved == null) return;
    setState(() {
      if (saved['mode'] == 'text') {
        _text.text = '${saved['value'] ?? ''}';
      } else {
        _url.text = '${saved['value'] ?? ''}';
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final config = widget.config;
    final page = Scaffold(
      backgroundColor: Colors.transparent,
      appBar: AppBar(title: Text(i18n('tvbox_config'))),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (config != null) ...[
            Text(
              i18n('tvbox_config_loaded', args: {'count': '${config.sites.length}'}),
              style: Theme.of(context).textTheme.titleMedium,
            ),
            if (config.notice.isNotEmpty) ...[const SizedBox(height: 6), Text(config.notice)],
            if (config.diag.hint.isNotEmpty) ...[const SizedBox(height: 6), Text(config.diag.hint)],
            if (config.depots.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text(i18n('tvbox_depots'), style: Theme.of(context).textTheme.titleMedium),
              for (final depot in config.depots)
                ListTile(
                  title: Text(depot.name),
                  subtitle: Text(depot.url, maxLines: 1, overflow: TextOverflow.ellipsis),
                  trailing: depot.url == config.activeDepot ? const Icon(AppIcons.checkPassed) : null,
                  onTap: () =>
                      Navigator.of(context)
                          .pop(<String, Object?>{'mode': 'url', 'value': config.sourceUrl, 'depotUrl': depot.url}),
                ),
            ],
            const Divider(height: 32),
          ],
          Text(i18n('tvbox_subscription_url'), style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          TextField(
            controller: _url,
            keyboardType: TextInputType.url,
            decoration: InputDecoration(hintText: i18n('tvbox_subscription_hint'), border: const OutlineInputBorder()),
          ),
          const SizedBox(height: 8),
          FilledButton(
            onPressed: () {
              final value = _url.text.trim();
              if (value.isEmpty) return;
              Navigator.of(context).pop(<String, Object?>{'mode': 'url', 'value': value});
            },
            child: Text(i18n('tvbox_load')),
          ),
          const Divider(height: 32),
          Text(i18n('tvbox_paste_config'), style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          TextField(
            controller: _text,
            minLines: 4,
            maxLines: 10,
            decoration: InputDecoration(hintText: i18n('tvbox_paste_hint'), border: const OutlineInputBorder()),
          ),
          const SizedBox(height: 8),
          FilledButton(
            onPressed: () {
              final value = _text.text.trim();
              if (value.isEmpty) return;
              Navigator.of(context).pop(<String, Object?>{'mode': 'text', 'value': value});
            },
            child: Text(i18n('tvbox_load')),
          ),
          if (config != null) ...[
            const Divider(height: 32),
            OutlinedButton(
              onPressed: () => Navigator.of(context).pop(<String, Object?>{}),
              child: Text(i18n('tvbox_clear_config')),
            ),
          ],
        ],
      ),
    );
    return glassBackdropFor(context, page);
  }
}

/// One folder/category listing (folder vods open here).
class TvBoxCategoryPage extends ConsumerStatefulWidget {
  /// Creates the page for [categoryId] on [site].
  const new({required this.site, required this.categoryId, required this.title, this.fallbackSites = const [], super.key});

  /// Owning site.
  final TvBoxSite site;

  /// Category/folder id.
  final String categoryId;

  /// Page title.
  final String title;

  /// All config sites for cross-site detail fallback.
  final List<TvBoxSite> fallbackSites;

  @override
  ConsumerState<TvBoxCategoryPage> createState() => _TvBoxCategoryPageState();
}

class _TvBoxCategoryPageState extends ConsumerState<TvBoxCategoryPage> {
  List<TvBoxVod> _items = const [];
  int _page = 0;
  bool _hasMore = false;
  bool _loading = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load(reset: true));
  }

  Future<void> _load({bool reset = false}) async {
    if (_loading) return;
    setState(() {
      _loading = true;
      if (reset) {
        _items = const [];
        _page = 0;
        _error = null;
      }
    });
    try {
      final result = await ref.read(tvboxClientProvider).category(widget.site, widget.categoryId, page: _page + 1);
      if (!mounted) return;
      setState(() {
        _page = result.page;
        _items = reset ? result.items : [..._items, ...result.items];
        _hasMore = result.hasMore;
        _loading = false;
      });
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final page = Scaffold(
      backgroundColor: Colors.transparent,
      appBar: AppBar(title: Text(widget.title)),
      body: _loading && _items.isEmpty
          ? const Center(child: CircularProgressIndicator())
          : _error != null && _items.isEmpty
          ? FilmErrorView(message: _error!, onRetry: () => unawaited(_load(reset: true)))
          : _items.isEmpty
          ? Center(child: Text(i18n('film_empty')))
          : FilmGrid(
              cards: [
                for (final vod in _items)
                  TvBoxVodCard(
                    vod: vod,
                    onTap: () {
                      if (vod.folder) {
                        Navigator.of(context).push<void>(
                          MaterialPageRoute(
                            builder: (_) => TvBoxCategoryPage(site: widget.site, categoryId: vod.id, title: vod.title, fallbackSites: widget.fallbackSites),
                          ),
                        );
                      } else {
                        Navigator.of(context).push<void>(
                          MaterialPageRoute(
                            builder: (_) => TvBoxDetailPage(site: widget.site, vod: vod, fallbackSites: widget.fallbackSites),
                          ),
                        );
                      }
                    },
                  ),
              ],
              hasMore: _hasMore,
              onMore: _loading ? null : () => unawaited(_load()),
            ),
    );
    return glassBackdropFor(context, page);
  }
}

/// Search: current site (paged) or every supported site at once.
class TvBoxSearchPage extends ConsumerStatefulWidget {
  /// Creates the page for [config], starting on [site].
  const new({required this.config, required this.site, super.key});

  /// Loaded config (all sites).
  final TvBoxLoadedConfig config;

  /// Current site, when one is selected.
  final TvBoxSite? site;

  @override
  ConsumerState<TvBoxSearchPage> createState() => _TvBoxSearchPageState();
}

class _TvBoxSearchPageState extends ConsumerState<TvBoxSearchPage> {
  final TextEditingController _query = TextEditingController();
  bool _allSites = false;
  bool _loading = false;
  bool _searched = false;
  String? _error;
  List<TvBoxVod> _items = const [];
  int _page = 0;
  bool _hasMore = false;
  List<TvBoxSearchHit> _hits = const [];

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  Future<void> _search({bool reset = true}) async {
    final query = _query.text.trim();
    if (query.isEmpty || _loading) return;
    setState(() {
      _loading = true;
      _searched = true;
      _error = null;
      if (reset) {
        _items = const [];
        _hits = const [];
        _page = 0;
      }
    });
    try {
      final client = ref.read(tvboxClientProvider);
      if (_allSites) {
        final hits = await client.searchSites(widget.config.sites, query);
        if (!mounted) return;
        setState(() {
          _hits = hits;
          _loading = false;
        });
      } else {
        final site = widget.site;
        if (site == null) throw StateError(i18n('tvbox_no_supported_site'));
        final result = await client.search(site, query, page: _page + 1);
        if (!mounted) return;
        setState(() {
          _page = result.page;
          _items = reset ? result.items : [..._items, ...result.items];
          _hasMore = result.hasMore;
          _loading = false;
        });
      }
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  void _openVod(TvBoxSite site, TvBoxVod vod) {
    if (vod.folder) {
      Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => TvBoxCategoryPage(site: site, categoryId: vod.id, title: vod.title, fallbackSites: widget.config.sites),
        ),
      );
    } else {
      Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => TvBoxDetailPage(site: site, vod: vod, fallbackSites: widget.config.sites),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final page = Scaffold(
      backgroundColor: Colors.transparent,
      appBar: AppBar(
        title: TextField(
          controller: _query,
          autofocus: true,
          textInputAction: TextInputAction.search,
          decoration: InputDecoration(hintText: i18n('tvbox_search_hint'), border: InputBorder.none),
          onSubmitted: (_) => unawaited(_search()),
        ),
        actions: [
          IconButton(
            icon: const Icon(AppIcons.search),
            tooltip: i18n('film_search'),
            onPressed: () => unawaited(_search()),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: SegmentedButton<bool>(
              segments: [
                ButtonSegment(value: false, label: Text(widget.site?.name ?? i18n('tvbox_sites'))),
                ButtonSegment(value: true, label: Text(i18n('tvbox_search_all'))),
              ],
              selected: {_allSites},
              onSelectionChanged: (selection) {
                setState(() => _allSites = selection.single);
                if (_searched) unawaited(_search());
              },
            ),
          ),
          Expanded(child: _body()),
        ],
      ),
    );
    return glassBackdropFor(context, page);
  }

  Widget _body() {
    if (!_searched) return Center(child: Text(i18n('tvbox_search_hint')));
    if (_loading && _items.isEmpty && _hits.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error case final error?) {
      return FilmErrorView(message: error, onRetry: () => unawaited(_search()));
    }
    if (_allSites) {
      final hits = _hits.where((hit) => hit.items.isNotEmpty).toList();
      if (hits.isEmpty) return Center(child: Text(i18n('film_empty')));
      return ListView(
        children: [
          for (final hit in hits) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
              child: Text(hit.siteName, style: Theme.of(context).textTheme.titleMedium),
            ),
            for (final vod in hit.items)
              ListTile(
                leading: SizedBox(width: 40, height: 56, child: FilmCover(url: vod.coverUrl, headers: vod.coverHeaders, title: vod.title)),
                title: Text(vod.title),
                subtitle: Text(vod.remarks),
                onTap: () {
                  final site = widget.config.sites.where((s) => s.key == hit.siteKey).firstOrNull;
                  if (site != null) _openVod(site, vod);
                },
              ),
          ],
        ],
      );
    }
    if (_items.isEmpty) return Center(child: Text(i18n('film_empty')));
    return FilmGrid(
      cards: [for (final vod in _items) TvBoxVodCard(vod: vod, onTap: () => _openVod(widget.site!, vod))],
      hasMore: _hasMore,
      onMore: _loading ? null : () => unawaited(_search(reset: false)),
    );
  }
}
