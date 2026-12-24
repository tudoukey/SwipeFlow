import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:vod_tvbox/src/cloud_drive.dart';
import 'package:vod_tvbox/src/flex.dart';
import 'package:vod_tvbox/src/models.dart';
import 'package:vod_tvbox/src/protocol.dart';

/// One HTTP exchange; injectable for tests. Result [headers] are
/// response headers with lower-cased names.
typedef TvBoxTransport = Future<({int status, Map<String, String> headers, String body, Uri finalUri})> Function(
  String method,
  Uri uri,
  Map<String, String> headers,
  String? body,
);

/// Runs one type 3 JAR spider action on the platform host (Android
/// DexClassLoader, the TVBoxOSC/FongMi approach) and returns the
/// spider's JSON string. [action] is one of home/category/detail/
/// search/play; [args] carries tid/pg/wd/ids/flag/id as strings and the
/// config route flags as a `vipFlags` list for play.
typedef TvBoxSpiderHost = Future<String> Function(TvBoxSite site, String action, Map<String, Object?> args);

/// Pushes the loaded config's root network options (headers, hosts,
/// proxy, doh) to the platform host.
typedef TvBoxNetConfigSink = Future<void> Function(Map<String, Object?> config);

/// Sniffs a web player page (a parse=1 page URL or a type-0 sniff rule
/// URL with the episode URL appended) for the real media URL. Returns
/// null when no sniffer is available or nothing came back; the
/// failure reason, when known, is in [TvBoxSniffResult.message].
typedef TvBoxWebSniffer = Future<TvBoxSniffResult?> Function(
  String url,
  Map<String, String> headers, {
  int timeoutMs,
});

/// Decompresses a deflate-encoded body, accepting both raw deflate and
/// zlib-wrapped bytes; null when neither shape inflates.
List<int>? decodeTvBoxDeflateBody(List<int> bytes) {
  for (final raw in const [true, false]) {
    try {
      return ZLibDecoder(raw: raw).convert(bytes);
    } on Object {
      // Try the other deflate shape.
    }
  }
  return null;
}

/// Why a TVBox operation failed.
enum TvBoxErrorKind {
  /// No subscription configured.
  emptySubscription,

  /// The document is none of the subscription formats.
  notSubscription,

  /// Type 3 Android JAR/script spider: not runnable in pure Dart.
  unsupportedType3,

  /// Unsupported site type.
  unsupportedSite,

  /// No playable stream URL returned.
  noPlayableUrl,

  /// Config fetch/parse failure.
  invalidConfig,

  /// Site response could not be parsed.
  invalidResponse,

  /// Transport-level HTTP failure.
  http,
}

/// A TVBox failure.
final class TvBoxException implements Exception {
  /// Creates the exception.
  const new(this.kind, this.message, {this.status = 0});

  /// Failure category.
  final TvBoxErrorKind kind;

  /// Human-readable message.
  final String message;

  /// HTTP status when relevant.
  final int status;

  @override
  String toString() => message;
}

final class _DepotException implements Exception {
  const new(this.cause);

  final TvBoxException cause;
}

final class _SiteResult {
  new({
    this.classes = const [],
    this.filters = const {},
    this.items = const [],
    this.routes = const [],
    this.pageNo = 0,
    this.pageCount = 0,
    this.total = 0,
    this.limit = 0,
  });

  final List<TvBoxCategory> classes;
  final Map<String, List<TvBoxFilter>> filters;
  final List<TvBoxVod> items;
  final List<List<TvBoxPlayRoute>> routes;
  final int pageNo;
  final int pageCount;
  final int total;
  final int limit;

  TvBoxPageResult page(int requested) {
    final page = pageNo > 0 ? pageNo : requested;
    return TvBoxPageResult(
      items: items,
      page: page,
      pageCount: pageCount,
      total: total,
      hasMore: pageCount > 0 ? page < pageCount : items.isNotEmpty && (limit == 0 || items.length >= limit),
    );
  }
}

/// Pure Dart TVBox protocol client: subscription configs (including the
/// encrypted wrappers, relative references and multi-repo depots), CMS
/// XML/JSON sites (type 0/1), T4 remote sites (type 4), JSON parse APIs
/// and M3U/TXT live playlists. Type 3 JAR/script spiders are listed but
/// every operation on them throws [TvBoxErrorKind.unsupportedType3].
final class TvBoxClient {
  /// Creates a client; transport defaults to dart:io. [tmdbApiKey] is read
  /// on each lookup so a key saved in settings takes effect at once; an
  /// empty value keeps TMDB out of every request.
  new({
    TvBoxTransport? transport,
    String userAgent = tvBoxUserAgent,
    TvBoxSpiderHost? spiderHost,
    TvBoxNetConfigSink? netConfigSink,
    TvBoxWebSniffer? webSniffer,
    String Function()? tmdbApiKey,
    TvBoxCloudDriveResolver? cloudDrive,
  }) : _injectedTransport = transport,
       _spiderHost = spiderHost,
       _netConfigSink = netConfigSink,
       _webSniffer = webSniffer,
       _tmdbApiKey = tmdbApiKey,
       _cloudDrive = cloudDrive,
       _userAgent = userAgent.trim().isEmpty ? tvBoxUserAgent : userAgent.trim();

  final TvBoxTransport? _injectedTransport;
  final TvBoxSpiderHost? _spiderHost;
  final TvBoxNetConfigSink? _netConfigSink;
  final TvBoxWebSniffer? _webSniffer;
  final String Function()? _tmdbApiKey;
  final TvBoxCloudDriveResolver? _cloudDrive;

  TvBoxTransport get _transport => _injectedTransport ?? _defaultTransport;

  Future<({int status, Map<String, String> headers, String body, Uri finalUri})> _defaultTransport(
    String method,
    Uri uri,
    Map<String, String> headers,
    String? body,
  ) => _ioTransport(method, uri, headers, body, proxyRules: _proxyRules);

  /// Whether type 3 JAR (`csp_`) sites can run on this platform.
  bool get jarSpiderSupported => _spiderHost != null;

  /// Whether type 3 JS (drpy/catvod) sites can run on this platform.
  bool get jsSpiderSupported => _spiderHost != null;

  /// Whether type 3 PY (Python) sites can run on this platform.
  bool get pySpiderSupported => _spiderHost != null;

  /// Built-in CMS JSON fallback sites, appended when a config has no
  /// supported site so the browse page is never a dead end. Public
  /// MacCMS collection APIs, verified live 2026-12-17.
  static const builtinSites = <TvBoxSite>[
    TvBoxSite(key: 'builtin_lzi', name: '内置 · 量子资源', type: TvBoxSiteType.cmsJson, api: 'https://cj.lziapi.com/api.php/provide/vod/'),
    TvBoxSite(key: 'builtin_ff', name: '内置 · 非凡资源', type: TvBoxSiteType.cmsJson, api: 'https://api.ffzyapi.com/api.php/provide/vod/'),
    TvBoxSite(key: 'builtin_bd', name: '内置 · 百度资源', type: TvBoxSiteType.cmsJson, api: 'https://api.apibdzy.com/api.php/provide/vod/'),
    TvBoxSite(key: 'builtin_wj', name: '内置 · 无尽资源', type: TvBoxSiteType.cmsJson, api: 'https://api.wujinapi.me/api.php/provide/vod/'),
  ];

  /// A config holding only the built-in fallback sites.
  TvBoxLoadedConfig builtinConfig() => TvBoxLoadedConfig(
    sites: builtinSites,
    diag: TvBoxLoadDiagnostics(
      totalSites: builtinSites.length,
      supportedSites: builtinSites.length,
      builtinSites: builtinSites.length,
      hint: '内置 CMS 站点，可直接浏览；也可在配置里填自己的订阅。',
    ),
  );
  final String _userAgent;
  List<TvBoxParseRule> _parses = const [];
  List<String> _flags = const [];
  List<TvBoxHostHeader> _rootHeaders = const [];
  List<TvBoxProxyRule> _proxyRules = const [];

  /// Parse rules from the last loaded config, used by [play].
  List<TvBoxParseRule> get parses => _parses;

  void _applyConfig(TvBoxLoadedConfig config) {
    _parses = config.parses;
    _flags = config.flags;
    _rootHeaders = config.headers;
    _proxyRules = config.proxy;
  }

  Map<String, Object?> _netConfigPayload(TvBoxLoadedConfig config) => {
    'headers': [
      for (final rule in config.headers) {'host': rule.host, 'header': rule.headers},
    ],
    'hosts': {
      for (final rule in config.hosts) rule.host: rule.ip,
    },
    'proxy': [
      for (final rule in config.proxy) {'hosts': rule.hosts, 'urls': rule.urls, 'url': rule.proxy},
    ],
    'doh': [
      for (final rule in config.doh) {'name': rule.name, 'url': rule.url, 'ips': rule.ips},
    ],
  };

  Future<void> _pushNetConfig(TvBoxLoadedConfig config) async {
    final sink = _netConfigSink;
    if (sink == null) return;
    try {
      await sink(_netConfigPayload(config));
    } on Object {
      // Best-effort: the platform host keeps its previous network options.
    }
  }

  Map<String, String> _withConfigHeaders(String host, Map<String, String> headers) {
    if (_rootHeaders.isEmpty || host.trim().isEmpty) return headers;
    final matched = tvBoxHeadersForHost(_rootHeaders, host);
    if (matched.isEmpty) return headers;
    return mergeTvBoxHeaders(matched, headers);
  }

  Map<String, String> _configHeadersForUrl(String url) {
    if (_rootHeaders.isEmpty) return const {};
    final host = Uri.tryParse(url)?.host ?? '';
    if (host.isEmpty) return const {};
    return tvBoxHeadersForHost(_rootHeaders, host);
  }

  // ------------------------------------------------------------- config

  /// Fetches a subscription (http(s) URL or local file path), decodes
  /// the encrypted wrappers and resolves multi-repo depots. [depotUrl]
  /// selects a child repository; [userAgent] overrides the fetch UA.
  Future<TvBoxLoadedConfig> loadConfig(String subscriptionUrl, {String depotUrl = '', String userAgent = ''}) async {
    final url = subscriptionUrl.trim();
    if (url.isEmpty) {
      throw const TvBoxException(TvBoxErrorKind.emptySubscription, '还没有配置订阅地址');
    }
    final config = await _loadConfig(url, depotUrl.trim(), userAgent.trim(), 0, allowLocal: !isTvBoxHttpUrl(url));
    _applyConfig(config);
    await _pushNetConfig(config);
    return config;
  }

  /// Parses pasted config text: a TVBox JSON config, a JSON array of
  /// sites, an M3U/TXT live playlist, or `名称|接口地址` lines.
  Future<TvBoxLoadedConfig> parseTextConfig(String rawText) async {
    final text = decodeTvBoxConfigText(rawText).trim();
    if (text.isEmpty) {
      throw const TvBoxException(TvBoxErrorKind.emptySubscription, '还没有配置订阅地址');
    }
    final config = await _parseConfig(text, '', '', '', '', 0, allowLocal: false);
    _applyConfig(config);
    await _pushNetConfig(config);
    return config;
  }

  Future<TvBoxLoadedConfig> _loadConfig(
    String url,
    String depotUrl,
    String customUa,
    int depth, {
    required bool allowLocal,
  }) async {
    if (!isTvBoxHttpUrl(url) || customUa.isNotEmpty) {
      return await _loadConfigWithHeaders(
        url,
        depotUrl,
        customUa,
        depth,
        allowLocal: allowLocal,
        headers: customUa.isEmpty ? const {} : {'User-Agent': customUa},
      );
    }
    // Disguised shortlinks serve HTML to browser UAs and only return the
    // real config to a TVBox okhttp UA; fall back once to the client UA.
    try {
      return await _loadConfigWithHeaders(
        url,
        depotUrl,
        customUa,
        depth,
        allowLocal: allowLocal,
        headers: const {'User-Agent': 'okhttp/3.15'},
      );
    } on _DepotException catch (e) {
      throw e.cause;
    } on Object {
      if (_userAgent == 'okhttp/3.15') rethrow;
      return await _loadConfigWithHeaders(url, depotUrl, customUa, depth, allowLocal: allowLocal, headers: const {});
    }
  }

  Future<TvBoxLoadedConfig> _loadConfigWithHeaders(
    String url,
    String depotUrl,
    String customUa,
    int depth, {
    required bool allowLocal,
    required Map<String, String> headers,
  }) async {
    final fetched = await _fetchSource(url, headers, allowLocal: allowLocal);
    var text = decodeTvBoxConfigText(fetched.body).trim();
    if (text.isEmpty) {
      throw TvBoxException(TvBoxErrorKind.invalidConfig, '订阅地址返回为空：$url');
    }
    if (isTvBoxHttpUrl(fetched.finalUrl) && text.startsWith('{')) {
      text = fixTvBoxRelativeRefs(fetched.finalUrl, text);
    }
    return await _parseConfig(
      text,
      url,
      fetched.finalUrl,
      depotUrl,
      customUa,
      depth,
      allowLocal: allowLocal && !isTvBoxHttpUrl(fetched.finalUrl),
    );
  }

  Future<TvBoxLoadedConfig> _parseConfig(
    String text,
    String subscriptionUrl,
    String finalUrl,
    String depotUrl,
    String customUa,
    int depth, {
    required bool allowLocal,
  }) async {
    final defaultLiveHeaders = customUa.isEmpty ? const <String, String>{} : {'User-Agent': customUa};
    if (isTvBoxLivePlaylist(text)) {
      return TvBoxLoadedConfig(
        sourceUrl: finalUrl,
        lives: [
          TvBoxLiveSource(
            name: firstNonEmpty([_pathBase(finalUrl), '直播']),
            url: finalUrl,
            headers: defaultLiveHeaders,
            channels: parseTvBoxPlaylist(text, defaults: defaultLiveHeaders, allowLocal: allowLocal),
          ),
        ],
      );
    }

    var root = const <String, Object?>{};
    var rawSites = <Object?>[];
    if (text.startsWith('{')) {
      final decoded = _decodeJson(stripTvBoxJsonComments(text), '订阅内容不是有效的 TVBox 配置');
      root = flexMap(decoded) ?? const {};
      rawSites = flexList(root['sites']);
    } else if (text.startsWith('[')) {
      final decoded = _decodeJson(stripTvBoxJsonComments(text), '站点列表数据无法识别');
      rawSites = flexList(decoded);
      rawSites = [for (final site in rawSites) _inferSiteType(site)];
    } else {
      rawSites = _parseSiteLines(text);
    }
    if (rawSites.isEmpty && !text.startsWith('{')) {
      throw const TvBoxException(
        TvBoxErrorKind.notSubscription,
        '没有找到站点：需要 TVBox JSON 配置、站点数组、M3U/TXT 播放列表或「名称|接口地址」文本',
      );
    }

    final rawUrls = flexList(root['urls']);
    if (rawUrls.isNotEmpty && rawSites.isEmpty) {
      final childAllowLocal = allowLocal && !isTvBoxHttpUrl(finalUrl);
      final depots = <TvBoxDepot>[];
      for (final raw in rawUrls) {
        final depot = flexMap(raw);
        if (depot == null) continue;
        final url = flexStr(depot['url']);
        if (url.isEmpty) continue;
        final resolved = resolveTvBoxRef(finalUrl, url);
        if (isTvBoxUncPath(url) || isTvBoxUncPath(resolved)) continue;
        if (!childAllowLocal && !isTvBoxHttpUrl(resolved)) continue;
        depots.add(TvBoxDepot(name: flexStr(depot['name']), url: resolved));
      }
      if (depots.isEmpty) {
        throw const _DepotException(
          TvBoxException(TvBoxErrorKind.invalidConfig, '多仓订阅里没有可用的仓库地址'),
        );
      }
      if (depth >= 3) {
        throw const _DepotException(TvBoxException(TvBoxErrorKind.invalidConfig, '多仓订阅嵌套太深'));
      }
      var active = depots.first.url;
      if (depotUrl.isNotEmpty && depots.any((d) => d.url == depotUrl)) active = depotUrl;
      final TvBoxLoadedConfig child;
      try {
        child = await _loadConfig(active, '', customUa, depth + 1, allowLocal: childAllowLocal);
      } on Object catch (error) {
        throw _DepotException(TvBoxException(TvBoxErrorKind.invalidConfig, '加载仓库失败（$active）：$error'));
      }
      return TvBoxLoadedConfig(
        sourceUrl: child.sourceUrl,
        depots: depots,
        activeDepot: active,
        sites: child.sites,
        lives: child.lives,
        parses: child.parses,
        flags: child.flags,
        headers: child.headers,
        hosts: child.hosts,
        proxy: child.proxy,
        doh: child.doh,
        logo: child.logo,
        notice: child.notice,
        wallpaper: child.wallpaper,
        diag: child.diag,
      );
    }

    // A bare site endpoint answers with home content instead of a
    // config; treat the subscription URL as that one site. A MacCMS API
    // wraps its list in code+msg, which T4 has not.
    if (rawSites.isEmpty &&
        flexList(root['lives']).isEmpty &&
        (root['class'] != null || root['list'] != null) &&
        finalUrl.isNotEmpty) {
      final isCms = root['code'] != null && root['msg'] != null;
      final type = isCms ? TvBoxSiteType.cmsJson : TvBoxSiteType.t4;
      return TvBoxLoadedConfig(
        sourceUrl: finalUrl,
        sites: [TvBoxSite(key: isCms ? 'cms' : 't4', name: _bareSiteName(type, finalUrl), type: type, api: finalUrl)],
        diag: const TvBoxLoadDiagnostics(totalSites: 1, supportedSites: 1),
      );
    }

    final sites = <TvBoxSite>[];
    var type3Count = 0;
    var jarCount = 0;
    var jsCount = 0;
    var pyCount = 0;
    var otherCount = 0;
    var hiddenCount = 0;
    final skippedNames = <String>[];
    for (final raw in rawSites) {
      final site = flexMap(raw);
      if (site == null) continue;
      final type = TvBoxSiteType.fromValue(_flexIntOr(site['type'], 0));
      final api = flexStr(site['api']);
      if (api.isEmpty || _flexIntOr(site['hide'], 0) == 1) {
        hiddenCount++;
        continue;
      }
      if (type == TvBoxSiteType.other) {
        otherCount++;
        continue;
      }
      final resolvedApi = type == TvBoxSiteType.spider
          ? _resolveSpiderApi(finalUrl, api)
          : unwrapTvBoxLocalProxyUrl(resolveTvBoxRef(finalUrl, api));
      var key = flexStr(site['key']);
      if (key.isEmpty) key = resolvedApi;
      var name = flexStr(site['name']);
      if (name.isEmpty) name = key;
      if (type == TvBoxSiteType.spider) {
        type3Count++;
        if (api.startsWith('csp_')) {
          jarCount++;
        } else if (RegExp(r'\.js(\?|;|#|$)', caseSensitive: false).hasMatch(api)) {
          jsCount++;
          if (skippedNames.length < 12) skippedNames.add(name);
        } else if (RegExp(r'\.py(\?|;|#|$)', caseSensitive: false).hasMatch(api)) {
          pyCount++;
          if (skippedNames.length < 12) skippedNames.add(name);
        } else if (skippedNames.length < 12) {
          skippedNames.add(name);
        }
      }
      sites.add(
        TvBoxSite(
          key: key,
          name: name,
          type: type,
          api: resolvedApi,
          ext: resolveTvBoxRef(finalUrl, _rawText(site['ext'])),
          jar: type == TvBoxSiteType.spider
              ? firstNonEmpty([
                  _resolveSpiderRef(finalUrl, flexStr(site['jar'])),
                  _resolveSpiderRef(finalUrl, flexStr(root['spider'])),
                ])
              : '',
          playUrl: resolveTvBoxRef(finalUrl, flexStr(site['playUrl'])),
          searchable: _flexIntOr(site['searchable'], 1),
          quickSearch: _flexIntOr(site['quickSearch'], 1),
          filterable: _flexIntOr(site['filterable'], 1),
          changeable: _flexIntOr(site['changeable'], 1),
          hide: _flexIntOr(site['hide'], 0),
          categories: cleanStrings(site['categories']),
          headers: _siteHeaders(site),
          timeout: _flexIntOr(site['timeout'], 0),
        ),
      );
    }

    final parses = <TvBoxParseRule>[];
    for (final raw in flexList(root['parses'])) {
      final parse = flexMap(raw);
      if (parse == null) continue;
      final url = flexStr(parse['url']);
      if (url.isEmpty) continue;
      final ext = flexMap(parse['ext']);
      parses.add(
        TvBoxParseRule(
          name: flexStr(parse['name']),
          type: _flexIntOr(parse['type'], 0),
          url: url,
          flags: cleanStrings(ext?['flag']),
          headers: parseTvBoxHeaderValue(ext?['header']),
        ),
      );
    }

    final jarRunnable = jarSpiderSupported ? jarCount : 0;
    final jsRunnable = jsSpiderSupported ? jsCount : 0;
    final pyRunnable = pySpiderSupported ? pyCount : 0;
    var supported = sites.where((s) => s.type.supported).length + jarRunnable + jsRunnable + pyRunnable;
    var builtinCount = 0;
    if (supported == 0) {
      sites.addAll(builtinSites);
      builtinCount = builtinSites.length;
      supported = builtinCount;
    }
    final unsupportedKinds = [
      if (jsCount > 0 && !jsSpiderSupported) 'JS 脚本 $jsCount 个（此平台不支持）',
      if (pyCount > 0 && !pySpiderSupported) 'PY 脚本 $pyCount 个（此平台不支持）',
      if (jarCount > 0 && !jarSpiderSupported) 'JAR 爬虫 $jarCount 个（此平台不支持）',
      if (otherCount > 0) '未知类型 $otherCount 个',
    ];
    return TvBoxLoadedConfig(
      sourceUrl: finalUrl,
      sites: sites,
      lives: _parseLives(flexList(root['lives']), finalUrl, allowLocal: allowLocal, defaultHeaders: defaultLiveHeaders),
      parses: parses,
      flags: cleanStrings(root['flags']),
      headers: parseTvBoxRootHeaders(root['headers']),
      hosts: parseTvBoxHosts(root['hosts']),
      proxy: parseTvBoxProxyRules(root['proxy']),
      doh: parseTvBoxDohRules(root['doh']),
      logo: resolveTvBoxRef(finalUrl, flexStr(root['logo'])),
      notice: flexStr(root['notice']),
      wallpaper: resolveTvBoxRef(finalUrl, flexStr(root['wallpaper'])),
      diag: TvBoxLoadDiagnostics(
        totalSites: rawSites.length,
        supportedSites: supported,
        type3Sites: type3Count,
        jarSites: jarCount,
        jsSites: jsCount,
        pySites: pyCount,
        otherSites: otherCount,
        hiddenSites: hiddenCount,
        builtinSites: builtinCount,
        skippedNames: skippedNames,
        hint: [
          '共 ${rawSites.length} 个站点，本机支持 $supported 个'
              '${jarRunnable > 0 || jsRunnable > 0 || pyRunnable > 0 ? '（含 JAR 爬虫 $jarRunnable 个、JS 脚本 $jsRunnable 个、PY 脚本 $pyRunnable 个）' : ''}。',
          if (unsupportedKinds.isNotEmpty) '暂不支持：${unsupportedKinds.join('、')}。',
          if (builtinCount > 0) '已自动补上 $builtinCount 个内置 CMS 站点，可直接浏览。',
        ].join(),
      ),
    );
  }

  Object? _decodeJson(String text, String errorMessage) {
    try {
      return jsonDecode(text);
    } on FormatException catch (e) {
      throw TvBoxException(TvBoxErrorKind.invalidConfig, '$errorMessage（${e.message}）');
    }
  }

  Map<String, Object?> _inferSiteType(Object? raw) {
    final site = flexMap(raw);
    if (site == null) return const {};
    if (site['type'] != null) return site;
    return {...site, 'type': _inferType(flexStr(site['api'])).value};
  }

  TvBoxSiteType _inferType(String api) {
    final lower = api.toLowerCase();
    if (lower.contains('/t4/')) return TvBoxSiteType.t4;
    if (lower.contains('/xml')) return TvBoxSiteType.cmsXml;
    return TvBoxSiteType.cmsJson;
  }

  List<Object?> _parseSiteLines(String text) {
    final sites = <Object?>[];
    final seen = <String>{};
    for (final rawLine in text.split('\n')) {
      final line = rawLine.trim().replaceAll('｜', '|');
      if (line.isEmpty || line.startsWith('#') || line.startsWith('//')) continue;
      var name = '';
      var api = '';
      final pipe = line.indexOf('|');
      if (pipe >= 0) {
        name = line.substring(0, pipe);
        api = line.substring(pipe + 1);
      } else {
        final comma = line.indexOf(',');
        if (comma < 0) continue;
        name = line.substring(0, comma);
        api = line.substring(comma + 1);
        if (!isTvBoxHttpUrl(api.trim())) continue;
      }
      api = api.split('|').first.trim();
      if (!isTvBoxHttpUrl(api) || !seen.add(api)) continue;
      sites.add({
        'name': firstNonEmpty([name, _subscriptionName(api)]),
        'api': api,
        'type': _inferType(api).value,
      });
    }
    return sites;
  }

  String _subscriptionName(String url) {
    final uri = Uri.tryParse(url);
    if (uri != null && uri.host.isNotEmpty) return uri.host;
    return firstNonEmpty([_pathBase(url), url]);
  }

  String _bareSiteName(TvBoxSiteType type, String url) {
    final uri = Uri.tryParse(url);
    if (uri != null && uri.host.isNotEmpty) return '${type.label} · ${uri.host}';
    return type.label;
  }

  String _pathBase(String value) {
    var path = value;
    if (isTvBoxHttpUrl(value)) path = Uri.tryParse(value)?.path ?? value;
    final base = path.split('/').last;
    return base == '.' ? '' : base;
  }

  Map<String, String> _siteHeaders(Map<String, Object?> site) {
    final primary = parseTvBoxHeaderValue(site['header']);
    return primary.isNotEmpty ? primary : parseTvBoxHeaderValue(site['headers']);
  }

  String _rawText(Object? value) {
    if (value == null) return '';
    if (value is String) return value.trim();
    return jsonEncode(value);
  }

  String _resolveSpiderApi(String base, String api) {
    if (api.isEmpty || api.contains('://')) return api;
    if (api.startsWith('./') ||
        api.startsWith('../') ||
        api.startsWith('/') ||
        RegExp(r'\.(js|py|php)(\?|;|#|$)', caseSensitive: false).hasMatch(api)) {
      return _resolveSpiderPath(base, api);
    }
    return api;
  }

  String _resolveSpiderRef(String base, String raw) {
    final value = raw.trim();
    if (value.isEmpty) return '';
    final semi = value.indexOf(';');
    final ref = semi >= 0 ? value.substring(0, semi) : value;
    final suffix = semi >= 0 ? value.substring(semi) : '';
    if (ref.contains('://')) return value;
    return _resolveSpiderPath(base, ref) + suffix;
  }

  String _resolveSpiderPath(String base, String ref) {
    if (base.isEmpty || ref.startsWith('./') || ref.startsWith('../')) {
      return resolveTvBoxRef(base, ref);
    }
    if (isTvBoxHttpUrl(base)) {
      final baseUri = Uri.tryParse(base);
      if (baseUri == null) return ref;
      return baseUri.resolve(ref).toString();
    }
    if (ref.startsWith('/')) return ref;
    final dir = base.contains('/') ? base.substring(0, base.lastIndexOf('/')) : '.';
    return '$dir/$ref';
  }

  List<TvBoxLiveSource> _parseLives(
    List<Object?> items,
    String base, {
    required bool allowLocal,
    required Map<String, String> defaultHeaders,
  }) {
    final out = <TvBoxLiveSource>[];
    final inline = <TvBoxLiveChannel>[];
    for (final raw in items) {
      final live = flexMap(raw);
      if (live == null) continue;
      var entryHeaders = mergeTvBoxHeaders(
        parseTvBoxHeaderValue(live['headers']),
        parseTvBoxHeaderValue(live['header']),
      );
      final explicit = <String, String>{
        if (firstNonEmpty([flexStr(live['ua']), flexStr(live['userAgent'])]).isNotEmpty)
          'User-Agent': firstNonEmpty([flexStr(live['ua']), flexStr(live['userAgent'])]),
        if (flexStr(live['referer']).isNotEmpty) 'Referer': flexStr(live['referer']),
        if (flexStr(live['origin']).isNotEmpty) 'Origin': flexStr(live['origin']),
      };
      entryHeaders = mergeTvBoxHeaders(entryHeaders, explicit);
      final headers = mergeTvBoxHeaders(defaultHeaders, entryHeaders);
      final url = firstNonEmpty([flexStr(live['url']), flexStr(live['api'])]);
      if (url.isNotEmpty) {
        final resolved = unwrapTvBoxLocalProxyUrl(resolveTvBoxRef(base, url));
        if (isTvBoxUncPath(url) || isTvBoxUncPath(resolved) || (!allowLocal && !isTvBoxHttpUrl(resolved))) {
          continue;
        }
        out.add(
          TvBoxLiveSource(
            name: firstNonEmpty([flexStr(live['name']), flexStr(live['group']), '直播']),
            url: resolved,
            type: _flexIntOr(live['type'], 0),
            epg: flexStr(live['epg']),
            headers: headers,
            remote: !allowLocal,
          ),
        );
        continue;
      }
      // Legacy inline channels, possibly proxy-wrapped playlist links.
      final group = firstNonEmpty([flexStr(live['group']), flexStr(live['name']), '直播']);
      for (final rawChannel in flexList(live['channels'])) {
        final channel = flexMap(rawChannel);
        if (channel == null) continue;
        final direct = <String>[];
        var channelHeaders = Map<String, String>.of(headers);
        for (final rawUrl in flexList(channel['urls'])) {
          final channelUrl = flexStr(rawUrl);
          final target = _legacyLiveProxyTarget(channelUrl);
          if (target.isNotEmpty) {
            final resolved = unwrapTvBoxLocalProxyUrl(resolveTvBoxRef(base, target));
            if (isTvBoxUncPath(target) || isTvBoxUncPath(resolved) || (!allowLocal && !isTvBoxHttpUrl(resolved))) {
              continue;
            }
            out.add(
              TvBoxLiveSource(
                name: firstNonEmpty([flexStr(channel['name']), group]),
                url: resolved,
                headers: headers,
                remote: !allowLocal,
              ),
            );
          } else if (channelUrl.isNotEmpty) {
            final split = splitTvBoxPipeHeaders(channelUrl);
            if (split.url.isNotEmpty && allowTvBoxLiveChannelUrl(split.url, allowLocal: allowLocal)) {
              direct.add(safeTvBoxMediaUrl(split.url));
              channelHeaders = mergeTvBoxHeaders(channelHeaders, split.headers);
            }
          }
        }
        if (direct.isNotEmpty) {
          inline.add(
            TvBoxLiveChannel(name: flexStr(channel['name']), urls: direct, group: group, headers: channelHeaders),
          );
        }
      }
    }
    if (inline.isNotEmpty) {
      out.add(TvBoxLiveSource(name: '内置直播', headers: defaultHeaders, channels: inline));
    }
    return out;
  }

  String _legacyLiveProxyTarget(String url) {
    if (!url.startsWith('proxy://')) return '';
    final extIndex = url.indexOf('ext=');
    if (extIndex < 0) return '';
    var ext = url.substring(extIndex + 4);
    final amp = ext.indexOf('&');
    if (amp >= 0) ext = ext.substring(0, amp);
    if (!RegExp('%(?![0-9a-fA-F]{2})').hasMatch(ext)) {
      try {
        ext = Uri.decodeQueryComponent(ext);
      } on FormatException {
        // Keep raw.
      }
    }
    final decoded = decodeBase64Loose(ext);
    if (decoded != null) {
      final text = utf8.decode(decoded, allowMalformed: true);
      if (text.contains('://')) return text.trim();
    }
    return ext.contains('://') ? ext : '';
  }

  // -------------------------------------------------------------- sites

  /// Categories, filters and recommended items for [site].
  Future<TvBoxHomeResult> home(TvBoxSite site) async {
    if (_isNoticeSite(site)) {
      throw TvBoxException(TvBoxErrorKind.invalidResponse, _invalidDataMessage(site, ''));
    }
    _SiteResult result;
    switch (site.type) {
      case TvBoxSiteType.t4:
        result = await _t4Result(site, {'filter': 'true'});
      case TvBoxSiteType.cmsJson || TvBoxSiteType.cmsXml:
        var cms = _parseResult(site, await _siteGet(site, const {}));
        cms = _withItems(cms, await _fetchPic(site, cms.items));
        result = cms;
      case TvBoxSiteType.spider:
        result = await _spiderResult(site, 'home', const {});
        if (result.items.isEmpty && _spiderHost != null && (site.isJarSpider || site.isJsSpider || site.isPySpider)) {
          final video = await _spiderResult(site, 'homeVideo', const {});
          result = _withItems(result, video.items);
        }
      case TvBoxSiteType.other:
        throw _unsupported(site);
    }
    var categories = result.classes;
    if (site.categories.isNotEmpty) {
      final byName = {for (final category in categories) category.name: category};
      categories = [
        for (final name in site.categories)
          if (byName[name] case final TvBoxCategory category) category,
      ];
    }
    result = _withItems(result, await _enrichPosters(result.items));
    return TvBoxHomeResult(
      categories: [
        for (final category in categories)
          TvBoxCategory(id: category.id, name: category.name, filters: result.filters[category.id] ?? const []),
      ],
      items: result.items,
    );
  }

  /// One page of a category, with optional [filters].
  Future<TvBoxPageResult> category(
    TvBoxSite site,
    String tid, {
    int page = 1,
    Map<String, String> filters = const {},
  }) async {
    final pageNum = page < 1 ? 1 : page;
    final _SiteResult result;
    switch (site.type) {
      case TvBoxSiteType.t4:
        result = await _t4Result(site, {
          't': tid,
          'pg': '$pageNum',
          'ac': 'detail',
          if (filters.isNotEmpty) 'ext': base64Url.encode(utf8.encode(jsonEncode(filters))).replaceAll('=', ''),
        });
      case TvBoxSiteType.cmsJson || TvBoxSiteType.cmsXml:
        result = await _cmsResult(site, {
          't': tid,
          'pg': '$pageNum',
          'ac': _cmsListAction(site),
          for (final entry in filters.entries)
            if (entry.value.isNotEmpty) entry.key: entry.value,
        });
      case TvBoxSiteType.spider:
        result = await _spiderResult(site, 'category', {
          'tid': tid,
          'pg': '$pageNum',
          if (filters.isNotEmpty) 'ext': jsonEncode(filters),
        });
      case TvBoxSiteType.other:
        throw _unsupported(site);
    }
    return _withItems(result, await _enrichPosters(result.items)).page(pageNum);
  }

  /// Time a single detail request may take before the chain moves on.
  static const _detailOnceTimeout = Duration(seconds: 10);

  /// Whole network budget of [detail] (single lookup, same-site search and
  /// cross-site search); poster enrichment is capped separately after it.
  static const _detailNetworkBudget = Duration(seconds: 22);

  /// Same-site search-then-detail fallback: whole step and each detail.
  static const _detailSearchTotalTimeout = Duration(seconds: 10);
  static const _detailSearchItemTimeout = Duration(seconds: 6);

  /// Cross-site search-then-detail fallback: whole step, search, each detail.
  static const _detailCrossTotalTimeout = Duration(seconds: 12);
  static const _detailCrossSearchTimeout = Duration(seconds: 8);
  static const _detailCrossItemTimeout = Duration(seconds: 6);

  /// Poster fill waited for while opening a detail page: show the page
  /// with the original cover rather than block the episodes behind it.
  static const _detailEnrichTimeout = Duration(seconds: 3);

  /// [cap] bounded by the time left before [deadline]; zero when spent.
  Duration _leftBefore(DateTime deadline, Duration cap) {
    final left = deadline.difference(DateTime.now());
    if (left <= Duration.zero) return Duration.zero;
    return left < cap ? left : cap;
  }

  /// Full detail with playback routes for [vodId] (passed through
  /// verbatim: spider ids are opaque, often bare numeric subject
  /// ids). 榜单/豆瓣类站点 (csp_Douban and friends) list Douban
  /// subject ids and their detail returns empty or metadata with no
  /// episodes by design; FongMi-class shells answer a click there
  /// with a cross-site quick search. Same here: spider detail that
  /// is empty/routeless is retried, then same-site search by
  /// [title], then cross-site search over [fallbackSites], until a
  /// detail with episodes turns up. Metadata-only detail is kept
  /// as the last resort instead of an error page. Every step is
  /// time-bounded so a dead site ends in an answer or a retryable
  /// error instead of an endless spinner.
  Future<TvBoxVodDetail> detail(
    TvBoxSite site,
    String vodId, {
    String title = '',
    List<TvBoxSite> fallbackSites = const [],
  }) async {
    final trimmedTitle = title.trim();
    final isSpider = site.type == TvBoxSiteType.spider;
    final networkDeadline = DateTime.now().add(_detailNetworkBudget);
    var result = _SiteResult();
    try {
      final firstLimit = _leftBefore(networkDeadline, _detailOnceTimeout);
      if (firstLimit <= Duration.zero) throw TimeoutException('detail', _detailOnceTimeout);
      var once = await _detailOnce(site, vodId).timeout(firstLimit);
      // A spider detail answered empty (榜单/豆瓣 ids): retry once. Errors and
      // timeouts skip the retry so a dead site does not cost double time.
      if (once.items.isEmpty && isSpider) {
        final retryLimit = _leftBefore(networkDeadline, _detailOnceTimeout);
        if (retryLimit > Duration.zero) {
          once = await _detailOnce(site, vodId).timeout(retryLimit);
        }
      }
      result = once;
    } on TimeoutException {
      if (!isSpider || trimmedTitle.isEmpty) {
        throw const TvBoxException(TvBoxErrorKind.http, '获取影片详情超时，请检查网络后重试');
      }
    } on Object {
      if (!isSpider || trimmedTitle.isEmpty) rethrow;
    }
    TvBoxSite? sourceSite;
    if (!_hasEpisodes(result) && trimmedTitle.isNotEmpty) {
      if (isSpider) {
        final found = await _detailBySearch(site, trimmedTitle, vodId, deadline: networkDeadline);
        if (found != null && _hasEpisodes(found)) result = found;
      }
      if (!_hasEpisodes(result) && fallbackSites.isNotEmpty) {
        final cross = await _detailCrossSite(site, trimmedTitle, fallbackSites, deadline: networkDeadline);
        if (cross != null) {
          result = cross.result;
          sourceSite = cross.site;
        }
      }
    }
    if (result.items.isEmpty) {
      throw TvBoxException(
        TvBoxErrorKind.invalidResponse,
        '「${site.name}」没有返回这部片的详情，换个站点试试',
      );
    }
    var vod = result.items.first;
    if (vod.id.isEmpty) {
      vod = TvBoxVod(
        siteKey: vod.siteKey,
        siteName: vod.siteName,
        id: vodId,
        title: vod.title,
        coverUrl: vod.coverUrl,
        coverHeaders: vod.coverHeaders,
        remarks: vod.remarks,
        typeName: vod.typeName,
        year: vod.year,
        area: vod.area,
        lang: vod.lang,
        score: vod.score,
        actor: vod.actor,
        director: vod.director,
        content: vod.content,
        action: vod.action,
        folder: vod.folder,
      );
    }
    final enriched = await _enrichPosters(
      [vod],
      deadline: DateTime.now().add(_detailEnrichTimeout),
    ).timeout(_detailEnrichTimeout, onTimeout: () => <TvBoxVod>[vod]);
    if (enriched.isNotEmpty) vod = enriched.first;
    var routes = result.routes.isEmpty ? const <TvBoxPlayRoute>[] : result.routes.first;
    final cloudDrive = _cloudDrive;
    if (cloudDrive != null && routes.isNotEmpty) {
      routes = await _expandCloudRoutes(cloudDrive, routes);
    }
    return TvBoxVodDetail(vod: vod, routes: routes, sourceSite: sourceSite);
  }

  /// Replaces cloud drive share links in the episode list with the video
  /// files listed inside those shares (6.2.1+6039).
  Future<List<TvBoxPlayRoute>> _expandCloudRoutes(
    TvBoxCloudDriveResolver cloudDrive,
    List<TvBoxPlayRoute> routes,
  ) async {
    final expanded = <TvBoxPlayRoute>[];
    for (final route in routes) {
      final episodes = <TvBoxEpisode>[];
      final seenShares = <String>{};
      for (final episode in route.episodes) {
        final share = detectCloudShare(episode.url);
        if (share == null) {
          episodes.add(TvBoxEpisode(name: episode.name, url: episode.url, index: episodes.length));
          continue;
        }
        final shareKey = '${share.provider.name}|${share.shareId}|${share.passcode}';
        if (!seenShares.add(shareKey)) continue;
        final files = await cloudDrive.listEpisodes(share);
        if (files.isEmpty) {
          episodes.add(TvBoxEpisode(name: episode.name, url: episode.url, index: episodes.length));
          continue;
        }
        final multipleEpisodes = route.episodes.length > 1;
        for (final file in files) {
          episodes.add(
            TvBoxEpisode(
              name: multipleEpisodes && files.length > 1 ? '${episode.name} · ${file.name}' : file.name,
              url: encodeTvBoxCloudEpisodeUrl(share, file),
              index: episodes.length,
            ),
          );
        }
      }
      if (episodes.isNotEmpty) expanded.add(TvBoxPlayRoute(flag: route.flag, episodes: episodes));
    }
    return expanded.isEmpty ? routes : expanded;
  }

  bool _hasEpisodes(_SiteResult result) =>
      result.items.isNotEmpty && result.routes.any((routes) => routes.any((route) => route.episodes.isNotEmpty));

  Future<_SiteResult> _detailOnce(TvBoxSite site, String vodId) async {
    switch (site.type) {
      case TvBoxSiteType.t4:
        return _t4Result(site, {'ac': 'detail', 'ids': vodId});
      case TvBoxSiteType.cmsJson || TvBoxSiteType.cmsXml:
        return _cmsResult(site, {'ac': _cmsListAction(site), 'ids': vodId});
      case TvBoxSiteType.spider:
        return _spiderResult(site, 'detail', {'ids': vodId});
      case TvBoxSiteType.other:
        throw _unsupported(site);
    }
  }

  /// Search-then-detail fallback for spider sites whose detail
  /// rejects the listed id (榜单/豆瓣类站点常见): search by title
  /// and detail the candidates, exact-title hits first. A hit with
  /// the same id is not filtered out up front — the earlier filter
  /// dropped the only hit on sites whose search returns the listed
  /// id — it is just tried after different-id hits.
  Future<_SiteResult?> _detailBySearch(
    TvBoxSite site,
    String title,
    String vodId, {
    DateTime? deadline,
  }) async {
    final capEnd = DateTime.now().add(_detailSearchTotalTimeout);
    final totalDeadline = deadline == null || deadline.isAfter(capEnd) ? capEnd : deadline;
    try {
      final searchLimit = _leftBefore(totalDeadline, _detailSearchTotalTimeout);
      if (searchLimit <= Duration.zero) return null;
      final page = await search(site, title, enrichPosters: false).timeout(searchLimit);
      final candidates = _rankHits(page.items, title, vodId);
      for (final pick in candidates.take(3)) {
        final limit = _leftBefore(totalDeadline, _detailSearchItemTimeout);
        if (limit <= Duration.zero) break;
        try {
          final result = await _detailOnce(site, pick.id).timeout(limit);
          if (_hasEpisodes(result)) return result;
        } on Object {
          continue;
        }
      }
      return null;
    } on Object {
      return null;
    }
  }

  /// Cross-site quick search for 榜单/豆瓣站 clicks: search the
  /// config's other searchable sites by title (CMS/T4 first, they
  /// answer fastest; capped so 100+ site configs stay usable) and
  /// detail exact-title hits until one carries episodes.
  Future<({TvBoxSite site, _SiteResult result})?> _detailCrossSite(
    TvBoxSite from,
    String title,
    List<TvBoxSite> sites, {
    DateTime? deadline,
  }) async {
    final candidates = [
      for (final site in sites)
        if (site.key != from.key && site.canSearch && site.quickSearch != 0 && !_isNoticeSite(site)) site,
    ]..sort((a, b) => _siteRank(a).compareTo(_siteRank(b)));
    if (candidates.isEmpty) return null;
    final capEnd = DateTime.now().add(_detailCrossTotalTimeout);
    final totalDeadline = deadline == null || deadline.isAfter(capEnd) ? capEnd : deadline;
    final capped = candidates.take(30).toList();
    final byKey = {for (final site in capped) site.key: site};
    final searchLimit = _leftBefore(totalDeadline, _detailCrossSearchTimeout);
    if (searchLimit <= Duration.zero) return null;
    List<TvBoxSearchHit> hits;
    try {
      hits = await searchSites(capped, title, timeout: searchLimit).timeout(searchLimit);
    } on Object {
      return null;
    }
    final ranked = <({TvBoxSite site, TvBoxVod vod, int rank})>[];
    for (final hit in hits) {
      final site = byKey[hit.siteKey];
      if (site == null) continue;
      for (final vod in hit.items) {
        if (vod.id.isEmpty || vod.folder || vod.action.isNotEmpty) continue;
        final rank = vod.title.trim() == title
            ? 0
            : vod.title.contains(title) || title.contains(vod.title.trim())
            ? 1
            : 2;
        if (rank < 2) ranked.add((site: site, vod: vod, rank: rank));
      }
    }
    ranked.sort((a, b) => a.rank.compareTo(b.rank));
    for (final entry in ranked.take(4)) {
      final limit = _leftBefore(totalDeadline, _detailCrossItemTimeout);
      if (limit <= Duration.zero) break;
      try {
        final result = await _detailOnce(entry.site, entry.vod.id).timeout(limit);
        if (_hasEpisodes(result)) return (site: entry.site, result: result);
      } on Object {
        continue;
      }
    }
    return null;
  }

  int _siteRank(TvBoxSite site) => switch (site.type) {
    TvBoxSiteType.cmsJson || TvBoxSiteType.cmsXml => 0,
    TvBoxSiteType.t4 => 1,
    TvBoxSiteType.spider => 2,
    TvBoxSiteType.other => 3,
  };

  /// Exact-title hits first, then different-id, then the rest;
  /// folder/action entries never detail into episodes.
  List<TvBoxVod> _rankHits(List<TvBoxVod> items, String title, String vodId) {
    final usable = [
      for (final item in items)
        if (item.id.isNotEmpty && !item.folder && item.action.isEmpty) item,
    ];
    int rank(TvBoxVod item) =>
        (item.title.trim() == title ? 0 : 2) + (item.id == vodId ? 1 : 0);
    return usable..sort((a, b) => rank(a).compareTo(rank(b)));
  }

  /// Keyword search on one site, paged from 1.
  Future<TvBoxPageResult> search(TvBoxSite site, String keyword, {int page = 1, bool enrichPosters = true}) async {
    final pageNum = page < 1 ? 1 : page;
    switch (site.type) {
      case TvBoxSiteType.t4:
        final result = await _t4Result(site, {'wd': keyword, 'quick': 'false', if (pageNum > 1) 'pg': '$pageNum'});
        return result.page(pageNum);
      case TvBoxSiteType.cmsJson || TvBoxSiteType.cmsXml:
        Object? firstError;
        StackTrace? firstStack;
        try {
          final result = await _cmsResult(site, {'ac': _cmsListAction(site), 'wd': keyword, 'pg': '$pageNum'});
          if (result.items.isNotEmpty) {
            if (!enrichPosters) return result.page(pageNum);
            return _withItems(result, await _enrichPosters(result.items)).page(pageNum);
          }
        } on Object catch (error, stack) {
          firstError = error;
          firstStack = stack;
        }
        try {
          final data = await _siteGet(site, {'wd': keyword, if (pageNum > 1) 'pg': '$pageNum'});
          var result = _parseResult(site, data);
          result = _withItems(result, await _fetchPic(site, result.items));
          if (!enrichPosters) return result.page(pageNum);
          return _withItems(result, await _enrichPosters(result.items)).page(pageNum);
        } on Object {
          if (firstError != null) Error.throwWithStackTrace(firstError, firstStack!);
          rethrow;
        }
      case TvBoxSiteType.spider:
        final result = await _spiderResult(site, 'search', {'wd': keyword, 'pg': '$pageNum'});
        if (!enrichPosters) return result.page(pageNum);
        return _withItems(result, await _enrichPosters(result.items)).page(pageNum);
      case TvBoxSiteType.other:
        throw _unsupported(site);
    }
  }

  /// Searches [sites] concurrently (at most 6 at a time), calling
  /// [onHit] as each finishes. Hits follow site order; sites that
  /// cannot search are left out.
  Future<List<TvBoxSearchHit>> searchSites(
    List<TvBoxSite> sites,
    String keyword, {
    void Function(TvBoxSearchHit hit)? onHit,
    Duration? timeout,
  }) async {
    final searchable = [
      for (final site in sites)
        if (site.canSearch && (site.type.supported || jarSpiderSupported)) site,
    ];
    final hits = List<TvBoxSearchHit?>.filled(searchable.length, null);
    var next = 0;
    Future<void> worker() async {
      while (next < searchable.length) {
        final index = next++;
        final site = searchable[index];
        final limit = timeout ?? (site.timeout > 0 ? Duration(seconds: site.timeout) : const Duration(seconds: 8));
        TvBoxSearchHit hit;
        try {
          final result = await search(site, keyword, enrichPosters: false).timeout(limit);
          hit = TvBoxSearchHit(siteKey: site.key, siteName: site.name, items: result.items);
        } on Object catch (error) {
          hit = TvBoxSearchHit(siteKey: site.key, siteName: site.name, error: '$error');
        }
        hits[index] = hit;
        onHit?.call(hit);
      }
    }

    await Future.wait([for (var i = 0; i < 6 && i < searchable.length; i++) worker()]);
    return [for (final hit in hits) hit!];
  }

  /// Resolves one episode to a playable stream. CMS episodes play
  /// directly when they look like media; otherwise the site's `json:`
  /// playUrl or the first matching type-1 parse rule is tried.
  Future<TvBoxPlayResult> play(TvBoxSite site, String flag, String episodeUrl) async {
    final cloudDrive = _cloudDrive;
    if (cloudDrive != null) {
      final cloudEpisode = parseTvBoxCloudEpisodeUrl(episodeUrl);
      if (cloudEpisode != null) {
        return cloudDrive.playEpisode(cloudEpisode.share, cloudEpisode.episode);
      }
      final directShare = detectCloudShare(episodeUrl);
      if (directShare != null) return cloudDrive.playShare(directShare);
    }
    var result = switch (site.type) {
      TvBoxSiteType.t4 => _parsePlay(site, await _t4Call(site, {'play': episodeUrl, 'flag': flag})),
      TvBoxSiteType.cmsJson || TvBoxSiteType.cmsXml => TvBoxPlayResult(
        url: episodeUrl,
        headers: site.headers,
        playUrl: site.playUrl,
        parse: !(isTvBoxDirectMediaUrl(episodeUrl) && site.playUrl.isEmpty),
      ),
      TvBoxSiteType.spider => await _spiderPlay(site, flag, episodeUrl),
      TvBoxSiteType.other => throw _unsupported(site),
    };
    if (cloudDrive != null && result.url.trim().isNotEmpty) {
      final resultShare = detectCloudShare(result.url);
      if (resultShare != null) return cloudDrive.playShare(resultShare);
    }
    if (result.parse && result.url.isNotEmpty) {
      result = await _jsonParse(flag, result);
    }
    if (_webSniffer != null &&
        result.parse &&
        result.url.isNotEmpty &&
        !isTvBoxDirectMediaUrl(result.url)) {
      result = await _webSniff(site, flag, result);
    }
    if (result.url.isEmpty) {
      final siteLabel = firstNonEmpty([site.name, site.key, '未知站点']);
      final flagPart = flag.trim().isEmpty ? '' : '，线路「${flag.trim()}」';
      final detail = result.message.isEmpty
          ? '没有拿到可播放的地址'
          : '没有拿到可播放的地址：${result.message}';
      throw TvBoxException(
        TvBoxErrorKind.noPlayableUrl,
        '$detail（站点「$siteLabel」$flagPart）',
      );
    }
    if (result.streams.isNotEmpty) {
      final kept = <TvBoxPlayStream>[];
      var headers = result.headers;
      for (final stream in result.streams) {
        final resolved = _resolveStreamUrl(stream.url);
        if (resolved.headers.isNotEmpty && kept.isEmpty) {
          headers = mergeTvBoxHeaders(headers, resolved.headers);
        }
        kept.add(TvBoxPlayStream(label: stream.label, url: resolved.url));
      }
      result = _copyPlay(result, url: kept.first.url, streams: kept, headers: headers);
    } else {
      final resolved = _resolveStreamUrl(result.url);
      result = _copyPlay(result, url: resolved.url, headers: mergeTvBoxHeaders(result.headers, resolved.headers));
    }
    final finalHost = Uri.tryParse(result.url)?.host ?? '';
    if (_rootHeaders.isNotEmpty && finalHost.isNotEmpty) {
      result = _copyPlay(result, headers: _withConfigHeaders(finalHost, result.headers));
    }
    return result;
  }

  Future<TvBoxPlayResult> _spiderPlay(TvBoxSite site, String flag, String episodeUrl) async {
    final host = _spiderHost;
    if (host == null || !(site.isJarSpider || site.isJsSpider || site.isPySpider)) throw _unsupported(site);
    return _parsePlay(site, await host(site, 'play', {
      'flag': flag,
      'id': episodeUrl,
      'vipFlags': _flags,
    }));
  }

  TvBoxPlayResult _copyPlay(
    TvBoxPlayResult result, {
    String? url,
    List<TvBoxPlayStream>? streams,
    Map<String, String>? headers,
    bool? parse,
    bool? jx,
    String? message,
  }) => TvBoxPlayResult(
    url: url ?? result.url,
    streams: streams ?? result.streams,
    headers: headers ?? result.headers,
    parse: parse ?? result.parse,
    jx: jx ?? result.jx,
    playUrl: result.playUrl,
    format: result.format,
    subs: result.subs,
    danmakuUrl: result.danmakuUrl,
    message: message ?? result.message,
  );

  ({String url, Map<String, String> headers}) _resolveStreamUrl(String rawUrl) {
    final unwrapped = unwrapTvBoxLocalProxyUrl(rawUrl.trim());
    final split = splitTvBoxInlineHeaders(unwrapped);
    return (url: safeTvBoxMediaUrl(split.url), headers: split.headers);
  }

  Future<TvBoxPlayResult> _jsonParse(String flag, TvBoxPlayResult result) async {
    TvBoxParseRule? rule;
    if (result.playUrl.startsWith('json:')) {
      rule = TvBoxParseRule(name: '', type: 1, url: result.playUrl.substring('json:'.length));
    } else {
      for (final parse in _parses) {
        if (parse.type == 1 && (parse.flags.isEmpty || parse.flags.contains(flag))) {
          rule = parse;
          break;
        }
      }
    }
    if (rule == null) return result;
    final String body;
    try {
      final fetched = await _fetch(
        'GET',
        Uri.parse(rule.url + Uri.encodeQueryComponent(result.url)),
        mergeTvBoxHeaders({'User-Agent': tvBoxBrowserUserAgent}, rule.headers),
      );
      body = fetched.body;
    } on Object {
      return result;
    }
    final decoded = _tryDecodeJson(body);
    final payload = flexMap(decoded);
    if (payload == null) return result;
    var url = flexStr(payload['url']);
    var header = payload['header'];
    final data = flexMap(payload['data']);
    if (url.isEmpty && data != null) {
      url = flexStr(data['url']);
      header = data['header'];
    }
    if (!isTvBoxHttpUrl(url)) return result;
    return _copyPlay(
      result,
      url: url,
      streams: const [],
      headers: mergeTvBoxHeaders(result.headers, parseTvBoxHeaderValue(header)),
      parse: false,
      jx: false,
    );
  }

  static const int _webSniffTimeoutMs = 15000;

  /// Android WebView fallback for parse=1 web pages: sniffs the page
  /// itself first, then up to two matching type-0 sniff parse rules.
  /// A hit replaces the URL/headers and clears parse/jx; with no hit
  /// the original result is kept and its message carries diagnostics.
  Future<TvBoxPlayResult> _webSniff(TvBoxSite site, String flag, TvBoxPlayResult result) async {
    final sniffer = _webSniffer;
    if (sniffer == null) return result;
    final sourceUrl = result.url.trim();
    if (sourceUrl.isEmpty) return result;
    final notes = <String>[];
    final baseHeaders = mergeTvBoxHeaders(
      mergeTvBoxHeaders({'User-Agent': tvBoxBrowserUserAgent}, site.headers),
      result.headers,
    );

    Map<String, String> sniffHeaders(String target) {
      final host = Uri.tryParse(target)?.host ?? '';
      return host.isEmpty ? Map<String, String>.of(baseHeaders) : _withConfigHeaders(host, baseHeaders);
    }

    Future<TvBoxSniffResult?> runSniff(String target, Map<String, String> headers) async {
      try {
        final sniffed = await sniffer(target, headers, timeoutMs: _webSniffTimeoutMs);
        if (sniffed == null) {
          notes.add('嗅探器不可用');
          return null;
        }
        if (sniffed.url.trim().isNotEmpty) return sniffed;
        final reason = sniffed.message.trim();
        if (reason.isNotEmpty) notes.add(reason);
        return null;
      } on Object catch (error) {
        notes.add('嗅探异常：$error');
        return null;
      }
    }

    TvBoxPlayResult applyHit(TvBoxSniffResult hit) {
      final hitHeaders = <String, String>{};
      for (final entry in hit.headers.entries) {
        final key = entry.key.trim();
        final value = entry.value.trim();
        if (key.isNotEmpty && value.isNotEmpty) hitHeaders[key] = value;
      }
      return _copyPlay(
        result,
        url: hit.url.trim(),
        streams: const [],
        headers: mergeTvBoxHeaders(result.headers, hitHeaders),
        parse: false,
        jx: false,
      );
    }

    if (isTvBoxHttpUrl(sourceUrl)) {
      final hit = await runSniff(sourceUrl, sniffHeaders(sourceUrl));
      if (hit != null) return applyHit(hit);
    }

    final rules = [
      for (final parse in _parses)
        if (parse.type == 0 &&
            parse.url.trim().isNotEmpty &&
            (parse.flags.isEmpty || parse.flags.contains(flag)))
          parse,
    ];
    for (final rule in rules.take(2)) {
      final ruleUrl = rule.url.trim();
      final target = ruleUrl + Uri.encodeQueryComponent(sourceUrl);
      final hit = await runSniff(target, mergeTvBoxHeaders(sniffHeaders(target), rule.headers));
      if (hit != null) return applyHit(hit);
    }

    final host = Uri.tryParse(sourceUrl)?.host ?? '';
    final snippet = sourceUrl.length > 140 ? '${sourceUrl.substring(0, 140)}…' : sourceUrl;
    final detail = notes.where((note) => note.isNotEmpty).join('；');
    final diagnostic =
        '已尝试 WebView 嗅探未捕获直链（目标 ${host.isEmpty ? snippet : host}：$snippet）'
        '${detail.isEmpty ? '' : '；$detail'}';
    return _copyPlay(
      result,
      message: result.message.trim().isEmpty ? diagnostic : '${result.message.trim()}；$diagnostic',
    );
  }

  TvBoxPlayResult _parsePlay(TvBoxSite site, String data) {
    final decoded = _tryDecodeJson(data.replaceFirst('\ufeff', '').trim());
    final payload = flexMap(decoded);
    if (payload == null) {
      throw TvBoxException(TvBoxErrorKind.invalidResponse, '「${site.name}」播放接口返回的不是有效数据');
    }
    final urlField = _parsePlayUrlField(payload['url']);
    return TvBoxPlayResult(
      url: urlField.url,
      streams: urlField.streams,
      headers: mergeTvBoxHeaders(site.headers, parseTvBoxHeaderValue(payload['header'])),
      parse: _flexIntOr(payload['parse'], 0) == 1,
      jx: _flexIntOr(payload['jx'], 0) == 1,
      playUrl: flexStr(payload['playUrl']),
      format: flexStr(payload['format']),
      subs: [
        for (final raw in flexList(payload['subs']))
          if (flexMap(raw) case final Map<String, Object?> sub)
            if (flexStr(sub['url']).isNotEmpty)
              TvBoxSubtitleTrack(
                url: flexStr(sub['url']),
                name: flexStr(sub['name']),
                lang: flexStr(sub['lang']),
                format: flexStr(sub['format']),
              ),
      ],
      danmakuUrl: _parseDanmaku(payload['danmaku']),
      message: flexStr(payload['msg']),
    );
  }

  ({String url, List<TvBoxPlayStream> streams}) _parsePlayUrlField(Object? raw) {
    if (raw == null) return (url: '', streams: const []);
    if (raw is! List<Object?>) return (url: flexStr(raw), streams: const []);
    final streams = <TvBoxPlayStream>[];
    final strings = <String>[];
    for (final element in raw) {
      final map = flexMap(element);
      if (map != null) {
        if (flexStr(map['url']).isNotEmpty) {
          streams.add(TvBoxPlayStream(label: flexStr(map['name']), url: flexStr(map['url'])));
        }
      } else {
        strings.add(flexStr(element));
      }
    }
    for (var i = 0; i < strings.length; i += 2) {
      if (i + 1 >= strings.length) {
        if (strings[i].isNotEmpty) {
          streams.add(TvBoxPlayStream(label: '线路${streams.length + 1}', url: strings[i]));
        }
        break;
      }
      if (strings[i + 1].isNotEmpty) {
        streams.add(TvBoxPlayStream(label: strings[i], url: strings[i + 1]));
      }
    }
    if (streams.isEmpty) return (url: '', streams: const []);
    return (url: streams.first.url, streams: streams);
  }

  String _parseDanmaku(Object? raw) {
    if (raw is List<Object?>) {
      for (final element in raw) {
        final url = flexStr(flexMap(element)?['url']);
        if (url.isNotEmpty) return url;
      }
      return '';
    }
    return flexStr(raw);
  }

  // ---------------------------------------------------------------- live

  /// Grouped channels of a live source: inline channels, or the M3U/TXT
  /// playlist at its URL.
  Future<List<TvBoxLiveGroup>> loadLive(TvBoxLiveSource source) async {
    var channels = source.channels;
    if (channels.isEmpty) {
      final url = source.url.trim();
      if (url.isEmpty) {
        throw TvBoxException(TvBoxErrorKind.invalidConfig, '直播源「${source.name}」没有地址');
      }
      final allowLocal = !source.remote && !isTvBoxHttpUrl(url);
      final fetched = await _fetchSource(url, source.headers, allowLocal: allowLocal);
      channels = parseTvBoxPlaylist(
        decodeTvBoxConfigText(fetched.body),
        defaults: source.headers,
        allowLocal: allowLocal,
      );
    } else {
      channels = [
        for (final channel in channels)
          if (!source.remote || channel.urls.any((u) => allowTvBoxLiveChannelUrl(u, allowLocal: false)))
            TvBoxLiveChannel(
              name: channel.name,
              urls: source.remote
                  ? [
                      for (final u in channel.urls)
                        if (allowTvBoxLiveChannelUrl(u, allowLocal: false)) u,
                    ]
                  : channel.urls,
              group: channel.group,
              logo: channel.logo,
              headers: mergeTvBoxHeaders(source.headers, channel.headers),
            ),
      ];
    }
    final groups = groupTvBoxChannels(channels);
    if (groups.isEmpty) {
      throw TvBoxException(TvBoxErrorKind.invalidResponse, '直播源「${source.name}」没有频道');
    }
    return groups;
  }

  // ------------------------------------------------------------- results

  TvBoxException _unsupported(TvBoxSite site) => site.type == TvBoxSiteType.spider
      ? TvBoxException(
          TvBoxErrorKind.unsupportedType3,
          site.isJsSpider
              ? 'JS 脚本站点需要安卓端运行，此平台不支持'
              : site.isPySpider
              ? 'PY 脚本站点需要安卓端运行，此平台不支持'
              : 'JAR 爬虫站点需要安卓端运行，此平台不支持',
        )
      : TvBoxException(TvBoxErrorKind.unsupportedSite, '「${site.name}」站点类型 ${site.type.value} 暂不支持');

  Future<_SiteResult> _spiderResult(TvBoxSite site, String action, Map<String, Object?> args) async {
    final host = _spiderHost;
    if (host == null || !(site.isJarSpider || site.isJsSpider || site.isPySpider)) throw _unsupported(site);
    return _parseJsonResult(site, await host(site, action, args));
  }

  String _cmsListAction(TvBoxSite site) => site.type == TvBoxSiteType.cmsXml ? 'videolist' : 'detail';

  _SiteResult _withItems(_SiteResult result, List<TvBoxVod> items) => _SiteResult(
    classes: result.classes,
    filters: result.filters,
    items: items,
    routes: result.routes,
    pageNo: result.pageNo,
    pageCount: result.pageCount,
    total: result.total,
    limit: result.limit,
  );

  Future<_SiteResult> _t4Result(TvBoxSite site, Map<String, String> params) async =>
      _parseJsonResult(site, await _t4Call(site, params));

  Future<_SiteResult> _cmsResult(TvBoxSite site, Map<String, String> params) async =>
      _parseResult(site, await _siteGet(site, params));

  _SiteResult _parseResult(TvBoxSite site, String data) =>
      site.type == TvBoxSiteType.cmsXml ? _parseXmlResult(site, data) : _parseJsonResult(site, data);

  /// Douban poster cache by cleaned title; null hit = looked up, no
  /// match. Failures expire after 2 minutes so a transient block
  /// does not pin placeholders for the whole session.
  final _doubanCache = <String, ({({String pic, String score})? hit, DateTime at})>{};

  /// Cover URL probe results (true = loads). Successes stay cached;
  /// failures expire after 2 minutes so one timeout or network blip is
  /// retried instead of pinning a dead cover for the whole session.
  final _coverProbeCache = <String, ({bool loads, DateTime at})>{};

  /// Recent poster-fill diagnostics, newest last (for the log page).
  final List<String> posterDiagnostics = [];

  void _posterLog(String message) {
    posterDiagnostics.add(message);
    if (posterDiagnostics.length > 80) posterDiagnostics.removeAt(0);
    // Visible in logcat / flutter logs for on-device diagnosis.
    // ignore: avoid_print
    print('[tvbox-poster] $message');
  }

  // Title-cleaning patterns for poster lookup. Noise is only stripped at
  // the end of the title behind a separator or as an explicit
  // quality/language/edition marker, so real title words survive.
  static final _posterBracketRe = RegExp(r'[【\[（(].*?[】\]）)]');
  static const _posterNoiseCore =
      r'(?:4k|8k|2160p|1440p|1080p|1080i|720p|480p|uhd|fhd|hd|bd|tc|ts|cam|web[- ]?dl|webrip|bluray|hdtv|hdr10?|dv|sdr'
      r'|hd版|bd版|4k版|高清版|超清版|中字版|双字版'
      r'|国语|粤语|国语版|粤语版|国粤双语|国粤语|中字|中文字幕|双语|双语中字|中英双字|中英字幕|英文字幕|字幕|双字'
      r'|未删减|未删减版|未删减完整版|抢先版|修复版|珍藏版|导演剪辑版|加长版|完整版|正片|超清|高清|蓝光'
      r'|完结|已完结|全集|全\d+集|更新至\s*(?:第?\s*)?\d+\s*[集期]?|第\s*\d+\s*[集期])';
  static final _posterDelimitedNoiseRe = RegExp(
    r'[\s\-_·/|]+' + _posterNoiseCore + r'\s*$',
    caseSensitive: false,
  );
  // Attached suffixes skip ambiguous short Latin tags (hd/bd/tc/ts/dv/sdr)
  // so English titles such as "Cats" keep their letters.
  static const _posterAttachedNoiseCore =
      r'(?:4k|8k|2160p|1440p|1080p|1080i|720p|480p|uhd|fhd|web[- ]?dl|webrip|bluray|hdtv|hdr10?'
      r'|hd版|bd版|4k版|高清版|超清版|中字版|双字版'
      r'|国语|粤语|国语版|粤语版|国粤双语|国粤语|中字|中文字幕|双语|双语中字|中英双字|中英字幕|英文字幕|字幕|双字'
      r'|未删减|未删减版|未删减完整版|抢先版|修复版|珍藏版|导演剪辑版|加长版|完整版|正片|超清|高清|蓝光'
      r'|完结|已完结|全集|全\d+集|更新至\s*(?:第?\s*)?\d+\s*[集期]?|第\s*\d+\s*[集期])';
  static final _posterAttachedNoiseRe = RegExp(
    r'^(.*?\S)' + _posterAttachedNoiseCore + r'\s*$',
    caseSensitive: false,
  );
  // Short Latin tags like 片名HD stay safe to strip only right after CJK text.
  static final _posterAttachedLatinNoiseRe = RegExp(
    r'^(.*?[\u4e00-\u9fff])(?:hd|bd|tc|ts|cam|dvd|web|hdtv)\s*$',
    caseSensitive: false,
  );
  static final _posterTrailingDelimiterRe = RegExp(r'[\s\-_·/|]+$');
  static final _posterSeasonCnRe = RegExp(r'\s*第\s*[0-9一二三四五六七八九十百零两]+\s*[季部]\s*$');
  static final _posterSeasonEnRe = RegExp(
    r'(?:^|[\s\-_:：·])(?:season\s*\d+|s\d{1,2})\s*$',
    caseSensitive: false,
  );
  static final _posterSeasonAttachedRe = RegExp(r'^(.*[\u4e00-\u9fff])s\d{1,2}\s*$', caseSensitive: false);
  static final _posterSubtitleRe = RegExp(r'^(.+?)\s*(?::|：|\s-\s|—|－)\s*.+$');

  /// Cleans a release title for poster lookup: bracket tags plus common
  /// site/quality/language/episode suffixes, without eating real title words.
  String _cleanPosterTitle(String rawTitle) {
    var title = rawTitle
        .replaceAll(_posterBracketRe, '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (title.isEmpty) return '';
    for (var round = 0; round < 12; round++) {
      final before = title;
      var changed = false;
      final delimited = title.replaceFirst(_posterDelimitedNoiseRe, '').trim();
      if (delimited.isNotEmpty && delimited != title) {
        title = delimited;
        changed = true;
      }
      if (changed) {
        // Re-run only the separator pass next round so an attached marker
        // inside a just-stripped token (中文字幕) is not half-eaten.
        title = title.replaceAll(_posterTrailingDelimiterRe, '').replaceAll(RegExp(r'\s+'), ' ').trim();
        if (title.isEmpty) return before;
        continue;
      }
      final attached = title.replaceFirstMapped(
        _posterAttachedNoiseRe,
        (match) => (match.group(1) ?? title).trim(),
      );
      if (attached.isNotEmpty && attached != title) {
        title = attached;
        changed = true;
      }
      final latin = title.replaceFirstMapped(
        _posterAttachedLatinNoiseRe,
        (match) => (match.group(1) ?? title).trim(),
      );
      if (latin.isNotEmpty && latin != title) {
        title = latin;
        changed = true;
      }
      if (changed) {
        title = title.replaceAll(_posterTrailingDelimiterRe, '').replaceAll(RegExp(r'\s+'), ' ').trim();
      }
      if (title.isEmpty) return before;
      if (title == before) break;
    }
    return title;
  }

  String _stripPosterSeasonSuffix(String title) {
    var value = title.trim();
    if (_posterSeasonCnRe.hasMatch(value)) {
      final next = value.replaceFirst(_posterSeasonCnRe, '').trim();
      if (next.isNotEmpty) value = next;
    }
    if (_posterSeasonEnRe.hasMatch(value)) {
      final next = value.replaceFirst(_posterSeasonEnRe, '').trim();
      if (next.isNotEmpty) value = next;
    }
    final attached = _posterSeasonAttachedRe.firstMatch(value);
    if (attached != null) {
      final next = (attached.group(1) ?? '').trim();
      if (next.isNotEmpty) value = next;
    }
    return value;
  }

  String _posterMainTitle(String title) {
    final value = title.trim();
    final match = _posterSubtitleRe.firstMatch(value);
    if (match == null) return value;
    final head = (match.group(1) ?? '').trim();
    return head.isEmpty ? value : head;
  }

  /// Candidate title ladder for poster lookup: the cleaned title, then up
  /// to two shorter fallbacks (season suffix dropped, main title before a
  /// subtitle separator). The existing cache keeps these cheap.
  List<String> _posterTitleCandidates(String cleaned) {
    final out = <String>[];
    void add(String value) {
      final next = value.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (next.isNotEmpty && !out.contains(next)) out.add(next);
    }

    add(cleaned);
    final withoutSeason = _stripPosterSeasonSuffix(cleaned);
    add(withoutSeason);
    add(_posterMainTitle(cleaned));
    add(_posterMainTitle(withoutSeason));
    return out.take(3).toList();
  }

  /// Valid 4-digit release year (1900–2100) from a vod year field.
  String _validYear(String raw) {
    final match = RegExp(r'(?:19|20)\d{2}').firstMatch(raw.trim());
    if (match == null) return '';
    final year = int.tryParse(match.group(0)!) ?? 0;
    return year >= 1900 && year <= 2100 ? match.group(0)! : '';
  }

  /// Picks the best search hit: an exact title beats everything, and among
  /// equal title matches a matching release year wins; then the first hit.
  Map<String, Object?>? _pickPosterEntry(
    List<Map<String, Object?>> entries, {
    required String title,
    required String year,
    required String Function(Map<String, Object?>) nameOf,
    required String Function(Map<String, Object?>) yearOf,
  }) {
    if (entries.isEmpty) return null;
    final wanted = title.trim().toLowerCase();
    var best = entries.first;
    var bestScore = -1;
    for (final entry in entries) {
      var score = 0;
      final name = nameOf(entry).trim().toLowerCase();
      if (name.isNotEmpty && wanted.isNotEmpty) {
        if (name == wanted) {
          score += 16;
        } else if (name.contains(wanted) || wanted.contains(name)) {
          score += 2;
        }
      }
      if (year.isNotEmpty) {
        final entryYear = _validYear(yearOf(entry));
        if (entryYear.isNotEmpty && entryYear == year) score += 8;
      }
      if (score > bestScore) {
        bestScore = score;
        best = entry;
      }
      if (bestScore >= 24) break;
    }
    return best;
  }

  /// Referer for poster CDNs that reject hotlinking; empty when unknown.
  String _posterRefererFor(String url) {
    final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
    if (host.isEmpty) return '';
    if (host.contains('doubanio.com') || host.contains('douban.com')) return 'https://movie.douban.com/';
    if (host.contains('maoyan.com') || host.contains('meituan.net')) return 'https://m.maoyan.com/';
    if (host.contains('hdslb.com') || host.contains('bilibili.com')) return 'https://www.bilibili.com/';
    if (host.contains('bgm.tv')) return 'https://bgm.tv/';
    return '';
  }

  Map<String, String> _posterCoverHeaders(String url) {
    final referer = _posterRefererFor(url);
    final base = referer.isEmpty ? const <String, String>{} : {'Referer': referer};
    final configHeaders = _configHeadersForUrl(url);
    if (configHeaders.isEmpty) return base;
    return mergeTvBoxHeaders(configHeaders, base);
  }

  /// Fills empty or unloadable covers (and missing scores) by title,
  /// the way FongMi-class shells patch spider lists whose items carry no
  /// (or dead) vod_pic. Cached per title, at most 4 lookups at once
  /// (Douban throttles bursts with 403/418) and 120 items per page
  /// (榜单页一页常有 50+ 条，旧上限 30 把后面的全漏了); failures keep the
  /// placeholder/original cover and the widget level fill retries on
  /// scroll.
  Future<List<TvBoxVod>> _enrichPosters(List<TvBoxVod> items, {DateTime? deadline}) async {
    final candidates = [
      for (var i = 0; i < items.length && i < 120; i++)
        if (items[i].title.trim().isNotEmpty) i,
    ];
    if (candidates.isEmpty) return items;
    final out = [...items];
    var next = 0;
    Future<void> worker() async {
      while (next < candidates.length) {
        if (deadline != null && !DateTime.now().isBefore(deadline)) return;
        final index = candidates[next++];
        final vod = out[index];
        if (vod.coverUrl.isNotEmpty && await _coverLoads(vod)) continue;
        if (deadline != null && !DateTime.now().isBefore(deadline)) return;
        final hit = await _doubanLookup(vod.title, year: vod.year);
        if (hit == null || hit.pic.isEmpty) continue;
        out[index] = TvBoxVod(
          siteKey: vod.siteKey,
          siteName: vod.siteName,
          id: vod.id,
          title: vod.title,
          coverUrl: hit.pic,
          coverHeaders: _posterCoverHeaders(hit.pic),
          remarks: vod.remarks,
          typeName: vod.typeName,
          year: vod.year,
          area: vod.area,
          lang: vod.lang,
          score: vod.score.isNotEmpty ? vod.score : hit.score,
          actor: vod.actor,
          director: vod.director,
          content: vod.content,
          action: vod.action,
          folder: vod.folder,
        );
      }
    }

    await Future.wait([for (var i = 0; i < 4 && i < candidates.length; i++) worker()]);
    return out;
  }

  /// HEAD-probes a cover URL with the headers the image widget will
  /// send; definite failures (4xx/5xx, transport error) trigger the
  /// Douban fill. 405/501 mean the CDN refuses HEAD, not the image.
  Future<bool> _coverLoads(TvBoxVod vod) async {
    final cached = _coverProbeCache[vod.coverUrl];
    if (cached != null &&
        (cached.loads || DateTime.now().difference(cached.at) < const Duration(minutes: 2))) {
      return cached.loads;
    }
    // Douban CDN covers are normalized + referer-pinned at parse
    // time; probing them only burns the enrich budget (HEAD is
    // refused there while GET works).
    if (vod.coverUrl.contains('doubanio.com')) return true;
    var loads = true;
    try {
      final uri = Uri.parse(vod.coverUrl);
      if (!uri.hasScheme) {
        loads = false;
      } else {
        final fetched = await _transport('HEAD', uri, {
          'User-Agent': tvBoxBrowserUserAgent,
          ..._posterCoverHeaders(vod.coverUrl),
          ...vod.coverHeaders,
        }, null).timeout(const Duration(seconds: 3));
        loads = fetched.status < 400 || fetched.status == 405 || fetched.status == 501;
        if (!loads) _posterLog('cover probe ${fetched.status} ${vod.coverUrl}');
      }
    } on Object catch (e) {
      loads = false;
      _posterLog('cover probe failed ${vod.coverUrl}: $e');
    }
    _coverProbeCache[vod.coverUrl] = (loads: loads, at: DateTime.now());
    return loads;
  }

  final _posterInflight = <String, Future<({String pic, String score})?>>{};

  Future<({String pic, String score})?> _doubanLookup(String title, {String year = ''}) async {
    final cleaned = _cleanPosterTitle(title);
    if (cleaned.isEmpty) return null;
    final targetYear = _validYear(year);
    for (final candidate in _posterTitleCandidates(cleaned)) {
      final hit = await _posterLookupCandidate(candidate, year: targetYear);
      if (hit != null && hit.pic.isNotEmpty) return hit;
    }
    return null;
  }

  Future<({String pic, String score})?> _posterLookupCandidate(String cleaned, {String year = ''}) {
    final cached = _doubanCache[cleaned];
    if (cached != null &&
        (cached.hit != null || DateTime.now().difference(cached.at) < const Duration(minutes: 2))) {
      return Future.value(cached.hit);
    }
    // Same title asked by many cards at once (grid scroll): one
    // lookup shared, not a burst that trips Douban rate limits.
    return _posterInflight.putIfAbsent(cleaned, () async {
      try {
        final hit = await _posterRace(cleaned, year: year);
        _posterLog('poster "$cleaned"${year.isEmpty ? '' : ' ($year)'} -> ${hit == null ? 'no match' : hit.pic}');
        _doubanCache[cleaned] = (hit: hit, at: DateTime.now());
        return hit;
      } finally {
        _posterInflight.remove(cleaned);
      }
    });
  }

  /// TMDB when the user saved a key, then Douban rexxar and Maoyan in
  /// parallel, then the keyless fallbacks (Bangumi, TVmaze and Douban
  /// suggest). First real hit wins.
  Future<({String pic, String score})?> _posterRace(String cleaned, {String year = ''}) async {
    final tmdb = await _tmdbLookup(cleaned, year: year);
    if (tmdb != null && tmdb.pic.isNotEmpty) return tmdb;
    final primary = await Future.wait([
      _doubanRexxar(cleaned, year: year),
      _maoyanLookup(cleaned, year: year),
    ]);
    for (final hit in primary) {
      if (hit != null && hit.pic.isNotEmpty) return hit;
    }
    final fallback = await Future.wait([
      _doubanSuggest(cleaned, year: year),
      _bangumiLookup(cleaned, year: year),
      _tvmazeLookup(cleaned, year: year),
    ]);
    for (final hit in fallback) {
      if (hit != null && hit.pic.isNotEmpty) return hit;
    }
    return null;
  }

  /// Optional TMDB lookup (v3 `api_key` query parameter or v4 Bearer
  /// token). Never sends a request when no key is configured.
  Future<({String pic, String score})?> _tmdbLookup(String cleaned, {String year = ''}) async {
    final key = _tmdbApiKey?.call().trim() ?? '';
    if (key.isEmpty) return null;
    try {
      final bearer = key.contains('.') && key.length > 40;
      final uri = Uri.https('api.themoviedb.org', '/3/search/multi', {
        'query': cleaned,
        'language': 'zh-CN',
        'include_adult': 'false',
        'page': '1',
        if (!bearer) 'api_key': key,
      });
      final fetched = await _transport('GET', uri, {
        'Accept': 'application/json',
        if (bearer) 'Authorization': 'Bearer $key',
      }, null).timeout(const Duration(seconds: 6));
      if (fetched.status >= 400) {
        _posterLog('tmdb HTTP ${fetched.status} for "$cleaned"');
        return null;
      }
      final root = flexMap(_tryDecodeJson(fetched.body));
      final entries = <Map<String, Object?>>[];
      for (final raw in flexList(root?['results'])) {
        final entry = flexMap(raw);
        if (entry == null) continue;
        final mediaType = flexStr(entry['media_type']).toLowerCase();
        if (mediaType.isNotEmpty && mediaType != 'movie' && mediaType != 'tv') continue;
        if (flexStr(entry['poster_path']).isEmpty) continue;
        entries.add(entry);
      }
      final best = _pickPosterEntry(
        entries,
        title: cleaned,
        year: year,
        nameOf: (entry) => firstNonEmpty([flexStr(entry['title']), flexStr(entry['name'])]),
        yearOf: (entry) => firstNonEmpty([flexStr(entry['release_date']), flexStr(entry['first_air_date'])]),
      );
      if (best == null) return null;
      final poster = flexStr(best['poster_path']);
      final average = best['vote_average'];
      return (
        pic: poster.startsWith('http') ? poster : 'https://image.tmdb.org/t/p/w500$poster',
        score: average is num && average > 0 ? average.toStringAsFixed(1) : '',
      );
    } on Object catch (e) {
      _posterLog('tmdb failed for "$cleaned": $e');
      return null;
    }
  }

  /// Douban combined search (weixin covers movies, series and anime in one
  /// list) with the movie endpoint as fallback; both return
  /// `items[].target`, and some builds nest the list under
  /// `subjects.items`. Books, music and doulist cards from weixin are
  /// skipped since only movie/tv subjects carry usable posters.
  Future<({String pic, String score})?> _doubanRexxar(String cleaned, {String year = ''}) async {
    for (final path in const ['/rexxar/api/v2/search/weixin', '/rexxar/api/v2/search/movie']) {
      final hit = await _doubanRexxarAt(path, cleaned, year: year);
      if (hit != null) return hit;
    }
    return null;
  }

  Future<({String pic, String score})?> _doubanRexxarAt(String path, String cleaned, {String year = ''}) async {
    try {
      final uri = Uri.https('m.douban.com', path, {
        'q': cleaned,
        'start': '0',
        'count': '10',
      });
      final fetched = await _transport('GET', uri, const {
        'User-Agent':
            'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36',
        'Referer': 'https://m.douban.com/movie/',
        'Accept': 'application/json, text/plain, */*',
      }, null).timeout(const Duration(seconds: 6));
      if (fetched.status >= 400) {
        _posterLog('douban rexxar $path HTTP ${fetched.status} for "$cleaned"');
        return null;
      }
      final root = flexMap(_tryDecodeJson(fetched.body));
      final items = <Object?>[
        ...flexList(root?['items']),
        ...flexList(flexMap(root?['subjects'])?['items']),
      ];
      final targets = <Map<String, Object?>>[];
      for (final raw in items) {
        final item = flexMap(raw);
        final target = flexMap(item?['target']);
        if (target == null) continue;
        final type = flexStr(item?['target_type']).toLowerCase();
        if (type.isNotEmpty && type != 'movie' && type != 'tv') continue;
        final cover = flexStr(target['cover_url']);
        if (cover.isEmpty || cover.contains('movie_normal.png')) continue;
        targets.add(target);
      }
      final best = _pickPosterEntry(
        targets,
        title: cleaned,
        year: year,
        nameOf: (target) => flexStr(target['title']),
        yearOf: (target) => firstNonEmpty([flexStr(target['year']), flexStr(target['release_date'])]),
      );
      if (best == null) return null;
      final rating = flexMap(best['rating']);
      final value = rating?['value'];
      return (
        pic: _doubanCoverUrl(flexStr(best['cover_url'])),
        score: value is num && value > 0 ? value.toStringAsFixed(1) : '',
      );
    } on Object catch (e) {
      _posterLog('douban rexxar failed for "$cleaned": $e');
      return null;
    }
  }

  /// Keyless anime / Asian drama poster source (Bangumi); its search API
  /// asks for a descriptive User-Agent.
  Future<({String pic, String score})?> _bangumiLookup(String cleaned, {String year = ''}) async {
    try {
      final uri = Uri.parse(
        'https://api.bgm.tv/search/subject/${Uri.encodeComponent(cleaned)}?responseGroup=large&max_results=5',
      );
      final fetched = await _transport('GET', uri, const {
        'User-Agent': 'SwipeFlow/6.2.1 (https://github.com/tudoukey/SwipeFlow)',
        'Accept': 'application/json',
      }, null).timeout(const Duration(seconds: 6));
      if (fetched.status >= 400) {
        _posterLog('bangumi HTTP ${fetched.status} for "$cleaned"');
        return null;
      }
      final root = flexMap(_tryDecodeJson(fetched.body));
      final entries = <Map<String, Object?>>[];
      for (final raw in flexList(root?['list'])) {
        final entry = flexMap(raw);
        if (entry == null) continue;
        final images = flexMap(entry['images']);
        final image = firstNonEmpty([
          flexStr(images?['large']),
          flexStr(images?['common']),
          flexStr(images?['medium']),
        ]);
        if (image.isEmpty) continue;
        entries.add(entry);
      }
      final best = _pickPosterEntry(
        entries,
        title: cleaned,
        year: year,
        nameOf: (entry) => firstNonEmpty([flexStr(entry['name_cn']), flexStr(entry['name'])]),
        yearOf: (entry) => firstNonEmpty([flexStr(entry['air_date']), flexStr(entry['date'])]),
      );
      if (best == null) return null;
      final images = flexMap(best['images']);
      final image = _httpsImageUrl(
        firstNonEmpty([flexStr(images?['large']), flexStr(images?['common']), flexStr(images?['medium'])]),
      );
      if (image.isEmpty) return null;
      final rating = flexMap(best['rating']);
      final score = rating?['score'];
      return (
        pic: image,
        score: score is num && score > 0 ? score.toStringAsFixed(1) : '',
      );
    } on Object catch (e) {
      _posterLog('bangumi failed for "$cleaned": $e');
      return null;
    }
  }

  /// Keyless western series poster source (TVmaze).
  Future<({String pic, String score})?> _tvmazeLookup(String cleaned, {String year = ''}) async {
    try {
      final uri = Uri.https('api.tvmaze.com', '/search/shows', {'q': cleaned});
      final fetched = await _transport('GET', uri, const {
        'User-Agent': 'SwipeFlow/6.2.1 (https://github.com/tudoukey/SwipeFlow)',
        'Accept': 'application/json',
      }, null).timeout(const Duration(seconds: 6));
      if (fetched.status >= 400) {
        _posterLog('tvmaze HTTP ${fetched.status} for "$cleaned"');
        return null;
      }
      final shows = <Map<String, Object?>>[];
      for (final raw in flexList(_tryDecodeJson(fetched.body))) {
        final show = flexMap(flexMap(raw)?['show']);
        if (show == null) continue;
        final image = flexMap(show['image']);
        final url = firstNonEmpty([flexStr(image?['medium']), flexStr(image?['original'])]);
        if (url.isEmpty) continue;
        shows.add(show);
      }
      final best = _pickPosterEntry(
        shows,
        title: cleaned,
        year: year,
        nameOf: (show) => flexStr(show['name']),
        yearOf: (show) => firstNonEmpty([flexStr(show['premiered']), flexStr(show['ended'])]),
      );
      if (best == null) return null;
      final image = flexMap(best['image']);
      final pic = _httpsImageUrl(
        firstNonEmpty([flexStr(image?['medium']), flexStr(image?['original'])]),
      );
      if (pic.isEmpty) return null;
      final rating = flexMap(best['rating']);
      final average = rating?['average'];
      return (
        pic: pic,
        score: average is num && average > 0 ? average.toStringAsFixed(1) : '',
      );
    } on Object catch (e) {
      _posterLog('tvmaze failed for "$cleaned": $e');
      return null;
    }
  }

  String _httpsImageUrl(String url) {
    final value = url.trim();
    if (value.startsWith('//')) return 'https:$value';
    if (value.toLowerCase().startsWith('http://')) return 'https://${value.substring(7)}';
    return value;
  }

  Future<({String pic, String score})?> _doubanSuggest(String cleaned, {String year = ''}) async {
    try {
      final uri = Uri.https('movie.douban.com', '/j/subject_suggest', {'q': cleaned});
      final fetched = await _transport('GET', uri, const {
        'User-Agent': tvBoxBrowserUserAgent,
        'Referer': 'https://movie.douban.com/',
      }, null).timeout(const Duration(seconds: 6));
      if (fetched.status >= 400) {
        _posterLog('douban suggest HTTP ${fetched.status} for "$cleaned"');
        return null;
      }
      final list = flexList(_tryDecodeJson(fetched.body));
      final entries = <Map<String, Object?>>[];
      for (final raw in list) {
        final entry = flexMap(raw);
        if (entry == null || flexStr(entry['img']).isEmpty) continue;
        entries.add(entry);
      }
      final best = _pickPosterEntry(
        entries,
        title: cleaned,
        year: year,
        nameOf: (entry) => flexStr(entry['title']),
        yearOf: (entry) => flexStr(entry['year']),
      );
      if (best == null) return null;
      return (
        pic: _doubanCoverUrl(flexStr(best['img'])),
        score: firstNonEmpty([flexStr(best['rating']), flexStr(best['score'])]),
      );
    } on Object catch (e) {
      _posterLog('douban suggest failed for "$cleaned": $e');
      return null;
    }
  }


  /// Second poster source: Maoyan search (no key, verified
  /// 2026-12-17). Exact title match preferred.
  Future<({String pic, String score})?> _maoyanLookup(String cleaned, {String year = ''}) async {
    try {
      final uri = Uri.https('m.maoyan.com', '/ajax/search', {
        'kw': cleaned,
        'cityId': '1',
        'stype': '-1',
      });
      final fetched = await _transport('GET', uri, const {
        'User-Agent':
            'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36',
        'Referer': 'https://m.maoyan.com/',
        'Accept': 'application/json, text/plain, */*',
      }, null).timeout(const Duration(seconds: 6));
      if (fetched.status >= 400) {
        _posterLog('maoyan HTTP ${fetched.status} for "$cleaned"');
        return null;
      }
      final root = flexMap(_tryDecodeJson(fetched.body));
      final entries = <Map<String, Object?>>[];
      for (final raw in flexList(flexMap(root?['movies'])?['list'])) {
        final entry = flexMap(raw);
        if (entry == null || flexStr(entry['img']).isEmpty) continue;
        entries.add(entry);
      }
      final best = _pickPosterEntry(
        entries,
        title: cleaned,
        year: year,
        nameOf: (entry) => flexStr(entry['nm']),
        yearOf: (entry) => firstNonEmpty([flexStr(entry['rt']), flexStr(entry['pubDate']), flexStr(entry['relDate'])]),
      );
      if (best == null) return null;
      final sc = best['sc'];
      return (
        pic: _maoyanCoverUrl(flexStr(best['img'])),
        score: sc is num && sc > 0 ? sc.toStringAsFixed(1) : '',
      );
    } on Object catch (e) {
      _posterLog('maoyan failed for "$cleaned": $e');
      return null;
    }
  }

  /// Normalizes a Maoyan poster: the search endpoint sometimes answers
  /// with a `w.h` placeholder path over http; drop that placeholder
  /// segment and use https so the image loads on Android.
  String _maoyanCoverUrl(String url) {
    var value = url.trim();
    if (value.startsWith('//')) value = 'https:$value';
    value = value.replaceFirst(RegExp(r'^http://', caseSensitive: false), 'https://');
    value = value.replaceFirst(RegExp(r'/w\.h/'), '/');
    return value;
  }

  /// Normalizes a Douban cover to the stable img9 m_ratio_poster
  /// form (rexxar returns signed qnmob3 URLs that expire); the
  /// Referer header added by the caller avoids the image CDN 418.
  String _doubanCoverUrl(String url) {
    final match = RegExp(r'/view/photo/[^/]+/public/(p\d+\.(?:jpg|png|webp))').firstMatch(url);
    if (match != null) {
      return 'https://img9.doubanio.com/view/photo/m_ratio_poster/public/${match.group(1)}';
    }
    return url.replaceFirst('s_ratio_poster', 'm_ratio_poster');
  }

  /// Hydrates list items that lack covers with one batched detail call.
  Future<List<TvBoxVod>> _fetchPic(TvBoxSite site, List<TvBoxVod> items) async {
    if (items.isEmpty || items.first.coverUrl.isNotEmpty) return items;
    final ids = [
      for (final item in items)
        if (item.id.isNotEmpty) item.id,
    ].take(40).toList();
    if (ids.isEmpty) return items;
    final _SiteResult detailed;
    try {
      detailed = await _cmsResult(site, {'ac': _cmsListAction(site), 'ids': ids.join(',')});
    } on Object {
      return items;
    }
    if (detailed.items.isEmpty) return items;
    final byId = {for (final vod in detailed.items) vod.id: vod};
    return [
      for (final item in items)
        if (byId[item.id] case final TvBoxVod full) _withRemarks(full, item.remarks) else item,
    ];
  }

  TvBoxVod _withRemarks(TvBoxVod vod, String remarks) {
    if (vod.remarks.isNotEmpty || remarks.isEmpty) return vod;
    return TvBoxVod(
      siteKey: vod.siteKey,
      siteName: vod.siteName,
      id: vod.id,
      title: vod.title,
      coverUrl: vod.coverUrl,
      coverHeaders: vod.coverHeaders,
      remarks: remarks,
      typeName: vod.typeName,
      year: vod.year,
      area: vod.area,
      lang: vod.lang,
      score: vod.score,
      actor: vod.actor,
      director: vod.director,
      content: vod.content,
      action: vod.action,
      folder: vod.folder,
    );
  }

  _SiteResult _parseJsonResult(TvBoxSite site, String data) {
    final decoded = _tryDecodeJson(data.replaceFirst('\ufeff', '').trim());
    final root = flexMap(decoded);
    if (root == null) {
      throw TvBoxException(TvBoxErrorKind.invalidResponse, _invalidDataMessage(site, data));
    }
    final classes = <TvBoxCategory>[
      for (final raw in flexList(root['class']))
        if (flexMap(raw) case final Map<String, Object?> category)
          if (flexStr(category['type_id']).isNotEmpty)
            TvBoxCategory(id: flexStr(category['type_id']), name: flexStr(category['type_name'])),
    ];
    final filters = <String, List<TvBoxFilter>>{};
    final rawFilters = flexMap(root['filters']);
    if (rawFilters != null) {
      for (final entry in rawFilters.entries) {
        filters[entry.key] = [
          for (final raw in flexList(entry.value))
            if (flexMap(raw) case final Map<String, Object?> filter)
              TvBoxFilter(
                key: flexStr(filter['key']),
                name: flexStr(filter['name']),
                options: [
                  for (final rawOption in flexList(filter['value']))
                    if (flexMap(rawOption) case final Map<String, Object?> option)
                      TvBoxFilterOption(name: flexStr(option['n']), value: flexStr(option['v'])),
                ],
              ),
        ];
      }
    }
    final items = <TvBoxVod>[];
    final routes = <List<TvBoxPlayRoute>>[];
    for (final raw in flexList(root['list'])) {
      final vod = flexMap(raw);
      if (vod == null) continue;
      final id = flexStr(vod['vod_id']);
      final tag = flexStr(vod['vod_tag']);
      var action = flexStr(vod['action']);
      if (action.isEmpty && (tag.toLowerCase() == 'action' || id.toLowerCase().startsWith('action://'))) {
        action = id;
      }
      items.add(
        TvBoxVod(
          siteKey: site.key,
          siteName: site.name,
          id: id,
          title: flexStr(vod['vod_name']),
          coverUrl: _cover(site, flexStr(vod['vod_pic'])).url,
          coverHeaders: _cover(site, flexStr(vod['vod_pic'])).headers,
          remarks: flexStr(vod['vod_remarks']),
          typeName: flexStr(vod['type_name']),
          year: flexStr(vod['vod_year']),
          area: flexStr(vod['vod_area']),
          lang: flexStr(vod['vod_lang']),
          score: firstNonEmpty([flexStr(vod['vod_score']), flexStr(vod['vod_douban_score'])]),
          actor: flexStr(vod['vod_actor']),
          director: flexStr(vod['vod_director']),
          content: _stripHtmlText(flexStr(vod['vod_content'])),
          action: action,
          folder: tag.toLowerCase() == 'folder',
        ),
      );
      routes.add(parseTvBoxRoutes(flexStr(vod['vod_play_from']), flexStr(vod['vod_play_url'])));
    }
    return _SiteResult(
      classes: classes,
      filters: filters,
      items: items,
      routes: routes,
      pageNo: _flexIntOr(root['page'], 0),
      pageCount: _flexIntOr(root['pagecount'], 0),
      total: _flexIntOr(root['total'], 0),
      limit: _flexIntOr(root['limit'], 0),
    );
  }

  _SiteResult _parseXmlResult(TvBoxSite site, String data) {
    final clean = data.replaceAll(RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f]'), '');
    if (!clean.contains('<rss') && !clean.contains('<list') && !clean.contains('<class')) {
      throw TvBoxException(TvBoxErrorKind.invalidResponse, '「${site.name}」返回的数据无法识别，换个站点试试');
    }
    final classes = <TvBoxCategory>[];
    final classBlock = _xmlBlock(clean, 'class');
    if (classBlock != null) {
      for (final match in RegExp(r'<ty\b([^>]*)>(.*?)</ty>', dotAll: true).allMatches(classBlock)) {
        final id = _xmlAttr(match.group(1)!, 'id').trim();
        if (id.isEmpty) continue;
        classes.add(TvBoxCategory(id: id, name: _xmlText(match.group(2)!).trim()));
      }
    }
    final listAttrs = RegExp(r'<list\b([^>]*)>').firstMatch(clean)?.group(1) ?? '';
    final items = <TvBoxVod>[];
    final routes = <List<TvBoxPlayRoute>>[];
    for (final match in RegExp(r'<video\b[^>]*>(.*?)</video>', dotAll: true).allMatches(clean)) {
      final video = match.group(1)!;
      String field(String tag) => _xmlText(_xmlBlock(video, tag) ?? '').trim();
      items.add(
        TvBoxVod(
          siteKey: site.key,
          siteName: site.name,
          id: field('id'),
          title: field('name'),
          coverUrl: _cover(site, field('pic')).url,
          coverHeaders: _cover(site, field('pic')).headers,
          remarks: field('note'),
          typeName: field('type'),
          year: field('year'),
          area: field('area'),
          lang: field('lang'),
          actor: field('actor'),
          director: field('director'),
          content: _stripHtmlText(field('des')),
        ),
      );
      final videoRoutes = <TvBoxPlayRoute>[];
      final dl = _xmlBlock(video, 'dl') ?? '';
      final ddMatches = RegExp(r'<dd\b([^>]*)>(.*?)</dd>', dotAll: true).allMatches(dl).toList();
      for (var i = 0; i < ddMatches.length; i++) {
        var flag = _xmlAttr(ddMatches[i].group(1)!, 'flag').trim();
        if (flag.isEmpty) flag = '线路${i + 1}';
        final episodes = parseTvBoxEpisodes(_xmlText(ddMatches[i].group(2)!));
        if (episodes.isNotEmpty) {
          videoRoutes.add(TvBoxPlayRoute(flag: flag, episodes: episodes));
        }
      }
      routes.add(videoRoutes);
    }
    int attrInt(String name) => int.tryParse(_xmlAttr(listAttrs, name).trim()) ?? 0;
    return _SiteResult(
      classes: classes,
      items: items,
      routes: routes,
      pageNo: attrInt('page'),
      pageCount: attrInt('pagecount'),
      total: attrInt('recordcount'),
      limit: attrInt('pagesize'),
    );
  }

  String? _xmlBlock(String xml, String tag) =>
      RegExp('<$tag\\b[^>]*>(.*?)</$tag>', dotAll: true).firstMatch(xml)?.group(1);

  String _xmlAttr(String attrs, String name) =>
      RegExp('$name\\s*=\\s*"([^"]*)"').firstMatch(attrs)?.group(1) ??
      RegExp("$name\\s*=\\s*'([^']*)'").firstMatch(attrs)?.group(1) ??
      '';

  String _xmlText(String value) {
    final text = value.replaceAllMapped(RegExp(r'<!\[CDATA\[(.*?)\]\]>', dotAll: true), (match) => match.group(1)!);
    return text
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&apos;', "'")
        .replaceAll('&amp;', '&');
  }

  String _stripHtmlText(String value) {
    var text = value.replaceAll(RegExp(r'<br\s*/?>|</p>', caseSensitive: false), '\n');
    text = stripHtml(text).replaceAll('\u00a0', ' ');
    return text.replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();
  }


  /// Cover URL cleanup: split `@Referer=`/`|Referer=` header suffixes,
  /// protocol-relative and site-relative paths made absolute.
  ({String url, Map<String, String> headers}) _cover(TvBoxSite site, String raw) {
    var value = raw.trim();
    if (value.isEmpty) return (url: '', headers: const {});
    final pipe = splitTvBoxPipeHeaders(value);
    value = pipe.url;
    final inline = splitTvBoxInlineHeaders(value);
    value = inline.url.trim();
    final headers = mergeTvBoxHeaders(pipe.headers, inline.headers);
    if (value.startsWith('//')) value = 'https:$value';
    if (!value.contains('://')) {
      final base = Uri.tryParse(site.api);
      if (base != null && (base.scheme == 'http' || base.scheme == 'https')) {
        value = base.resolve(value).toString();
      } else if (value.startsWith('/')) {
        return (url: '', headers: headers);
      }
    }
    final host = Uri.tryParse(value)?.host ?? '';
    if (host.contains('doubanio.com')) value = _doubanCoverUrl(value);
    final mergedHeaders = _withConfigHeaders(host, headers);
    if (!mergedHeaders.keys.any((k) => k.toLowerCase() == 'referer')) {
      final referer = _posterRefererFor(value);
      if (referer.isNotEmpty) return (url: value, headers: {...mergedHeaders, 'Referer': referer});
    }
    return (url: value, headers: mergedHeaders);
  }

  bool _isNoticeSite(TvBoxSite site) {
    const marks = ['配置中心', '接口说明', '使用说明', '本接口', '免费接口', '公告', '说明站', '配置说明'];
    return marks.any(site.name.contains);
  }

  String _invalidDataMessage(TvBoxSite site, String data) {
    if (_isNoticeSite(site)) {
      return '「${site.name}」是配置说明站点，不是内容站，换个站点看片';
    }
    final text = data.trim();
    if (text.isEmpty) return '「${site.name}」没有返回数据，可能已失效，换个站点试试';
    if (text.startsWith('<')) return '「${site.name}」返回的是网页不是数据，可能已失效，换个站点试试';
    return '「${site.name}」返回的数据无法识别，换个站点试试';
  }

  Object? _tryDecodeJson(String text) {
    var value = text.replaceFirst('\ufeff', '').trim();
    if (value.isEmpty) return null;
    for (final candidate in [value, _jsonSlice(value)]) {
      if (candidate == null || candidate.isEmpty) continue;
      try {
        return jsonDecode(candidate);
      } on FormatException {
        continue;
      }
    }
    return null;
  }

  /// The outermost {...} or [...] slice, for bodies wrapped in noise.
  String? _jsonSlice(String text) {
    final start = text.indexOf(RegExp(r'[{[]'));
    if (start < 0) return null;
    final end = text.lastIndexOf(text[start] == '{' ? '}' : ']');
    if (end <= start) return null;
    return text.substring(start, end + 1);
  }

  int _flexIntOr(Object? value, int fallback) {
    if (value == null) return fallback;
    if (value is bool) return value ? 1 : 0;
    if (value is num) return value.toInt();
    if (value is String) {
      final trimmed = value.trim();
      if (trimmed.isEmpty || trimmed.toLowerCase() == 'null') return fallback;
      if (trimmed.toLowerCase() == 'true') return 1;
      if (trimmed.toLowerCase() == 'false') return 0;
      return double.tryParse(trimmed)?.toInt() ?? fallback;
    }
    return fallback;
  }

  // ------------------------------------------------------------ transport

  Future<String> _siteGet(TvBoxSite site, Map<String, String> params) async {
    final uri = _withQuery(site.api, params);
    final fetched = await _fetch('GET', uri, mergeTvBoxHeaders({'User-Agent': _userAgent}, site.headers));
    return fetched.body;
  }

  /// T4 call: `extend` carries site.ext; long extends switch to POST form.
  Future<String> _t4Call(TvBoxSite site, Map<String, String> params) async {
    final all = {...params};
    var method = 'GET';
    if (site.ext.isNotEmpty) {
      all['extend'] = site.ext;
      if (site.ext.length > 1000) method = 'POST';
    }
    final headers = mergeTvBoxHeaders({'User-Agent': _userAgent}, site.headers);
    if (method == 'POST') {
      final fetched = await _fetch(
        method,
        Uri.parse(site.api),
        mergeTvBoxHeaders(headers, const {'Content-Type': 'application/x-www-form-urlencoded'}),
        body: _formEncode(all),
      );
      return fetched.body;
    }
    final fetched = await _fetch(method, _withQuery(site.api, all), headers);
    return fetched.body;
  }

  Uri _withQuery(String api, Map<String, String> params) {
    final uri = Uri.parse(api);
    if (params.isEmpty) return uri;
    return uri.replace(queryParameters: {...uri.queryParameters, ...params});
  }

  String _formEncode(Map<String, String> params) => [
    for (final entry in params.entries)
      '${Uri.encodeQueryComponent(entry.key)}=${Uri.encodeQueryComponent(entry.value)}',
  ].join('&');

  Future<({String body, String finalUrl})> _fetchSource(
    String source,
    Map<String, String> headers, {
    required bool allowLocal,
  }) async {
    final value = source.trim();
    if (isTvBoxHttpUrl(value)) {
      final fetched = await _fetch('GET', Uri.parse(value), mergeTvBoxHeaders({'User-Agent': _userAgent}, headers));
      return (body: fetched.body, finalUrl: fetched.finalUri.toString());
    }
    if (!allowLocal) {
      throw TvBoxException(TvBoxErrorKind.invalidConfig, '拒绝读取非 http 来源：$value');
    }
    if (isTvBoxUncPath(value)) {
      throw TvBoxException(TvBoxErrorKind.invalidConfig, '拒绝打开网络路径：$value');
    }
    final path = _localPath(value);
    if (isTvBoxUncPath(path)) {
      throw TvBoxException(TvBoxErrorKind.invalidConfig, '拒绝打开网络路径：$value');
    }
    try {
      return (body: await File(path).readAsString(), finalUrl: path);
    } on FileSystemException catch (e) {
      throw TvBoxException(TvBoxErrorKind.invalidConfig, '打开本地文件失败（$path）：${e.message}');
    }
  }

  String _localPath(String value) {
    if (value.toLowerCase().startsWith('file://')) {
      final uri = Uri.tryParse(value);
      if (uri != null && uri.path.isNotEmpty) {
        var path = uri.path;
        if (path.length > 2 && path[0] == '/' && path[2] == ':') path = path.substring(1);
        return path;
      }
      return value.substring('file://'.length);
    }
    if (value.startsWith('~/')) {
      final home = Platform.environment['HOME'] ?? '';
      if (home.isNotEmpty) return '$home/${value.substring(2)}';
    }
    return value;
  }

  Future<({int status, Map<String, String> headers, String body, Uri finalUri})> _fetch(
    String method,
    Uri uri,
    Map<String, String> headers, {
    String? body,
  }) async {
    final result = await _transport(method, uri, _withConfigHeaders(uri.host, headers), body);
    if (result.status >= 400) {
      throw TvBoxException(TvBoxErrorKind.http, '请求失败（HTTP ${result.status}，${uri.host}）', status: result.status);
    }
    return result;
  }

  static Future<({int status, Map<String, String> headers, String body, Uri finalUri})> _ioTransport(
    String method,
    Uri uri,
    Map<String, String> headers,
    String? body, {
    List<TvBoxProxyRule> proxyRules = const [],
  }) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15)
      ..badCertificateCallback = (_, __, ___) => true;
    if (proxyRules.isNotEmpty) {
      client.findProxy = (target) {
        final proxy = tvBoxProxyForHost(proxyRules, target.host, url: target.toString());
        final hostPort = _httpProxyHostPort(proxy);
        return hostPort.isEmpty ? 'DIRECT' : 'PROXY $hostPort';
      };
    }
    try {
      final request = await client.openUrl(method, uri).timeout(const Duration(seconds: 30));
      headers.forEach((name, value) {
        if (name.trim().isEmpty || name.toLowerCase() == 'accept-encoding') return;
        request.headers.set(name, value);
      });
      if (body != null) request.write(body);
      final response = await request.close().timeout(const Duration(seconds: 30));
      final responseHeaders = <String, String>{};
      response.headers.forEach((name, values) {
        responseHeaders[name.toLowerCase()] = values.join(name.toLowerCase() == 'set-cookie' ? '\n' : ', ');
      });
      final collected = <int>[];
      await response.forEach(collected.addAll).timeout(const Duration(seconds: 30));
      var bytes = collected;
      final encoding = responseHeaders['content-encoding']?.toLowerCase() ?? '';
      if (encoding.contains('deflate')) {
        final inflated = decodeTvBoxDeflateBody(bytes);
        if (inflated != null) {
          bytes = inflated;
          responseHeaders.remove('content-encoding');
          responseHeaders.remove('content-length');
        }
      }
      final text = utf8.decode(bytes, allowMalformed: true);
      var finalUri = uri;
      for (final redirect in response.redirects) {
        finalUri = finalUri.resolve(redirect.location.toString());
      }
      return (status: response.statusCode, headers: responseHeaders, body: text, finalUri: finalUri);
    } finally {
      client.close(force: true);
    }
  }
}

/// Parses an HTTP proxy address into `host:port` for dart:io's
/// `findProxy`; socks and unparseable addresses stay direct.
String _httpProxyHostPort(String raw) {
  final value = raw.trim();
  if (value.isEmpty) return '';
  var rest = value;
  final schemeEnd = rest.indexOf('://');
  if (schemeEnd >= 0) {
    final scheme = rest.substring(0, schemeEnd).toLowerCase();
    if (scheme != 'http' && scheme != 'https') return '';
    rest = rest.substring(schemeEnd + 3);
  }
  final slash = rest.indexOf('/');
  if (slash >= 0) rest = rest.substring(0, slash);
  final at = rest.lastIndexOf('@');
  if (at >= 0) rest = rest.substring(at + 1);
  final colon = rest.lastIndexOf(':');
  if (colon <= 0) return '';
  final port = int.tryParse(rest.substring(colon + 1));
  if (port == null || port <= 0 || port > 65535) return '';
  final host = rest.substring(0, colon);
  if (host.isEmpty) return '';
  return '$host:$port';
}
