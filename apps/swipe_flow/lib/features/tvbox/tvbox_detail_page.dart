import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:live_ui/live_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:swipe_flow/app/film_gateway.dart';
import 'package:swipe_flow/features/tvbox/tvbox_widgets.dart';
import 'package:swipe_flow/i18n/i18n.dart';
import 'package:swipe_flow/shared/adaptive/adaptive_list_detail.dart';
import 'package:swipe_flow/shared/adaptive/glass_app_bar.dart';
import 'package:swipe_flow/shared/background/custom_background.dart';
import 'package:swipe_flow/shared/film_marks.dart';
import 'package:swipe_flow/shared/film_player_page.dart';
import 'package:vod_tvbox/vod_tvbox.dart';

/// TVBox vod detail: synopsis, local follow toggle, playback routes
/// （线路） and the episode grid, resuming at the last-watched episode.
class TvBoxDetailPage extends ConsumerStatefulWidget {
  /// Creates the page for [vod] on [site]; [autoResume] starts
  /// playback at the last-watched episode once loaded (unified
  /// history).
  const new({required this.site, required this.vod, this.autoResume = false, this.fallbackSites = const [], super.key});

  /// Whether to play the resume episode as soon as the detail loads.
  final bool autoResume;

  /// Owning site.
  final TvBoxSite site;

  /// The vod as listed (detail reloads the full record).
  final TvBoxVod vod;

  /// All config sites, for cross-site detail fallback when this
  /// site is a 榜单/豆瓣站 with no episodes of its own.
  final List<TvBoxSite> fallbackSites;

  @override
  ConsumerState<TvBoxDetailPage> createState() => _TvBoxDetailPageState();
}

class _TvBoxDetailPageState extends ConsumerState<TvBoxDetailPage> {
  TvBoxVodDetail? _detail;
  int _routeIndex = 0;
  bool _followed = false;
  bool _autoResumed = false;
  int? _progressIndex;
  String? _error;

  TvBoxClient get _client => ref.read(tvboxClientProvider);

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    if (mounted && _error != null) setState(() => _error = null);
    try {
      final detail = await _client.detail(widget.site, widget.vod.id, title: widget.vod.title, fallbackSites: widget.fallbackSites);
      final followed = await FilmMarks.isMarked(ref, 'follow', 'tvbox', tvboxItemId(widget.vod));
      final progress = await FilmMarks.get(ref, 'progress', 'tvbox', tvboxItemId(widget.vod));
      if (!mounted) return;
      setState(() {
        _detail = detail;
        _routeIndex = pickTvBoxDefaultRoute(detail.routes)
            .clamp(0, detail.routes.isEmpty ? 0 : detail.routes.length - 1);
        _followed = followed;
        _progressIndex = (progress?['episodeIndex'] as num?)?.toInt();
        _error = null;
      });
      if (widget.autoResume && !_autoResumed && detail.routes.isNotEmpty) {
        final route = detail.routes[_routeIndex];
        if (route.episodes.isNotEmpty) {
          _autoResumed = true;
          _play((_progressIndex ?? 0).clamp(0, route.episodes.length - 1));
        }
      }
    } on Object catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  Future<FilmStream> _resolveEpisode(TvBoxPlayRoute route, int index, {String url = ''}) async {
    final episode = route.episodes[index];
    final result = await _client.play(_detail?.sourceSite ?? widget.site, route.flag, url.isEmpty ? episode.url : url);
    if (result.url.isEmpty || (result.parse && !isTvBoxDirectMediaUrl(result.url))) {
      throw StateError(result.message.isEmpty ? i18n('tvbox_parse_needed') : result.message);
    }
    if (isTvBoxCloudEpisodeUrl(episode.url)) {
      // Cloud drive qualities are already direct, signed streams sharing the
      // same headers: switching quality reuses them without saving the file
      // into the drive a second time.
      FilmStream build(String selectedUrl) => FilmStream(
        url: selectedUrl,
        headers: result.headers,
        options: [
          for (final stream in result.streams)
            FilmStreamOption(
              label: stream.label,
              selected: stream.url == selectedUrl,
              resolve: () async => build(stream.url),
            ),
        ],
      );
      return build(result.url);
    }
    return FilmStream(
      url: result.url,
      headers: result.headers,
      options: [
        for (final stream in result.streams)
          FilmStreamOption(
            label: stream.label,
            selected: stream.url == result.url,
            resolve: () => _resolveEpisode(route, index, url: stream.url),
          ),
      ],
    );
  }

  void _play(int index) {
    final detail = _detail;
    if (detail == null || detail.routes.isEmpty) return;
    final route = detail.routes[_routeIndex];
    if (route.episodes.isEmpty) return;
    unawaited(
      Navigator.of(context)
          .push<void>(
            MaterialPageRoute(
              builder: (_) => FilmPlayerPage(
                title: detail.vod.title,
                site: 'tvbox',
                episodeCount: route.episodes.length,
                startIndex: index,
                episodeLabel: (i) => route.episodes[i].name,
                resolve: (i) => _resolveEpisode(route, i),
                onOpened: (i) => unawaited(
                  FilmMarks.put(ref, 'progress', 'tvbox', tvboxItemId(detail.vod), {
                    ...tvboxVodPayload(detail.sourceSite ?? widget.site, detail.vod),
                    'episodeIndex': i,
                    'routeFlag': route.flag,
                  }),
                ),
              ),
            ),
          )
          .then((_) => unawaited(_load())),
    );
  }

  @override
  Widget build(BuildContext context) {
    final detail = _detail;
    final glass = vodGlassTopBarEnabled(ref);
    final page = Scaffold(
      backgroundColor: Colors.transparent,
      extendBodyBehindAppBar: glass,
      appBar: GlassAppBar(
        glass: glass,
        leading: adaptiveDetailLeading(context),
        title: Text(detail?.vod.title ?? widget.vod.title),
      ),
      body: GlassAppBarInset(
        glass: glass,
        child: switch ((detail, _error)) {
          (null, final String error) => FilmErrorView(message: error, onRetry: () => unawaited(_load())),
          (null, null) => Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const CircularProgressIndicator(),
                const SizedBox(height: 16),
                Text(
                  i18nChinese ? '正在获取影片详情…' : 'Loading details…',
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              ],
            ),
          ),
          (final TvBoxVodDetail detail, _) => _content(detail),
        },
      ),
    );
    return glassBackdropFor(context, page);
  }

  Widget _content(TvBoxVodDetail detail) {
    final vod = detail.vod;
    final route = detail.routes.isEmpty ? null : detail.routes[_routeIndex];
    final resume = route == null || route.episodes.isEmpty
        ? 0
        : (_progressIndex ?? 0).clamp(0, route.episodes.length - 1);
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 110,
              height: 150,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: FilmCover(url: vod.coverUrl, headers: vod.coverHeaders, title: vod.title),
              ),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(vod.title, style: Theme.of(context).textTheme.titleLarge),
                  const SizedBox(height: 6),
                  Text(
                    [
                      if (vod.score.isNotEmpty) vod.score,
                      if (vod.year.isNotEmpty) vod.year,
                      if (vod.area.isNotEmpty) vod.area,
                      if (vod.typeName.isNotEmpty) vod.typeName,
                      if (vod.remarks.isNotEmpty) vod.remarks,
                    ].join(' · '),
                  ),
                  if (vod.actor.isNotEmpty) ...[const SizedBox(height: 6), Text(vod.actor)],
                  if (vod.director.isNotEmpty) ...[const SizedBox(height: 4), Text(vod.director)],
                  const SizedBox(height: 4),
                  Text(widget.site.name, style: Theme.of(context).textTheme.bodySmall),
                ],
              ),
            ),
          ],
        ),
        if (vod.content.isNotEmpty) ...[
          const SizedBox(height: 16),
          Text(i18n('film_intro'), style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 6),
          Text(vod.content),
        ],
        const SizedBox(height: 16),
        Row(
          children: [
            Expanded(
              child: FilledButton.icon(
                onPressed: route == null || route.episodes.isEmpty ? null : () => _play(resume),
                icon: const Icon(AppIcons.vodCatalog),
                label: Text(
                  _progressIndex == null || route == null || route.episodes.isEmpty
                      ? i18n('film_play_first')
                      : i18n('film_resume', args: {'episode': route.episodes[resume].name}),
                ),
              ),
            ),
            const SizedBox(width: 12),
            OutlinedButton.icon(
              onPressed: () => unawaited(
                FilmMarks.toggle(ref, 'follow', 'tvbox', tvboxItemId(vod), tvboxVodPayload(widget.site, vod)).then((
                  followed,
                ) {
                  if (mounted) setState(() => _followed = followed);
                }),
              ),
              icon: Icon(_followed ? AppIcons.homeFavoritesSelected : AppIcons.homeFavorites),
              label: Text(_followed ? i18n('film_followed') : i18n('film_follow')),
            ),
          ],
        ),
        if (detail.routes.length > 1) ...[
          const SizedBox(height: 20),
          Text(i18n('tvbox_routes'), style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (var i = 0; i < detail.routes.length; i++)
                ChoiceChip(
                  label: Text(detail.routes[i].flag),
                  selected: i == _routeIndex,
                  onSelected: (_) => setState(() => _routeIndex = i),
                ),
            ],
          ),
        ],
        const SizedBox(height: 20),
        Text(
          i18n('film_episodes', args: {'count': '${route?.episodes.length ?? 0}'}),
          style: Theme.of(context).textTheme.titleMedium,
        ),
        const SizedBox(height: 10),
        if (route == null || route.episodes.isEmpty)
          Text(i18n('film_empty'))
        else
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 4,
              childAspectRatio: 2.2,
              crossAxisSpacing: 8,
              mainAxisSpacing: 8,
            ),
            itemCount: route.episodes.length,
            itemBuilder: (context, index) => OutlinedButton(
              onPressed: () => _play(index),
              style: index == _progressIndex
                  ? OutlinedButton.styleFrom(side: BorderSide(color: Theme.of(context).colorScheme.primary, width: 2))
                  : null,
              child: Text(route.episodes[index].name, maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
          ),
      ],
    );
  }
}
