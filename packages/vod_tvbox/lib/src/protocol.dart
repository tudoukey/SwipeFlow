import 'dart:convert';

import 'package:vod_tvbox/src/crypto.dart';
import 'package:vod_tvbox/src/flex.dart';
import 'package:vod_tvbox/src/models.dart';

/// Browser user agent used for JSON parse APIs.
const tvBoxBrowserUserAgent =
    'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

/// Default user agent for site requests.
const tvBoxUserAgent = 'okhttp/5.0.0-alpha.14';

/// Whether [value] is an http(s) URL.
bool isTvBoxHttpUrl(String value) {
  final lower = value.toLowerCase();
  return lower.startsWith('http://') || lower.startsWith('https://');
}

final _base64MarkRe = RegExp(r'[A-Za-z0-9]{8}\*\*');

/// Unwraps the encrypted config wrappers in the wild: `**` Base64 and
/// `2423` hex AES-CBC. Plain JSON passes through unchanged.
String decodeTvBoxConfigText(String data) {
  var trimmed = data.replaceFirst('\ufeff', '').trim();
  if (trimmed.startsWith('{') || trimmed.startsWith('[')) return trimmed;
  if (data.contains('**')) {
    final match = _base64MarkRe.firstMatch(data);
    final payload = match != null ? data.substring(match.end) : data.substring(data.indexOf('**') + 2);
    final decoded = decodeBase64Loose(payload);
    if (decoded != null) trimmed = utf8.decode(decoded, allowMalformed: true).trim();
  }
  if (trimmed.startsWith('2423')) {
    try {
      trimmed = _decrypt2423(trimmed).trim();
    } on FormatException {
      // Leave the payload as-is; config parsing reports the failure.
    }
  }
  return trimmed;
}

String _decrypt2423(String data) {
  final raw = _hexDecode(data);
  final decoded = String.fromCharCodes(raw).toLowerCase();
  final keyStart = decoded.indexOf(r'$#');
  final keyEnd = decoded.indexOf(r'#$');
  final start = data.indexOf('2324');
  if (keyStart < 0 || keyEnd < keyStart + 2 || decoded.length < 13 || start < 0 || data.length - 26 < start + 4) {
    throw const FormatException('malformed 2423 payload');
  }
  final key = _padZeros(decoded.substring(keyStart + 2, keyEnd));
  final iv = _padZeros(decoded.substring(decoded.length - 13));
  final cipher = _hexDecode(data.substring(start + 4, data.length - 26));
  return utf8.decode(Aes128.decryptCbc(utf8.encode(key), utf8.encode(iv), cipher));
}

String _padZeros(String value) => value.length >= 16 ? value.substring(0, 16) : value.padRight(16, '0');

List<int> _hexDecode(String value) {
  if (value.length.isOdd) throw const FormatException('odd hex length');
  return [for (var i = 0; i < value.length; i += 2) int.parse(value.substring(i, i + 2), radix: 16)];
}

/// Base64 decode tolerating missing padding and the URL-safe alphabet;
/// null when undecodable.
List<int>? decodeBase64Loose(String value) {
  final cleaned = value.replaceAll(RegExp(r'[\s]'), '').replaceAll(RegExp(r'=+$'), '');
  if (cleaned.isEmpty) return null;
  final padded = cleaned.padRight((cleaned.length + 3) ~/ 4 * 4, '=');
  try {
    return base64Decode(padded);
  } on FormatException {
    try {
      return base64Url.decode(padded);
    } on FormatException {
      return null;
    }
  }
}

/// Removes `//` and `/* */` comments outside quoted strings.
String stripTvBoxJsonComments(String value) {
  final buffer = StringBuffer();
  var inString = false;
  var escaped = false;
  var i = 0;
  while (i < value.length) {
    final ch = value[i];
    if (inString) {
      buffer.write(ch);
      if (escaped) {
        escaped = false;
      } else if (ch == r'\') {
        escaped = true;
      } else if (ch == '"') {
        inString = false;
      }
      i++;
      continue;
    }
    if (ch == '"') {
      inString = true;
      buffer.write(ch);
      i++;
      continue;
    }
    if (ch == '/' && i + 1 < value.length) {
      if (value[i + 1] == '/') {
        while (i < value.length && value[i] != '\n') {
          i++;
        }
        if (i < value.length) i++;
        buffer.write('\n');
        continue;
      }
      if (value[i + 1] == '*') {
        final end = value.indexOf('*/', i + 2);
        if (end < 0) break;
        i = end + 2;
        continue;
      }
    }
    buffer.write(ch);
    i++;
  }
  return buffer.toString();
}

/// Resolves `./` and `../` references against the config location (an
/// http(s) URL or a local file path). Other values pass through.
String resolveTvBoxRef(String base, String ref) {
  if (base.isEmpty || !(ref.startsWith('./') || ref.startsWith('../'))) return ref;
  if (isTvBoxHttpUrl(base)) {
    final baseUri = Uri.tryParse(base);
    if (baseUri == null) return ref;
    return baseUri.resolve(ref).toString();
  }
  final dir = base.contains('/') ? base.substring(0, base.lastIndexOf('/')) : '.';
  return _joinPath(dir, ref);
}

String _joinPath(String dir, String ref) {
  final parts = <String>[];
  for (final part in '$dir/$ref'.split('/')) {
    if (part == '.' || (part.isEmpty && parts.isNotEmpty)) continue;
    if (part == '..') {
      if (parts.isNotEmpty && parts.last != '..') {
        parts.removeLast();
        continue;
      }
    }
    parts.add(part);
  }
  final joined = parts.join('/');
  return dir.startsWith('/') && !joined.startsWith('/') ? '/$joined' : joined;
}

final _jsUriRe = RegExp(r'"\.{1,2}/[^"]*?\.js\?[^"]*"');

/// Rewrites every `./` and `../` in config text against the config URL,
/// so references inside a value resolve too. In a quoted `.js?` address
/// only the leading reference resolves; its query keeps its own.
String fixTvBoxRelativeRefs(String base, String data) {
  final dot = resolveTvBoxRef(base, './');
  final dotDot = resolveTvBoxRef(base, '../');
  const js1 = '\x00JS1\x00';
  const js2 = '\x00JS2\x00';
  var out = data.replaceAllMapped(_jsUriRe, (match) {
    var value = match.group(0)!;
    value = value.replaceAll('"./', '"$dot').replaceAll('"../', '"$dotDot');
    return value.replaceAll('../', js2).replaceAll('./', js1);
  });
  out = out.replaceAll('../', dotDot).replaceAll('./', dot);
  return out.replaceAll(js1, './').replaceAll(js2, '../');
}

/// Strips local go-proxy wrappers (ports 10078/10079) that configs carry
/// for the Android player: Base64 `/p/...` paths, `/dovi/` query targets
/// and plain `/<mode>/<ttl>/<proxy>/<target>` suffixes.
///
/// Never strips SwipeFlow's own built-in TVBox loopback proxy
/// (`http://127.0.0.1:<port>/proxy?...`): that URL is meant to reach the
/// app's local spider proxy server, not an external go-proxy wrapper.
String unwrapTvBoxLocalProxyUrl(String raw) {
  final value = raw.trim();
  if (!isTvBoxHttpUrl(value)) return raw;
  final uri = Uri.tryParse(value);
  if (uri == null || !_isLoopbackHost(uri.host)) return raw;
  if (uri.port != 10078 && uri.port != 10079) return raw;
  // Our own built-in /proxy path must pass through untouched even if the
  // ephemeral port happens to match a known go-proxy port.
  if (uri.path == '/proxy' || uri.path.startsWith('/proxy/')) return raw;
  final segments = uri.pathSegments;
  if (segments.length >= 5 && segments[0] == 'p') {
    final decoded = decodeBase64Loose(segments[4]);
    if (decoded != null) {
      final inner = utf8.decode(decoded, allowMalformed: true).trim();
      final innerUri = Uri.tryParse(inner);
      if (innerUri != null && isTvBoxHttpUrl(inner) && innerUri.host.isNotEmpty) {
        if (!(_isLoopbackHost(innerUri.host) && (innerUri.port == 10078 || innerUri.port == 10079))) {
          return inner;
        }
      }
    }
  }
  if (uri.path.startsWith('/dovi/')) {
    final inner = (uri.queryParameters['u'] ?? '').trim();
    final innerUri = Uri.tryParse(inner);
    if (innerUri != null && isTvBoxHttpUrl(inner) && innerUri.host.isNotEmpty) {
      if (!(_isLoopbackHost(innerUri.host) && (innerUri.port == 10078 || innerUri.port == 10079))) {
        return inner;
      }
    }
  }
  final schemeEnd = value.indexOf('://');
  if (schemeEnd < 0) return raw;
  final pathStart = value.indexOf('/', schemeEnd + 3);
  if (pathStart < 0) return raw;
  final rest = value.substring(pathStart);
  var index = rest.indexOf('/https://');
  if (index < 0) index = rest.indexOf('/http://');
  if (index < 0) return raw;
  final inner = rest.substring(index + 1);
  final innerUri = Uri.tryParse(inner);
  if (innerUri == null || !isTvBoxHttpUrl(inner) || innerUri.host.isEmpty || _isLoopbackHost(innerUri.host)) {
    return raw;
  }
  return inner;
}

bool _isLoopbackHost(String host) {
  final lower = host.toLowerCase();
  return lower == 'localhost' || lower.endsWith('.localhost') || lower == '127.0.0.1' || lower == '::1';
}

/// Whether [value] is a Windows UNC / network share path or a `file://`
/// URI targeting a remote host.
bool isTvBoxUncPath(String value) {
  final trimmed = value.trim();
  if (trimmed.length >= 2 && (trimmed[0] == r'\' || trimmed[0] == '/') && (trimmed[1] == r'\' || trimmed[1] == '/')) {
    return true;
  }
  if (trimmed.toLowerCase().startsWith('file://')) {
    final uri = Uri.tryParse(trimmed);
    if (uri != null) {
      final host = uri.host.trim();
      final isDrive = host.length == 2 && host[1] == ':';
      if (host.isNotEmpty && host.toLowerCase() != 'localhost' && !isDrive) return true;
      final path = uri.path;
      if (path.length >= 2 && (path[0] == r'\' || path[0] == '/') && (path[1] == r'\' || path[1] == '/')) {
        return true;
      }
    }
  }
  return false;
}

/// Parses a header value: an object, or a JSON string holding one.
Map<String, String> parseTvBoxHeaderValue(Object? value) {
  var decoded = value;
  if (value is String) {
    final trimmed = value.trim();
    if (!trimmed.startsWith('{')) return const {};
    try {
      decoded = jsonDecode(trimmed);
    } on FormatException {
      return const {};
    }
  }
  final map = flexMap(decoded);
  if (map == null) return const {};
  return {
    for (final entry in map.entries)
      if (entry.key.trim().isNotEmpty) entry.key.trim(): flexStr(entry.value),
  };
}

/// Merges header maps; [over] wins, case-insensitively.
Map<String, String> mergeTvBoxHeaders(Map<String, String> base, Map<String, String> over) {
  if (base.isEmpty) return Map.of(over);
  if (over.isEmpty) return Map.of(base);
  final out = Map<String, String>.of(base);
  for (final entry in over.entries) {
    out.removeWhere((key, _) => key.toLowerCase() == entry.key.toLowerCase());
    out[entry.key] = entry.value;
  }
  return out;
}

/// Whether a config host [pattern] matches [host]: exact hosts, `*`
/// wildcards, `*.domain` wildcards and a bare `*` are accepted.
bool tvBoxHostMatches(String pattern, String host) {
  var p = pattern.trim().toLowerCase();
  final h = host.trim().toLowerCase();
  if (p.isEmpty || h.isEmpty) return false;
  if (p.startsWith('.')) p = '*$p';
  if (!p.contains('*')) return h == p;
  final buffer = StringBuffer('^');
  for (final ch in p.split('')) {
    buffer.write(ch == '*' ? '.*' : RegExp.escape(ch));
  }
  buffer.write(r'$');
  return RegExp(buffer.toString()).hasMatch(h);
}

/// Merges the headers of every root-level rule matching [host], in order.
Map<String, String> tvBoxHeadersForHost(List<TvBoxHostHeader> rules, String host) {
  if (rules.isEmpty || host.trim().isEmpty) return const {};
  var out = <String, String>{};
  for (final rule in rules) {
    if (!tvBoxHostMatches(rule.host, host)) continue;
    out = mergeTvBoxHeaders(out, rule.headers);
  }
  return out;
}

/// Resolves the proxy address configured for [host] / [url], or '' when
/// direct.
String tvBoxProxyForHost(List<TvBoxProxyRule> rules, String host, {String url = ''}) {
  final h = host.trim().toLowerCase();
  for (final rule in rules) {
    final proxy = rule.proxy.trim();
    if (proxy.isEmpty) continue;
    if (rule.hosts.isEmpty && rule.urls.isEmpty) return proxy;
    for (final pattern in rule.hosts) {
      if (tvBoxHostMatches(pattern, h)) return proxy;
    }
    for (final pattern in rule.urls) {
      final p = pattern.trim();
      if (p.isEmpty) continue;
      final lower = p.toLowerCase();
      if (lower.startsWith('http://') || lower.startsWith('https://')) {
        if (url.isNotEmpty && url.startsWith(p)) return proxy;
        final matchedHost = Uri.tryParse(p)?.host ?? '';
        if (matchedHost.isNotEmpty && tvBoxHostMatches(matchedHost, h)) return proxy;
      } else if (tvBoxHostMatches(p, h)) {
        return proxy;
      }
    }
  }
  return '';
}

List<String> _tvBoxHostStrings(Object? value) {
  if (value is List) return cleanStrings(value);
  final single = flexStr(value);
  return single.isEmpty ? const [] : [single];
}

List<String> _tvBoxPatternList(Object? value) {
  if (value is List) return cleanStrings(value);
  final single = flexStr(value);
  if (single.isEmpty) return const [];
  return [for (final part in single.split(RegExp(r'[\s,]+'))) if (part.isNotEmpty) part];
}

/// Parses root-level `headers` (`[{"host": "*.a.com", "header": {...}}]`,
/// host lists, and `{"*.a.com": {...}}` map forms).
List<TvBoxHostHeader> parseTvBoxRootHeaders(Object? raw) {
  Object? decoded = raw;
  if (raw is String) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return const [];
    if (!trimmed.startsWith('[') && !trimmed.startsWith('{')) return const [];
    try {
      decoded = jsonDecode(trimmed);
    } on FormatException {
      return const [];
    }
  }
  final out = <TvBoxHostHeader>[];
  void addRule(String host, Map<String, String> headers) {
    final trimmed = host.trim();
    if (trimmed.isEmpty || headers.isEmpty) return;
    out.add(TvBoxHostHeader(host: trimmed, headers: headers));
  }

  void readEntry(Map<String, Object?> map) {
    final rawHost = map['host'] ?? map['hosts'];
    final hostFields = rawHost == null ? const <String>[] : _tvBoxHostStrings(rawHost);
    final headerValue = map.containsKey('header') ? map['header'] : map['headers'];
    final headers = parseTvBoxHeaderValue(headerValue);
    if (hostFields.isNotEmpty && headers.isNotEmpty) {
      for (final host in hostFields) {
        addRule(host, headers);
      }
      return;
    }
    if (rawHost == null && headerValue == null) {
      for (final entry in map.entries) {
        addRule(entry.key.toString(), parseTvBoxHeaderValue(entry.value));
      }
    }
  }

  if (decoded is List) {
    for (final item in decoded) {
      final map = flexMap(item);
      if (map != null) readEntry(map);
    }
  } else if (decoded is Map) {
    final map = flexMap(decoded);
    if (map == null) return const [];
    if (map.containsKey('host') || map.containsKey('hosts') || map.containsKey('header') || map.containsKey('headers')) {
      readEntry(map);
    } else {
      for (final entry in map.entries) {
        addRule(entry.key.toString(), parseTvBoxHeaderValue(entry.value));
      }
    }
  }
  return out;
}

/// Parses root-level `hosts`: `domain=ip` lines, a map, or a list.
List<TvBoxHostRule> parseTvBoxHosts(Object? raw) {
  if (raw == null) return const [];
  if (raw is String) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return const [];
    if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is List || decoded is Map) return parseTvBoxHosts(decoded);
      } on FormatException {
        // Fall through to the line form.
      }
    }
    final out = <TvBoxHostRule>[];
    for (final line in trimmed.split(RegExp(r'[\n,;]'))) {
      final entry = line.trim();
      if (entry.isEmpty || entry.startsWith('#') || entry.startsWith('//')) continue;
      var sep = entry.indexOf('=');
      if (sep < 0) {
        final space = RegExp(r'\s+').firstMatch(entry);
        if (space != null) sep = space.start;
      }
      if (sep <= 0) continue;
      final host = entry.substring(0, sep).trim();
      final ip = entry.substring(sep + 1).trim();
      if (host.isEmpty || ip.isEmpty) continue;
      out.add(TvBoxHostRule(host: host, ip: ip));
    }
    return out;
  }
  if (raw is Map) {
    final map = flexMap(raw);
    if (map == null) return const [];
    if (map.containsKey('host') || map.containsKey('domain')) {
      final host = firstNonEmpty([flexStr(map['host']), flexStr(map['domain'])]);
      final ip = firstNonEmpty([flexStr(map['ip']), flexStr(map['ips'])]);
      if (host.isEmpty || ip.isEmpty) return const [];
      return [TvBoxHostRule(host: host, ip: ip)];
    }
    final out = <TvBoxHostRule>[];
    for (final entry in map.entries) {
      final host = entry.key.toString().trim();
      final ip = flexStr(entry.value);
      if (host.isNotEmpty && ip.isNotEmpty) out.add(TvBoxHostRule(host: host, ip: ip));
    }
    return out;
  }
  if (raw is List) {
    final out = <TvBoxHostRule>[];
    for (final item in raw) {
      if (item is String) {
        out.addAll(parseTvBoxHosts(item));
        continue;
      }
      final map = flexMap(item);
      if (map == null) continue;
      final host = firstNonEmpty([flexStr(map['host']), flexStr(map['domain'])]);
      final ip = firstNonEmpty([flexStr(map['ip']), flexStr(map['ips'])]);
      if (host.isNotEmpty && ip.isNotEmpty) out.add(TvBoxHostRule(host: host, ip: ip));
    }
    return out;
  }
  return const [];
}

/// Parses root-level `proxy`: a list of `{hosts, urls, url}` rules, a
/// host→proxy map, `host=proxy` lines, or a single proxy address.
List<TvBoxProxyRule> parseTvBoxProxyRules(Object? raw) {
  if (raw == null) return const [];
  if (raw is String) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return const [];
    if (trimmed.startsWith('[') || trimmed.startsWith('{')) {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is List || decoded is Map) return parseTvBoxProxyRules(decoded);
      } on FormatException {
        // Treat it as a plain proxy address.
      }
    }
    final lines = [
      for (final line in trimmed.split(RegExp(r'[\n;]')))
        if (line.trim().isNotEmpty) line.trim(),
    ];
    final out = <TvBoxProxyRule>[];
    for (final line in lines) {
      var sep = line.indexOf('=');
      if (sep <= 0) sep = -1;
      if (sep > 0 && !line.substring(0, sep).contains('://')) {
        final host = line.substring(0, sep).trim();
        final proxy = line.substring(sep + 1).trim();
        if (host.isNotEmpty && proxy.isNotEmpty) {
          out.add(TvBoxProxyRule(hosts: [host], proxy: proxy));
        }
      } else if (line.contains('://')) {
        out.add(TvBoxProxyRule(proxy: line));
      }
    }
    if (out.isNotEmpty) return out;
    return [TvBoxProxyRule(proxy: trimmed)];
  }
  if (raw is Map) {
    final map = flexMap(raw);
    if (map == null) return const [];
    final looksRule = map.containsKey('url') ||
        map.containsKey('proxy') ||
        map.containsKey('hosts') ||
        map.containsKey('host') ||
        map.containsKey('urls');
    if (looksRule) {
      final proxy = firstNonEmpty([
        flexStr(map['url']),
        flexStr(map['proxy']),
        flexStr(map['address']),
        flexStr(map['server']),
      ]);
      if (proxy.isEmpty) return const [];
      final hosts = _tvBoxPatternList(map['hosts'] ?? map['host']);
      final urls = _tvBoxPatternList(map['urls']);
      return [TvBoxProxyRule(hosts: hosts, urls: urls, proxy: proxy)];
    }
    final out = <TvBoxProxyRule>[];
    for (final entry in map.entries) {
      final host = entry.key.toString().trim();
      final proxy = flexStr(entry.value);
      if (host.isNotEmpty && proxy.isNotEmpty) out.add(TvBoxProxyRule(hosts: [host], proxy: proxy));
    }
    return out;
  }
  if (raw is List) {
    final out = <TvBoxProxyRule>[];
    for (final item in raw) {
      if (item is String) {
        out.addAll(parseTvBoxProxyRules(item));
        continue;
      }
      final map = flexMap(item);
      if (map == null) continue;
      final proxy = firstNonEmpty([
        flexStr(map['url']),
        flexStr(map['proxy']),
        flexStr(map['address']),
        flexStr(map['server']),
      ]);
      if (proxy.isEmpty) continue;
      final hosts = _tvBoxPatternList(map['hosts'] ?? map['host']);
      final urls = _tvBoxPatternList(map['urls']);
      out.add(TvBoxProxyRule(hosts: hosts, urls: urls, proxy: proxy));
    }
    return out;
  }
  return const [];
}

/// Parses root-level `doh`: `[{"name", "url", "ips"}]`, a map, or a
/// single endpoint URL.
List<TvBoxDoh> parseTvBoxDohRules(Object? raw) {
  if (raw == null) return const [];
  if (raw is String) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return const [];
    if (trimmed.startsWith('[') || trimmed.startsWith('{')) {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is List || decoded is Map) return parseTvBoxDohRules(decoded);
      } on FormatException {
        // Fall through to the plain URL form.
      }
    }
    final out = <TvBoxDoh>[];
    for (final part in trimmed.split(RegExp(r'[\n;,]+'))) {
      final value = part.trim();
      final lower = value.toLowerCase();
      if (lower.startsWith('http://') || lower.startsWith('https://')) {
        out.add(TvBoxDoh(url: value));
      }
    }
    return out;
  }
  if (raw is Map) {
    final map = flexMap(raw);
    if (map == null) return const [];
    if (map.containsKey('url') || map.containsKey('server')) {
      return parseTvBoxDohRules([map]);
    }
    final out = <TvBoxDoh>[];
    for (final entry in map.entries) {
      final url = flexStr(entry.value);
      if (url.isNotEmpty) out.add(TvBoxDoh(name: entry.key.toString(), url: url));
    }
    return out;
  }
  if (raw is List) {
    final out = <TvBoxDoh>[];
    for (final item in raw) {
      if (item is String) {
        final value = item.trim();
        if (value.isNotEmpty) out.add(TvBoxDoh(url: value));
        continue;
      }
      final map = flexMap(item);
      if (map == null) continue;
      final url = firstNonEmpty([flexStr(map['url']), flexStr(map['server'])]);
      if (url.isEmpty) continue;
      final ipsRaw = map['ips'] ?? map['ip'];
      final ips = _tvBoxPatternList(ipsRaw);
      out.add(TvBoxDoh(name: flexStr(map['name']), url: url, ips: ips));
    }
    return out;
  }
  return const [];
}

/// Splits `vod_play_from` / `vod_play_url` (`$$$` routes, `#` episodes,
/// `name$url` pairs) into routes.
List<TvBoxPlayRoute> parseTvBoxRoutes(String from, String urls) {
  if (urls.isEmpty) return const [];
  final flags = from.split(r'$$$');
  final parts = urls.split(r'$$$');
  final routes = <TvBoxPlayRoute>[];
  final count = flags.length > parts.length ? flags.length : parts.length;
  for (var i = 0; i < count; i++) {
    var flag = i < flags.length ? flags[i].trim() : '';
    final episodes = i < parts.length ? parseTvBoxEpisodes(parts[i]) : const <TvBoxEpisode>[];
    if (episodes.isEmpty) continue;
    if (flag.isEmpty) {
      flag = from.trim().isEmpty && i == 0 ? '默认线路' : '线路${i + 1}';
    }
    routes.add(TvBoxPlayRoute(flag: flag, episodes: episodes));
  }
  return routes;
}

/// Splits one route's `#`-separated `name$url` episode list.
List<TvBoxEpisode> parseTvBoxEpisodes(String value) {
  final episodes = <TvBoxEpisode>[];
  for (final raw in value.trim().split('#')) {
    final entry = raw.trim();
    if (entry.isEmpty) continue;
    var name = '';
    var url = entry;
    final parts = entry.split(r'$');
    if (parts.length >= 2) {
      name = parts[0].trim();
      url = parts[1].trim();
    }
    if (url.isEmpty) continue;
    if (name.isEmpty) name = '第${episodes.length + 1}集';
    episodes.add(TvBoxEpisode(name: name, url: url, index: episodes.length));
  }
  return episodes;
}

final _directMediaRe = RegExp(
  r'\.(m3u8|mp4|mkv|flv|ts|mov|webm|mpd|avi|rmvb|wmv|m4v)(\?|#|$)|/p/|/proxy/',
  caseSensitive: false,
);

/// Whether [raw] looks like a direct playable media stream rather than
/// an HTML embed or share page.
bool isTvBoxDirectMediaUrl(String raw) => _directMediaRe.hasMatch(raw.trim());

/// Chooses the best initial route: the [wantFlag] route, else a
/// direct-media route whose flag mentions m3u8, else any direct-media
/// route, else the first route with episodes.
int pickTvBoxDefaultRoute(List<TvBoxPlayRoute> routes, {String wantFlag = ''}) {
  if (wantFlag.isNotEmpty) {
    for (var i = 0; i < routes.length; i++) {
      if (routes[i].flag == wantFlag && routes[i].episodes.isNotEmpty) return i;
    }
  }
  var firstDirect = -1;
  var firstNonEmpty = -1;
  for (var i = 0; i < routes.length; i++) {
    if (routes[i].episodes.isEmpty) continue;
    if (firstNonEmpty < 0) firstNonEmpty = i;
    if (isTvBoxDirectMediaUrl(routes[i].episodes.first.url)) {
      if (routes[i].flag.toLowerCase().contains('m3u8')) return i;
      if (firstDirect < 0) firstDirect = i;
    }
  }
  if (firstDirect >= 0) return firstDirect;
  return firstNonEmpty >= 0 ? firstNonEmpty : 0;
}

/// Percent-encodes unsafe bytes (non-ASCII, spaces, controls, stray `%`)
/// in an http(s) URL's path and query; existing escapes stay.
String safeTvBoxMediaUrl(String raw) {
  final value = raw.trim();
  if (!isTvBoxHttpUrl(value)) return value;
  var authorityEnd = value.length;
  final schemeEnd = value.indexOf('://');
  if (schemeEnd >= 0) {
    final rest = value.substring(schemeEnd + 3);
    final cut = rest.indexOf(RegExp('[/?#]'));
    if (cut >= 0) authorityEnd = schemeEnd + 3 + cut;
  }
  var rest = value.substring(authorityEnd);
  var fragment = '';
  final hash = rest.indexOf('#');
  if (hash >= 0) {
    fragment = rest.substring(hash);
    rest = rest.substring(0, hash);
  }
  const digits = '0123456789ABCDEF';
  final buffer = StringBuffer(value.substring(0, authorityEnd));
  final bytes = utf8.encode(rest);
  for (var i = 0; i < bytes.length; i++) {
    final byte = bytes[i];
    final escaped = byte == 0x25 && i + 2 < bytes.length && _isHexDigit(bytes[i + 1]) && _isHexDigit(bytes[i + 2]);
    if (byte > 0x20 && byte < 0x7f && (byte != 0x25 || escaped)) {
      buffer.writeCharCode(byte);
    } else {
      buffer
        ..write('%')
        ..write(digits[byte >> 4])
        ..write(digits[byte & 15]);
    }
  }
  buffer.write(fragment);
  return buffer.toString();
}

bool _isHexDigit(int byte) =>
    (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x66) || (byte >= 0x41 && byte <= 0x46);

/// Strips inline header suffixes (`.../p.jpg@Referer=https://.../
/// @User-Agent=...`, `@Headers={...}`) off a media/image URL, leaving
/// userinfo and CDN `@2x` suffixes untouched.
({String url, Map<String, String> headers}) splitTvBoxInlineHeaders(String raw) {
  final scheme = raw.indexOf('://');
  if (scheme < 0) return (url: raw, headers: const {});
  final pathStart = raw.indexOf('/', scheme + 3);
  if (pathStart < 0) return (url: raw, headers: const {});
  final marks = <({int at, int eq, String key})>[];
  for (var i = pathStart; i < raw.length; i++) {
    if (raw[i] != '@') continue;
    var j = i + 1;
    if (j >= raw.length || !_isHeaderStart(raw.codeUnitAt(j))) continue;
    while (j < raw.length && _isHeaderChar(raw.codeUnitAt(j))) {
      j++;
    }
    if (j < raw.length && raw[j] == '=') {
      marks.add((at: i, eq: j, key: raw.substring(i + 1, j)));
    }
  }
  if (marks.isEmpty) return (url: raw, headers: const {});
  final headers = <String, String>{};
  for (var index = 0; index < marks.length; index++) {
    final mark = marks[index];
    final end = index + 1 < marks.length ? marks[index + 1].at : raw.length;
    final value = raw.substring(mark.eq + 1, end).trim();
    if (value.isEmpty) continue;
    if (mark.key.toLowerCase() == 'headers' && value.startsWith('{')) {
      final parsed = parseTvBoxHeaderValue(value);
      if (parsed.isNotEmpty) {
        headers.addAll({
          for (final e in parsed.entries)
            if (e.value.isNotEmpty) e.key: e.value,
        });
        continue;
      }
    }
    headers[mark.key] = value;
  }
  return (url: raw.substring(0, marks.first.at).trim(), headers: headers);
}

bool _isHeaderStart(int byte) => (byte >= 0x41 && byte <= 0x5a) || (byte >= 0x61 && byte <= 0x7a);

bool _isHeaderChar(int byte) => _isHeaderStart(byte) || (byte >= 0x30 && byte <= 0x39) || byte == 0x2d;

/// Whether [text] is an M3U or TVBox TXT live playlist.
bool isTvBoxLivePlaylist(String text) => _isM3u(text) || text.contains('#genre#');

bool _isM3u(String text) {
  final trimmed = text.trim();
  final firstLine = trimmed.split('\n').first;
  return firstLine.contains('#EXTM3U') || trimmed.startsWith('#EXTINF') || trimmed.contains('\n#EXTINF');
}

/// Whether a live channel URL may be used; remote configs may not point
/// at local files.
bool allowTvBoxLiveChannelUrl(String raw, {required bool allowLocal}) {
  final value = raw.trim();
  if (value.isEmpty || isTvBoxUncPath(value)) return false;
  if (allowLocal) return true;
  final uri = Uri.tryParse(value);
  if (uri == null || uri.scheme.length <= 1 || uri.scheme.toLowerCase() == 'file') return false;
  return true;
}

String? _canonicalLiveHeaderKey(String key) => switch (key.trim().toLowerCase()) {
  'user-agent' || 'ua' || 'http-user-agent' => 'User-Agent',
  'referer' || 'referrer' || 'http-referer' || 'http-referrer' => 'Referer',
  'origin' || 'http-origin' => 'Origin',
  'cookie' || 'http-cookie' => 'Cookie',
  _ => null,
};

Map<String, String> _parseHeaderQuery(String raw) {
  final out = <String, String>{};
  for (final part in raw.split('&')) {
    final eq = part.indexOf('=');
    if (eq < 0) continue;
    final key = _canonicalLiveHeaderKey(part.substring(0, eq));
    var value = part.substring(eq + 1).trim();
    if (value.contains('%') && !RegExp('%(?![0-9a-fA-F]{2})').hasMatch(value)) {
      try {
        value = Uri.decodeComponent(value).trim();
      } on FormatException {
        // Keep the raw value.
      }
    }
    if (key == null || value.isEmpty) continue;
    out[key] = value;
  }
  return out;
}

/// Strips `url|User-Agent=...&Referer=...` pipe-header suffixes.
({String url, Map<String, String> headers}) splitTvBoxPipeHeaders(String raw) {
  final value = raw.trim();
  final pipe = value.indexOf('|');
  if (pipe < 0 || !value.substring(pipe + 1).contains('=')) {
    return (url: value, headers: const {});
  }
  return (url: value.substring(0, pipe).trim(), headers: _parseHeaderQuery(value.substring(pipe + 1)));
}

/// Parses an #EXTM3U or TVBox TXT (`分组,#genre#` / `名称,地址1#地址2`)
/// playlist; [defaults] are copied into each channel's headers.
List<TvBoxLiveChannel> parseTvBoxPlaylist(
  String text, {
  Map<String, String> defaults = const {},
  bool allowLocal = false,
}) {
  final normalized = text.replaceFirst('\ufeff', '').replaceAll('\r\n', '\n');
  return _isM3u(normalized)
      ? _parseM3u(normalized, defaults, allowLocal: allowLocal)
      : _parseLiveTxt(normalized, defaults, allowLocal: allowLocal);
}

final _m3uAttrRe = RegExp(r'([\w-]+)="([^"]*)"');

List<TvBoxLiveChannel> _parseM3u(String text, Map<String, String> defaults, {required bool allowLocal}) {
  final out = <TvBoxLiveChannel>[];
  var playlistDefaults = Map<String, String>.of(defaults);
  var pendingHeaders = <String, String>{};
  TvBoxLiveChannel? current;
  var currentHeaders = <String, String>{};

  void applyHeaders(Map<String, String> headers) {
    if (headers.isEmpty) return;
    if (current != null) {
      currentHeaders = mergeTvBoxHeaders(currentHeaders, headers);
    } else {
      pendingHeaders = mergeTvBoxHeaders(pendingHeaders, headers);
    }
  }

  Map<String, String> attrHeaders(Map<String, String> attrs) => {
    for (final entry in attrs.entries)
      if (_canonicalLiveHeaderKey(entry.key) case final String key)
        if (entry.value.isNotEmpty) key: entry.value,
  };

  for (final rawLine in text.split('\n')) {
    final line = rawLine.trim();
    final upper = line.toUpperCase();
    if (line.isEmpty) continue;
    if (upper.startsWith('#EXTM3U') || (out.isEmpty && current == null && upper.contains('#EXTM3U'))) {
      final attrs = {for (final m in _m3uAttrRe.allMatches(line)) m.group(1)!.toLowerCase(): m.group(2)!.trim()};
      playlistDefaults = mergeTvBoxHeaders(playlistDefaults, attrHeaders(attrs));
    } else if (upper.startsWith('#EXTINF')) {
      currentHeaders = mergeTvBoxHeaders(playlistDefaults, pendingHeaders);
      pendingHeaders = {};
      final matches = _m3uAttrRe.allMatches(line).toList();
      final attrs = {for (final m in matches) m.group(1)!.toLowerCase(): m.group(2)!.trim()};
      currentHeaders = mergeTvBoxHeaders(currentHeaders, attrHeaders(attrs));
      var rest = line;
      if (matches.isNotEmpty) {
        rest = line.substring(matches.last.end);
      } else if (rest.lastIndexOf('"') >= 0) {
        rest = rest.substring(rest.lastIndexOf('"') + 1);
      }
      var name = '';
      final comma = rest.indexOf(',');
      if (comma >= 0) name = rest.substring(comma + 1).trim();
      current = TvBoxLiveChannel(
        name: firstNonEmpty([name, attrs['tvg-name'] ?? '']),
        urls: const [],
        group: attrs['group-title'] ?? '',
        logo: attrs['tvg-logo'] ?? '',
      );
    } else if (upper.startsWith('#EXTGRP:')) {
      if (current != null && current.group.isEmpty) {
        current = TvBoxLiveChannel(
          name: current.name,
          urls: current.urls,
          group: line.substring('#EXTGRP:'.length).trim(),
          logo: current.logo,
        );
      }
    } else if (upper.startsWith('#EXTVLCOPT:')) {
      final opt = line.substring('#EXTVLCOPT:'.length);
      final eq = opt.indexOf('=');
      if (eq >= 0) {
        final key = _canonicalLiveHeaderKey(opt.substring(0, eq));
        final value = opt.substring(eq + 1).trim();
        if (key != null && value.isNotEmpty) applyHeaders({key: value});
      }
    } else if (upper.startsWith('#EXTHTTP:')) {
      final parsed = parseTvBoxHeaderValue(line.substring('#EXTHTTP:'.length).trim());
      applyHeaders({
        for (final entry in parsed.entries)
          if (entry.value.trim().isNotEmpty) _canonicalLiveHeaderKey(entry.key) ?? entry.key: entry.value.trim(),
      });
    } else if (upper.startsWith('#KODIPROP:')) {
      final prop = line.substring('#KODIPROP:'.length);
      final eq = prop.indexOf('=');
      if (eq >= 0) {
        final key = prop.substring(0, eq).trim().toLowerCase();
        if (const {
          'inputstream.adaptive.stream_headers',
          'inputstream.adaptive.manifest_headers',
          'http-headers',
        }.contains(key)) {
          applyHeaders(_parseHeaderQuery(prop.substring(eq + 1)));
        }
      }
    } else if (line.startsWith('#')) {
      continue;
    } else {
      if (current == null) {
        pendingHeaders = {};
        continue;
      }
      final split = splitTvBoxPipeHeaders(line);
      if (allowTvBoxLiveChannelUrl(split.url, allowLocal: allowLocal)) {
        final headers = mergeTvBoxHeaders(currentHeaders, split.headers);
        out.add(
          TvBoxLiveChannel(
            name: current.name.isEmpty ? split.url : current.name,
            urls: [safeTvBoxMediaUrl(split.url)],
            group: current.group,
            logo: current.logo,
            headers: headers,
          ),
        );
      }
      current = null;
      pendingHeaders = {};
    }
  }
  return out;
}

List<TvBoxLiveChannel> _parseLiveTxt(String text, Map<String, String> defaults, {required bool allowLocal}) {
  final out = <TvBoxLiveChannel>[];
  var group = '';
  for (final rawLine in text.split('\n')) {
    final line = rawLine.trim();
    if (line.isEmpty || line.startsWith('//')) continue;
    final comma = line.indexOf(',');
    if (comma < 0) continue;
    final name = line.substring(0, comma).trim();
    final rest = line.substring(comma + 1).trim();
    if (rest == '#genre#') {
      group = name;
      continue;
    }
    final urls = <String>[];
    var headers = Map<String, String>.of(defaults);
    for (var part in rest.split('#')) {
      final dollar = part.indexOf(r'$');
      if (dollar >= 0) part = part.substring(0, dollar);
      final split = splitTvBoxPipeHeaders(part);
      final url = split.url.trim();
      if (url.isNotEmpty && allowTvBoxLiveChannelUrl(url, allowLocal: allowLocal)) {
        urls.add(safeTvBoxMediaUrl(url));
        headers = mergeTvBoxHeaders(headers, split.headers);
      }
    }
    if (name.isEmpty || urls.isEmpty) continue;
    out.add(TvBoxLiveChannel(name: name, urls: urls, group: group, headers: headers));
  }
  return out;
}

/// Groups channels in first-seen order, merging same-name channels in a
/// group into one entry with deduplicated URLs.
List<TvBoxLiveGroup> groupTvBoxChannels(List<TvBoxLiveChannel> channels) {
  final groupNames = <String>[];
  final grouped = <List<TvBoxLiveChannel>>[];
  final groupIndex = <String, int>{};
  final channelIndex = <String, int>{};
  for (final channel in channels) {
    final groupName = firstNonEmpty([channel.group, '未分组']);
    final gi = groupIndex.putIfAbsent(groupName, () {
      groupNames.add(groupName);
      grouped.add([]);
      return groupNames.length - 1;
    });
    final key = '$groupName\x00${channel.name}';
    final existingIndex = channelIndex[key];
    if (existingIndex == null) {
      channelIndex[key] = grouped[gi].length;
      grouped[gi].add(
        TvBoxLiveChannel(
          name: channel.name,
          urls: _appendUnique(const [], channel.urls),
          group: groupName,
          logo: channel.logo,
          headers: channel.headers,
        ),
      );
    } else {
      final existing = grouped[gi][existingIndex];
      grouped[gi][existingIndex] = TvBoxLiveChannel(
        name: existing.name,
        urls: _appendUnique(existing.urls, channel.urls),
        group: existing.group,
        logo: existing.logo.isEmpty ? channel.logo : existing.logo,
        headers: existing.headers.isEmpty ? channel.headers : existing.headers,
      );
    }
  }
  return [for (var i = 0; i < groupNames.length; i++) TvBoxLiveGroup(name: groupNames[i], channels: grouped[i])];
}

List<String> _appendUnique(List<String> base, List<String> values) {
  final out = List<String>.of(base);
  for (final value in values) {
    if (value.isNotEmpty && !out.contains(value)) out.add(value);
  }
  return out;
}
