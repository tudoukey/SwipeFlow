import 'package:meta/meta.dart';

/// TVBox site protocol type.
enum TvBoxSiteType {
  /// Type 0: XML CMS (MacCMS `ac=videolist`).
  cmsXml(0, 'CMS XML'),

  /// Type 1: JSON CMS (MacCMS `ac=detail`).
  cmsJson(1, 'CMS JSON'),

  /// Type 3: Android JAR/script spider; not runnable in pure Dart.
  spider(3, 'T3 JAR'),

  /// Type 4: T4 remote spider over HTTP.
  t4(4, 'T4'),

  /// Any other type value from a config.
  other(-1, '其他');

  new(this.value, this.label);

  /// Maps a config `type` value to a site type.
  factory fromValue(int value) => switch (value) {
    0 => TvBoxSiteType.cmsXml,
    1 => TvBoxSiteType.cmsJson,
    3 => TvBoxSiteType.spider,
    4 => TvBoxSiteType.t4,
    _ => TvBoxSiteType.other,
  };

  /// Config `type` value.
  final int value;

  /// Short protocol badge label.
  final String label;

  /// Whether this package can query the site directly.
  bool get supported => this == cmsXml || this == cmsJson || this == t4;
}

/// One VOD source from a subscription config.
@immutable
final class TvBoxSite {
  /// Creates a site.
  const new({
    required this.key,
    required this.name,
    required this.type,
    required this.api,
    this.ext = '',
    this.jar = '',
    this.playUrl = '',
    this.searchable = 1,
    this.quickSearch = 1,
    this.filterable = 1,
    this.changeable = 1,
    this.hide = 0,
    this.categories = const [],
    this.headers = const {},
    this.timeout = 0,
  });

  /// Site key.
  final String key;

  /// Display name.
  final String name;

  /// Protocol type.
  final TvBoxSiteType type;

  /// API endpoint (or spider class/script for type 3).
  final String api;

  /// Ext payload handed to T4/spider sites.
  final String ext;

  /// Spider jar reference for type 3 sites.
  final String jar;

  /// Site-level parse prefix (`json:...` for a JSON parse API).
  final String playUrl;

  /// Whether keyword search is allowed.
  final int searchable;

  /// Whether quick search is allowed.
  final int quickSearch;

  /// Whether category filters are offered.
  final int filterable;

  /// Whether the site may be switched to.
  final int changeable;

  /// Hidden flag from the config.
  final int hide;

  /// Category name allow-list from the config, empty for all.
  final List<String> categories;

  /// Extra request headers.
  final Map<String, String> headers;

  /// Per-site timeout in seconds, 0 for the default.
  final int timeout;

  /// Whether keyword search can run against this site.
  bool get canSearch => (type.supported || isJarSpider || isJsSpider || isPySpider) && api.isNotEmpty && searchable != 0;

  /// Type 3 site backed by a spider JAR class (`csp_Xxx`); runnable
  /// through the Android spider host when one is injected.
  bool get isJarSpider => type == TvBoxSiteType.spider && api.startsWith('csp_');

  /// Type 3 site backed by a JS (drpy/catvod) script; runnable
  /// through the Android QuickJS host when one is injected.
  bool get isJsSpider =>
      type == TvBoxSiteType.spider && RegExp(r'\.js(\?|;|#|$)', caseSensitive: false).hasMatch(api);

  /// Type 3 site backed by a Python script; runnable through the
  /// Android Chaquopy host when one is injected.
  bool get isPySpider =>
      type == TvBoxSiteType.spider && RegExp(r'\.py(\?|;|#|$)', caseSensitive: false).hasMatch(api);

  /// Short kind label for the site picker / diagnostics.
  String get kindLabel => switch (type) {
    TvBoxSiteType.spider when isJarSpider => 'T3 JAR',
    TvBoxSiteType.spider when isJsSpider => 'T3 JS',
    TvBoxSiteType.spider when isPySpider => 'T3 PY',
    _ => type.label,
  };
}

/// One child repository inside a multi-repo (`urls`) config.
@immutable
final class TvBoxDepot {
  /// Creates a depot.
  const new({required this.name, required this.url});

  /// Depot name.
  final String name;

  /// Depot config URL.
  final String url;
}

/// One live TV entry from a config's `lives` array or a playlist.
@immutable
final class TvBoxLiveSource {
  /// Creates a live source.
  const new({
    required this.name,
    this.url = '',
    this.type = 0,
    this.epg = '',
    this.headers = const {},
    this.channels = const [],
    this.remote = false,
  });

  /// Display name.
  final String name;

  /// Playlist URL (M3U/TXT), empty for inline channels.
  final String url;

  /// Live type value from the config.
  final int type;

  /// EPG URL template.
  final String epg;

  /// Extra request headers.
  final Map<String, String> headers;

  /// Inline channels when the config embeds them.
  final List<TvBoxLiveChannel> channels;

  /// Whether the source came from a remote config (local channel URLs
  /// are then refused).
  final bool remote;
}

/// One entry from a config's `parses` array.
@immutable
final class TvBoxParseRule {
  /// Creates a parse rule.
  const new({
    required this.name,
    required this.type,
    required this.url,
    this.flags = const [],
    this.headers = const {},
  });

  /// Rule name.
  final String name;

  /// 0 = web/iframe parse, 1 = JSON parse API.
  final int type;

  /// Parse endpoint; the episode URL is appended for type 1.
  final String url;

  /// Route flags this rule applies to; empty means all.
  final List<String> flags;

  /// Extra request headers.
  final Map<String, String> headers;
}

/// One host-scoped header rule from a config's root-level `headers`.
@immutable
final class TvBoxHostHeader {
  /// Creates a host header rule; [host] may be `*`, a wildcard such as
  /// `*.example.com`, or an exact host.
  const new({required this.host, this.headers = const {}});

  /// Host pattern.
  final String host;

  /// Headers injected for matching hosts.
  final Map<String, String> headers;
}

/// One host mapping from a config's root-level `hosts`.
@immutable
final class TvBoxHostRule {
  /// Creates a host mapping rule.
  const new({required this.host, required this.ip});

  /// Host or wildcard pattern.
  final String host;

  /// IP address the pattern resolves to.
  final String ip;
}

/// One proxy rule from a config's root-level `proxy`.
@immutable
final class TvBoxProxyRule {
  /// Creates a proxy rule.
  const new({this.hosts = const [], this.urls = const [], required this.proxy});

  /// Host patterns routed through [proxy]; empty with empty [urls] matches all.
  final List<String> hosts;

  /// URL prefixes (or host patterns) routed through [proxy].
  final List<String> urls;

  /// Proxy address (`http://host:port`, `socks5://host:port`, ...).
  final String proxy;
}

/// One DNS-over-HTTPS entry from a config's root-level `doh`.
@immutable
final class TvBoxDoh {
  /// Creates a DoH entry.
  const new({this.name = '', this.url = '', this.ips = const []});

  /// Display name / bootstrap host.
  final String name;

  /// DoH JSON endpoint.
  final String url;

  /// Bootstrap IPs for the DoH endpoint.
  final List<String> ips;
}

/// Compatibility summary from loading a config.
@immutable
final class TvBoxLoadDiagnostics {
  /// Creates diagnostics.
  const new({
    this.totalSites = 0,
    this.supportedSites = 0,
    this.type3Sites = 0,
    this.jarSites = 0,
    this.jsSites = 0,
    this.pySites = 0,
    this.otherSites = 0,
    this.hiddenSites = 0,
    this.builtinSites = 0,
    this.skippedNames = const [],
    this.hint = '',
  });

  /// Sites listed in the config.
  final int totalSites;

  /// Sites this package can query.
  final int supportedSites;

  /// Type 3 spider sites kept in the list.
  final int type3Sites;

  /// Type 3 JAR (`csp_`) sites; runnable via the Android spider host.
  final int jarSites;

  /// Type 3 JS script sites; runnable via the Android QuickJS host.
  final int jsSites;

  /// Type 3 Python script sites; runnable via the Android Chaquopy host.
  final int pySites;

  /// Sites dropped for an unknown type value.
  final int otherSites;

  /// Sites dropped as hidden or api-less.
  final int hiddenSites;

  /// Built-in fallback sites appended because none were supported.
  final int builtinSites;

  /// Names of the first few type 3 sites.
  final List<String> skippedNames;

  /// Human-readable compatibility hint, empty when nothing to explain.
  final String hint;
}

/// A parsed subscription config.
@immutable
final class TvBoxLoadedConfig {
  /// Creates a loaded config.
  const new({
    this.sourceUrl = '',
    this.depots = const [],
    this.activeDepot = '',
    this.sites = const [],
    this.lives = const [],
    this.parses = const [],
    this.flags = const [],
    this.headers = const [],
    this.hosts = const [],
    this.proxy = const [],
    this.doh = const [],
    this.logo = '',
    this.notice = '',
    this.wallpaper = '',
    this.diag = const TvBoxLoadDiagnostics(),
  });

  /// Final URL the config was fetched from (after redirects).
  final String sourceUrl;

  /// Child repositories when the subscription was a multi-repo manifest.
  final List<TvBoxDepot> depots;

  /// Depot URL that produced this config.
  final String activeDepot;

  /// VOD sites (type 3 sites included; querying them throws).
  final List<TvBoxSite> sites;

  /// Live sources.
  final List<TvBoxLiveSource> lives;

  /// Parse rules; also installed on the client for playback.
  final List<TvBoxParseRule> parses;

  /// Config-level route flags.
  final List<String> flags;

  /// Root-level host-scoped header rules.
  final List<TvBoxHostHeader> headers;

  /// Root-level host → IP mappings.
  final List<TvBoxHostRule> hosts;

  /// Root-level proxy rules.
  final List<TvBoxProxyRule> proxy;

  /// Root-level DNS-over-HTTPS entries.
  final List<TvBoxDoh> doh;

  /// Logo URL.
  final String logo;

  /// Notice text.
  final String notice;

  /// Wallpaper URL.
  final String wallpaper;

  /// Compatibility diagnostics.
  final TvBoxLoadDiagnostics diag;
}

/// One selectable filter value.
@immutable
final class TvBoxFilterOption {
  /// Creates an option.
  const new({required this.name, required this.value});

  /// Display name (`n`).
  final String name;

  /// Value (`v`) sent back as a filter.
  final String value;
}

/// One filter dimension of a category.
@immutable
final class TvBoxFilter {
  /// Creates a filter.
  const new({required this.key, required this.name, required this.options});

  /// Filter key sent in category requests.
  final String key;

  /// Display name.
  final String name;

  /// Selectable values.
  final List<TvBoxFilterOption> options;
}

/// One browsing category from a site's home response.
@immutable
final class TvBoxCategory {
  /// Creates a category.
  const new({required this.id, required this.name, this.filters = const []});

  /// Category id (`type_id`).
  final String id;

  /// Category name (`type_name`).
  final String name;

  /// Filter dimensions for this category.
  final List<TvBoxFilter> filters;
}

/// One movie, series, anime, variety show or folder entry.
@immutable
final class TvBoxVod {
  /// Creates a vod.
  const new({
    required this.siteKey,
    required this.siteName,
    required this.id,
    required this.title,
    this.coverUrl = '',
    this.coverHeaders = const {},
    this.remarks = '',
    this.typeName = '',
    this.year = '',
    this.area = '',
    this.lang = '',
    this.score = '',
    this.actor = '',
    this.director = '',
    this.content = '',
    this.action = '',
    this.folder = false,
  });

  /// Owning site key.
  final String siteKey;

  /// Owning site name.
  final String siteName;

  /// Vod id on that site.
  final String id;

  /// Title.
  final String title;

  /// Cover image URL.
  final String coverUrl;

  /// Headers the cover CDN requires (from `@Referer=` suffixes).
  final Map<String, String> coverHeaders;

  /// Remarks (更新至12集, HD中字, ...).
  final String remarks;

  /// Type/category name.
  final String typeName;

  /// Year as text.
  final String year;

  /// Area.
  final String area;

  /// Language.
  final String lang;

  /// Score as text.
  final String score;

  /// Actors line.
  final String actor;

  /// Director line.
  final String director;

  /// Synopsis, HTML stripped.
  final String content;

  /// Non-empty for config/login action cards.
  final String action;

  /// Whether this is a directory listed by category with [id] as tid.
  final bool folder;
}

/// Categories, filters and recommended items from a site's home.
@immutable
final class TvBoxHomeResult {
  /// Creates a home result.
  const new({required this.categories, required this.items});

  /// Browsing categories with their filters.
  final List<TvBoxCategory> categories;

  /// Recommended items when the site sends them.
  final List<TvBoxVod> items;
}

/// One page of category or search items.
@immutable
final class TvBoxPageResult {
  /// Creates a page result.
  const new({required this.items, required this.page, this.pageCount = 0, this.total = 0, this.hasMore = false});

  /// Items on this page.
  final List<TvBoxVod> items;

  /// Page number (1-based).
  final int page;

  /// Total pages when reported.
  final int pageCount;

  /// Total items when reported.
  final int total;

  /// Whether more pages exist.
  final bool hasMore;
}

/// One playable episode inside a route.
@immutable
final class TvBoxEpisode {
  /// Creates an episode.
  const new({required this.name, required this.url, required this.index});

  /// Episode name (第1集, HD, ...).
  final String name;

  /// Episode URL or spider play id.
  final String url;

  /// Position within the route.
  final int index;
}

/// Episodes grouped under one line/flag.
@immutable
final class TvBoxPlayRoute {
  /// Creates a route.
  const new({required this.flag, required this.episodes});

  /// Line flag （线路1, m3u8, ...).
  final String flag;

  /// Episodes on this line.
  final List<TvBoxEpisode> episodes;
}

/// Full vod metadata plus parsed playback routes.
@immutable
final class TvBoxVodDetail {
  /// Creates a detail.
  const new({required this.vod, required this.routes, this.sourceSite});

  /// The vod.
  final TvBoxVod vod;

  /// Site the routes actually came from when detail fell back to a
  /// cross-site search (榜单/豆瓣站本身没有选集); null = the site
  /// the user opened. Playback must resolve against this site.
  final TvBoxSite? sourceSite;

  /// Playback routes from `vod_play_from`/`vod_play_url`.
  final List<TvBoxPlayRoute> routes;
}

/// One site's results from an aggregated search.
@immutable
final class TvBoxSearchHit {
  /// Creates a hit.
  const new({required this.siteKey, required this.siteName, this.items = const [], this.error = ''});

  /// Site key.
  final String siteKey;

  /// Site name.
  final String siteName;

  /// Matching items.
  final List<TvBoxVod> items;

  /// Failure message when the site errored.
  final String error;
}

/// One candidate stream when a site returns multi-quality pairs.
@immutable
final class TvBoxPlayStream {
  /// Creates a stream.
  const new({required this.label, required this.url});

  /// Quality/line label.
  final String label;

  /// Stream URL.
  final String url;
}

/// An external subtitle returned with playback.
@immutable
final class TvBoxSubtitleTrack {
  /// Creates a track.
  const new({required this.url, this.name = '', this.lang = '', this.format = ''});

  /// Subtitle URL.
  final String url;

  /// Track name.
  final String name;

  /// Language.
  final String lang;

  /// Format (srt, vtt, ass, ...).
  final String format;
}

/// Resolved playback payload for one episode.
@immutable
final class TvBoxPlayResult {
  /// Creates a play result.
  const new({
    required this.url,
    this.streams = const [],
    this.headers = const {},
    this.parse = false,
    this.jx = false,
    this.playUrl = '',
    this.format = '',
    this.subs = const [],
    this.danmakuUrl = '',
    this.message = '',
  });

  /// Playable stream URL (first of [streams] when present).
  final String url;

  /// Multi-quality candidates when the site returned pairs.
  final List<TvBoxPlayStream> streams;

  /// Headers the stream requires.
  final Map<String, String> headers;

  /// Whether the URL still needs web sniffing/external parse.
  final bool parse;

  /// Whether the site asked for parse （解析） handling.
  final bool jx;

  /// Site parse prefix carried from the response.
  final String playUrl;

  /// Stream format hint.
  final String format;

  /// External subtitles.
  final List<TvBoxSubtitleTrack> subs;

  /// Danmaku URL when the site returns one.
  final String danmakuUrl;

  /// Server message.
  final String message;
}

/// Result of sniffing a web player page for its real media URL.
@immutable
final class TvBoxSniffResult {
  /// Creates a sniff result.
  const new({required this.url, this.headers = const {}, this.message = ''});

  /// Captured media URL; empty when nothing was found.
  final String url;

  /// Request headers captured for the media URL.
  final Map<String, String> headers;

  /// Failure/timeout reason when [url] is empty.
  final String message;
}

/// One live TV channel with one or more stream URLs (lines).
@immutable
final class TvBoxLiveChannel {
  /// Creates a channel.
  const new({required this.name, required this.urls, this.group = '', this.logo = '', this.headers = const {}});

  /// Channel name.
  final String name;

  /// Group/category name.
  final String group;

  /// Logo URL.
  final String logo;

  /// Stream URLs (lines).
  final List<String> urls;

  /// Headers the streams require.
  final Map<String, String> headers;
}

/// Channels grouped by category name.
@immutable
final class TvBoxLiveGroup {
  /// Creates a group.
  const new({required this.name, required this.channels});

  /// Group name.
  final String name;

  /// Channels in the group.
  final List<TvBoxLiveChannel> channels;
}
