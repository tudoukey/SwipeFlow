import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:meta/meta.dart';
import 'package:vod_tvbox/src/client.dart' show TvBoxErrorKind, TvBoxException;
import 'package:vod_tvbox/src/crypto.dart';
import 'package:vod_tvbox/src/flex.dart';
import 'package:vod_tvbox/src/models.dart';
import 'package:vod_tvbox/src/protocol.dart';

/// Reads the saved cookie (or Authorization for 139) of [provider]; empty
/// when the user has not configured it.
typedef TvBoxCookieGetter = String Function(TvBoxCloudProvider provider);

/// Persists a rotated cookie of [provider] right away.
typedef TvBoxCookieSetter = Future<void> Function(TvBoxCloudProvider provider, String newCookie);

/// One HTTP exchange of the cloud drive resolver; same shape as
/// `TvBoxTransport`, injectable for tests.
typedef TvBoxCloudTransport =
    Future<({int status, Map<String, String> headers, String body, Uri finalUri})> Function(
      String method,
      Uri uri,
      Map<String, String> headers,
      String? body,
    );

/// The cloud drives whose share links can be expanded and played (6.2.1+6039).
enum TvBoxCloudProvider {
  /// Quark cloud drive (`pan.quark.cn/s/...`).
  quark,

  /// UC cloud drive (`drive.uc.cn/s/...`).
  uc,

  /// Baidu cloud drive (`pan.baidu.com/s/...`).
  baidu,

  /// China Mobile cloud drive (`yun.139.com/shareweb/#/w/i/...`).
  mobile139,
}

/// A share link of one cloud drive, with its extraction code when present.
@immutable
final class TvBoxCloudShare {
  /// Creates a share reference.
  const new({required this.provider, required this.shareId, this.passcode = '', this.rawUrl = ''});

  /// Owning drive.
  final TvBoxCloudProvider provider;

  /// Drive-specific share id: Quark/UC `pwd_id`, Baidu `/s/` segment as
  /// written (with its leading prefix), 139 `linkID`.
  final String shareId;

  /// Extraction code (`pwd`), empty for public shares.
  final String passcode;

  /// The original link text.
  final String rawUrl;
}

/// One video file listed inside a cloud share.
@immutable
final class TvBoxCloudEpisode {
  /// Creates an episode.
  const new({
    required this.name,
    required this.index,
    required this.fileId,
    this.fileToken = '',
    this.fileName = '',
    this.path = '',
    this.parentPath = '',
    this.size = 0,
  });

  /// Display name (file name without the video extension).
  final String name;

  /// Zero-based position in the natural-sorted list.
  final int index;

  /// Quark/UC `fid`, Baidu `fs_id`, 139 content/co id.
  final String fileId;

  /// Quark/UC `share_fid_token` needed by save.
  final String fileToken;

  /// Original file name on the drive.
  final String fileName;

  /// Drive path (Baidu share path, 139 `path`).
  final String path;

  /// Parent directory path or id.
  final String parentPath;

  /// File size in bytes when reported.
  final int size;
}

/// A synthetic play URL decoded back into a share and one episode.
@immutable
final class TvBoxCloudEpisodeRef {
  /// Creates a reference.
  const new({required this.share, required this.episode});

  /// The share the episode belongs to.
  final TvBoxCloudShare share;

  /// The selected episode.
  final TvBoxCloudEpisode episode;
}

/// A cloud share link found in [rawUrl].
///
/// Accepts bare links, links inside share text (`提取码：abcd`,
/// `访问码: abcd`, `?pwd=abcd`), local-proxy wrapped links and `push_agent`
/// style links carrying the share URL or its id in query parameters.
TvBoxCloudShare? detectCloudShare(String rawUrl) {
  final text = rawUrl.trim();
  if (text.isEmpty) return null;
  final unwrapped = unwrapTvBoxLocalProxyUrl(text);
  final found = _detectCloudText(unwrapped, 0);
  if (found != null) return found;
  if (unwrapped != text) return _detectCloudText(text, 0);
  return null;
}

/// Whether [url] is a synthetic cloud episode URL made by
/// [encodeTvBoxCloudEpisodeUrl].
bool isTvBoxCloudEpisodeUrl(String url) => url.trim().startsWith('tvboxcloud://');

/// Packs [share] and [episode] into one play URL that survives the TVBox
/// episode list unchanged.
String encodeTvBoxCloudEpisodeUrl(TvBoxCloudShare share, TvBoxCloudEpisode episode) {
  final payload = <String, Object?>{
    'p': share.provider.name,
    'id': share.shareId,
    'pw': share.passcode,
    'fid': episode.fileId,
    'tok': episode.fileToken,
    'n': episode.name,
    'fn': episode.fileName,
    'path': episode.path,
    'dir': episode.parentPath,
    'sz': episode.size,
    'i': episode.index,
  };
  final encoded = base64Url.encode(utf8.encode(jsonEncode(payload))).replaceAll('=', '');
  return 'tvboxcloud://play?d=$encoded';
}

/// Decodes a synthetic cloud episode URL; null for any other URL.
TvBoxCloudEpisodeRef? parseTvBoxCloudEpisodeUrl(String rawUrl) {
  final text = rawUrl.trim();
  if (!isTvBoxCloudEpisodeUrl(text)) return null;
  final uri = Uri.tryParse(text);
  final data = uri?.queryParameters['d'];
  if (data == null || data.isEmpty) return null;
  final bytes = decodeBase64Loose(data);
  if (bytes == null) return null;
  final Object? decoded;
  try {
    decoded = jsonDecode(utf8.decode(bytes, allowMalformed: true));
  } on FormatException {
    return null;
  }
  final map = flexMap(decoded);
  if (map == null) return null;
  final provider = _providerByName(flexStr(map['p']));
  final shareId = flexStr(map['id']);
  if (provider == null || shareId.isEmpty) return null;
  final share = TvBoxCloudShare(provider: provider, shareId: shareId, passcode: flexStr(map['pw']));
  final episode = TvBoxCloudEpisode(
    name: flexStr(map['n']),
    index: flexInt(map['i']),
    fileId: flexStr(map['fid']),
    fileToken: flexStr(map['tok']),
    fileName: flexStr(map['fn']),
    path: flexStr(map['path']),
    parentPath: flexStr(map['dir']),
    size: flexInt(map['sz']),
  );
  return TvBoxCloudEpisodeRef(share: share, episode: episode);
}

/// Pure Dart resolver for Quark, UC, Baidu and China Mobile cloud drive share
/// links: expands a share into its video list and turns one episode into a
/// playable stream with the headers the drive needs.
///
/// Quark and UC responses may carry a new `__puus` in `set-cookie`; the
/// resolver replaces it in the saved cookie and reports it through
/// [onCookieUpdated] so the next subscription or restart uses the new one.
final class TvBoxCloudDriveResolver {
  /// Creates a resolver reading credentials through [cookie] and persisting
  /// rotated cookies through [onCookieUpdated].
  new({
    required TvBoxCookieGetter cookie,
    required TvBoxCookieSetter onCookieUpdated,
    TvBoxCloudTransport? transport,
  }) : _cookie = cookie,
       _onCookieUpdated = onCookieUpdated,
       _transport = transport;

  final TvBoxCookieGetter _cookie;
  final TvBoxCookieSetter _onCookieUpdated;
  final TvBoxCloudTransport? _transport;

  final Map<TvBoxCloudProvider, String> _latestCookie = {};
  final Map<String, ({String stoken, DateTime at})> _stokenCache = {};
  final Map<String, _BaiduShareInfo> _baiduShareCache = {};

  static const int _maxFiles = 200;
  static const int _tempKeep = 3;
  static const String _tempDirName = '刷流临时';

  static const String _quarkBase = 'https://drive-pc.quark.cn/1/clouddrive';
  static const String _ucBase = 'https://pc-api.uc.cn/1/clouddrive';
  static const String _quarkReferer = 'https://pan.quark.cn/';
  static const String _ucReferer = 'https://drive.uc.cn/';
  static const String _quarkUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) '
      'quark-cloud-drive/2.5.20 Chrome/100.0.4896.160 Electron/18.3.5.4-b478491100 Safari/537.36 Channel/pckk_other_ch';
  static const String _ucUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) '
      'uc-cloud-drive/2.5.20 Chrome/100.0.4896.160 Electron/18.3.5.4-b478491100 Safari/537.36 Channel/pckk_other_ch';
  static const String _baiduUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) '
      'Chrome/120.0.0.0 Safari/537.36';
  static const String _baiduPlayUa = 'netdisk;P2SP;3.0.10.22';
  static const String _yun139Base = 'https://share-kd-njs.yun.139.com/yun-share/richlifeApp/devapp/IOutLink';
  static const String _yun139Ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) '
      'Chrome/120.0.0.0 Safari/537.36';

  static const Set<String> _videoExtensions = {
    'mp4',
    'mkv',
    'avi',
    'flv',
    'ts',
    'mov',
    'wmv',
    'rmvb',
    'webm',
    'm3u8',
  };

  /// Lists the video files under [share], natural-sorted by name, at most
  /// [_maxFiles].
  Future<List<TvBoxCloudEpisode>> listEpisodes(TvBoxCloudShare share) async {
    switch (share.provider) {
      case TvBoxCloudProvider.quark:
        return _listPan(share, TvBoxCloudProvider.quark);
      case TvBoxCloudProvider.uc:
        return _listPan(share, TvBoxCloudProvider.uc);
      case TvBoxCloudProvider.baidu:
        return _listBaidu(share);
      case TvBoxCloudProvider.mobile139:
        return _listMobile139(share);
    }
  }

  /// Resolves [episode] of [share] to a playable stream (saving it into the
  /// drive's 「刷流临时」 folder when the drive requires that).
  Future<TvBoxPlayResult> playEpisode(TvBoxCloudShare share, TvBoxCloudEpisode episode) async {
    switch (share.provider) {
      case TvBoxCloudProvider.quark:
        return _playPan(share, episode, TvBoxCloudProvider.quark);
      case TvBoxCloudProvider.uc:
        return _playPan(share, episode, TvBoxCloudProvider.uc);
      case TvBoxCloudProvider.baidu:
        return _playBaidu(share, episode);
      case TvBoxCloudProvider.mobile139:
        return _playMobile139(share, episode);
    }
  }

  /// Lists [share] and plays its first video file.
  Future<TvBoxPlayResult> playShare(TvBoxCloudShare share) async {
    final episodes = await listEpisodes(share);
    if (episodes.isEmpty) {
      throw const TvBoxException(TvBoxErrorKind.noPlayableUrl, '分享链接中没有找到可播放的视频文件');
    }
    return playEpisode(share, episodes.first);
  }

  // ---------------------------------------------------------------- shared

  String _cloudCookiePrompt(TvBoxCloudProvider provider) => switch (provider) {
    TvBoxCloudProvider.quark => '请先在设置 → 网盘账号中填写夸克网盘 Cookie',
    TvBoxCloudProvider.uc => '请先在设置 → 网盘账号中填写 UC 网盘 Cookie',
    TvBoxCloudProvider.baidu => '请先在设置 → 网盘账号中填写百度网盘 Cookie（含 BDUSS）',
    TvBoxCloudProvider.mobile139 => '请先在设置 → 网盘账号中填写移动云盘 Authorization 或 Cookie',
  };

  Never _throwCookie(TvBoxCloudProvider provider, [String detail = '']) {
    final prompt = _cloudCookiePrompt(provider);
    throw TvBoxException(TvBoxErrorKind.http, detail.isEmpty ? prompt : '$prompt（$detail）');
  }

  String _currentCookie(TvBoxCloudProvider provider) => _latestCookie[provider] ?? _cookie(provider).trim();

  Future<void> _rotatePuus(TvBoxCloudProvider provider, Map<String, String> headers, String sentCookie) async {
    if (provider != TvBoxCloudProvider.quark && provider != TvBoxCloudProvider.uc) return;
    final setCookie = headers['set-cookie'] ?? headers['Set-Cookie'] ?? '';
    if (setCookie.isEmpty) return;
    String? next;
    for (final line in setCookie.split('\n')) {
      final match = RegExp(r'(?:^|[;,\s])\s*__puus=([^;\s,]+)').firstMatch(line);
      if (match != null) next = match.group(1);
    }
    if (next == null || next.isEmpty) return;
    final current = _latestCookie[provider] ?? sentCookie;
    final old = RegExp(r'(?:^|;\s*)__puus=([^;]*)').firstMatch(current)?.group(1) ?? '';
    if (old == next) return;
    final updated = _replaceCookieValue(current, '__puus', next);
    _latestCookie[provider] = updated;
    try {
      await _onCookieUpdated(provider, updated);
    } on Object {
      // Persisting the rotated cookie is best effort; the current playback
      // still uses the value in memory.
    }
  }

  String _replaceCookieValue(String cookie, String name, String value) {
    final re = RegExp('(^|;\\s*)${RegExp.escape(name)}=[^;]*');
    final trimmed = cookie.trim();
    if (re.hasMatch(trimmed)) {
      return trimmed.replaceFirstMapped(re, (match) => '${match.group(1)}$name=$value');
    }
    return trimmed.isEmpty ? '$name=$value' : '$trimmed; $name=$value';
  }

  Future<({int status, Map<String, String> headers, String body})> _send(
    String method,
    Uri uri,
    Map<String, String> headers, {
    String? body,
    TvBoxCloudProvider? rotate,
    String? sentCookie,
  }) async {
    final transport = _transport;
    final ({int status, Map<String, String> headers, String body, Uri finalUri}) result;
    if (transport != null) {
      result = await transport(method, uri, headers, body);
    } else {
      result = await _ioRequest(method, uri, headers, body);
    }
    if (rotate != null) await _rotatePuus(rotate, result.headers, sentCookie ?? '');
    return (status: result.status, headers: result.headers, body: result.body);
  }

  static Future<({int status, Map<String, String> headers, String body, Uri finalUri})> _ioRequest(
    String method,
    Uri uri,
    Map<String, String> headers,
    String? body,
  ) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15)
      ..badCertificateCallback = (_, __, ___) => true;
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
      return (
        status: response.statusCode,
        headers: responseHeaders,
        body: utf8.decode(collected, allowMalformed: true),
        finalUri: uri,
      );
    } finally {
      client.close(force: true);
    }
  }

  Object? _tryJson(String text) {
    final trimmed = text.replaceFirst('\ufeff', '').trim();
    if (trimmed.isEmpty) return null;
    try {
      return jsonDecode(trimmed);
    } on FormatException {
      // Try the outermost object slice below.
    }
    final start = trimmed.indexOf('{');
    final end = trimmed.lastIndexOf('}');
    if (start >= 0 && end > start) {
      try {
        return jsonDecode(trimmed.substring(start, end + 1));
      } on FormatException {
        return null;
      }
    }
    return null;
  }

  List<TvBoxCloudEpisode> _finishEpisodes(List<_CloudFile> files) {
    final sorted = [...files]..sort((a, b) => _naturalCompare(a.fileName, b.fileName));
    final limited = sorted.length > _maxFiles ? sorted.sublist(0, _maxFiles) : sorted;
    return [
      for (var i = 0; i < limited.length; i++)
        TvBoxCloudEpisode(
          name: _displayName(limited[i].fileName),
          index: i,
          fileId: limited[i].fileId,
          fileToken: limited[i].fileToken,
          fileName: limited[i].fileName,
          path: limited[i].path,
          parentPath: limited[i].parentPath,
          size: limited[i].size,
        ),
    ];
  }

  bool _isVideoFile(String name) {
    final dot = name.lastIndexOf('.');
    if (dot < 0 || dot == name.length - 1) return false;
    return _videoExtensions.contains(name.substring(dot + 1).toLowerCase());
  }

  String _displayName(String fileName) {
    final dot = fileName.lastIndexOf('.');
    if (dot > 0 && _videoExtensions.contains(fileName.substring(dot + 1).toLowerCase())) {
      return fileName.substring(0, dot);
    }
    return fileName;
  }

  String _joinPath(String dir, String name) {
    if (dir.isEmpty || dir == '/') return '/$name';
    if (dir.endsWith('/')) return '$dir$name';
    return '$dir/$name';
  }

  int _naturalCompare(String a, String b) {
    final left = a.toLowerCase();
    final right = b.toLowerCase();
    var i = 0;
    var j = 0;
    while (i < left.length && j < right.length) {
      final lc = left.codeUnitAt(i);
      final rc = right.codeUnitAt(j);
      final lDigit = lc >= 48 && lc <= 57;
      final rDigit = rc >= 48 && rc <= 57;
      if (lDigit && rDigit) {
        var iEnd = i;
        while (iEnd < left.length) {
          final c = left.codeUnitAt(iEnd);
          if (c < 48 || c > 57) break;
          iEnd++;
        }
        var jEnd = j;
        while (jEnd < right.length) {
          final c = right.codeUnitAt(jEnd);
          if (c < 48 || c > 57) break;
          jEnd++;
        }
        final ln = int.tryParse(left.substring(i, iEnd)) ?? 0;
        final rn = int.tryParse(right.substring(j, jEnd)) ?? 0;
        if (ln != rn) return ln.compareTo(rn);
        i = iEnd;
        j = jEnd;
        continue;
      }
      if (lc != rc) return lc.compareTo(rc);
      i++;
      j++;
    }
    return (left.length - i).compareTo(right.length - j);
  }

  // ------------------------------------------------------------ Quark / UC

  String _panBase(TvBoxCloudProvider provider) => provider == TvBoxCloudProvider.quark ? _quarkBase : _ucBase;

  String _panPr(TvBoxCloudProvider provider) => provider == TvBoxCloudProvider.quark ? 'ucpro' : 'UCBrowser';

  String _panReferer(TvBoxCloudProvider provider) => provider == TvBoxCloudProvider.quark ? _quarkReferer : _ucReferer;

  String _panUa(TvBoxCloudProvider provider) => provider == TvBoxCloudProvider.quark ? _quarkUa : _ucUa;

  Map<String, String> _panHeaders(TvBoxCloudProvider provider, String cookie) => {
    'Cookie': cookie,
    'Referer': _panReferer(provider),
    'Origin': provider == TvBoxCloudProvider.quark ? 'https://pan.quark.cn' : 'https://drive.uc.cn',
    'User-Agent': _panUa(provider),
    'Accept': 'application/json, text/plain, */*',
  };

  Uri _panUri(TvBoxCloudProvider provider, String path, [Map<String, String> params = const {}]) {
    final base = Uri.parse('${_panBase(provider)}$path');
    return base.replace(
      queryParameters: {'pr': _panPr(provider), 'fr': 'pc', ...base.queryParameters, ...params},
    );
  }

  String _requirePanCookie(TvBoxCloudProvider provider) {
    final cookie = _currentCookie(provider);
    if (cookie.isEmpty) _throwCookie(provider);
    return cookie;
  }

  Future<Map<String, Object?>> _panJson(
    TvBoxCloudProvider provider,
    String method,
    String path, {
    Map<String, String> params = const {},
    Object? json,
  }) async {
    final cookie = _currentCookie(provider);
    if (cookie.isEmpty) _throwCookie(provider);
    final uri = _panUri(provider, path, params);
    final headers = _panHeaders(provider, cookie);
    String? body;
    if (json != null) {
      headers['Content-Type'] = 'application/json;charset=UTF-8';
      body = jsonEncode(json);
    }
    final response = await _send(method, uri, headers, body: body, rotate: provider, sentCookie: cookie);
    if (response.status == 401) _throwCookie(provider);
    final decoded = _tryJson(response.body);
    final root = flexMap(decoded);
    if (root == null) {
      if (response.status >= 400) {
        throw TvBoxException(TvBoxErrorKind.http, '网盘接口请求失败（HTTP ${response.status}）');
      }
      throw const TvBoxException(TvBoxErrorKind.invalidResponse, '网盘接口返回的数据无法识别');
    }
    final status = flexInt(root['status']);
    final code = flexInt(root['code']);
    final message = flexStr(root['message']);
    if (response.status == 401 || code == 31001 || status == 401) _throwCookie(provider, message);
    if (code == 41008 || code == 41011 || code == 41004) {
      throw TvBoxException(
        TvBoxErrorKind.invalidResponse,
        message.isEmpty ? '分享链接已失效或提取码错误' : '分享链接无法访问：$message',
      );
    }
    if (response.status >= 400 ||
        (status != 0 && status != 200 && status != 201) ||
        (code != 0 && code != 200)) {
      throw TvBoxException(
        TvBoxErrorKind.http,
        message.isEmpty ? '网盘接口请求失败（${response.status}）' : message,
      );
    }
    return root;
  }

  Future<String> _panStoken(TvBoxCloudShare share, TvBoxCloudProvider provider) async {
    final key = '${provider.name}|${share.shareId}|${share.passcode}';
    final cached = _stokenCache[key];
    if (cached != null && DateTime.now().difference(cached.at) < const Duration(minutes: 10)) {
      return cached.stoken;
    }
    final root = await _panJson(
      provider,
      'POST',
      '/share/sharepage/token',
      json: {'pwd_id': share.shareId, 'passcode': share.passcode},
    );
    final stoken = flexStr(flexMap(root['data'])?['stoken']);
    if (stoken.isEmpty) {
      throw const TvBoxException(TvBoxErrorKind.invalidResponse, '获取分享令牌失败，请检查分享链接与提取码');
    }
    _stokenCache[key] = (stoken: stoken, at: DateTime.now());
    return stoken;
  }

  Future<List<TvBoxCloudEpisode>> _listPan(TvBoxCloudShare share, TvBoxCloudProvider provider) async {
    _requirePanCookie(provider);
    final stoken = await _panStoken(share, provider);
    final out = <_CloudFile>[];
    await _walkPan(provider, share.shareId, stoken, '0', 0, out);
    return _finishEpisodes(out);
  }

  Future<void> _walkPan(
    TvBoxCloudProvider provider,
    String pwdId,
    String stoken,
    String pdirFid,
    int depth,
    List<_CloudFile> out,
  ) async {
    if (out.length >= _maxFiles || depth > 3) return;
    var page = 1;
    while (out.length < _maxFiles) {
      final root = await _panJson(
        provider,
        'GET',
        '/share/sharepage/detail',
        params: {
          'pwd_id': pwdId,
          'stoken': stoken,
          'pdir_fid': pdirFid,
          'force': '0',
          '_page': '$page',
          '_size': '100',
          '_fetch_banner': '0',
          '_fetch_share': '0',
          '_fetch_total': '1',
          '_sort': 'file_type:asc,file_name:asc',
        },
      );
      final data = flexMap(root['data']);
      final list = flexList(data?['list']);
      final meta = flexMap(root['metadata']);
      final total = flexInt(meta?['_total']);
      final pageSize = flexInt(meta?['_size']);
      for (final raw in list) {
        final item = flexMap(raw);
        if (item == null) continue;
        final name = flexStr(item['file_name']);
        final fid = flexStr(item['fid']);
        if (fid.isEmpty) continue;
        final isDir = flexBool(item['dir']) || flexInt(item['file_type']) == 1;
        if (isDir) {
          if (depth < 3) await _walkPan(provider, pwdId, stoken, fid, depth + 1, out);
          continue;
        }
        if (!_isVideoFile(name)) continue;
        out.add(
          _CloudFile(
            fileName: name,
            fileId: fid,
            fileToken: flexStr(item['share_fid_token']),
            parentPath: pdirFid,
            size: flexInt(item['size']),
          ),
        );
        if (out.length >= _maxFiles) break;
      }
      final size = pageSize > 0 ? pageSize : 100;
      if (list.length < size || (total > 0 && page * size >= total)) break;
      page++;
      if (page > 20) break;
    }
  }

  Future<String> _ensurePanTempDir(TvBoxCloudProvider provider) async {
    final listed = await _listPanDir(provider, '0');
    for (final item in listed) {
      final name = flexStr(item['file_name']);
      final isDir = flexBool(item['dir']) || flexInt(item['file_type']) == 1;
      if (name == _tempDirName && isDir) {
        final fid = flexStr(item['fid']);
        if (fid.isNotEmpty) return fid;
      }
    }
    final created = await _panJson(
      provider,
      'POST',
      '/file',
      json: {'pdir_fid': '0', 'file_name': _tempDirName, 'dir_path': '', 'dir_init_lock': false},
    );
    final fid = flexStr(flexMap(created['data'])?['fid']);
    if (fid.isEmpty) {
      throw const TvBoxException(TvBoxErrorKind.invalidResponse, '创建「刷流临时」目录失败');
    }
    return fid;
  }

  Future<List<Map<String, Object?>>> _listPanDir(TvBoxCloudProvider provider, String pdirFid) async {
    final root = await _panJson(
      provider,
      'POST',
      '/file/sort',
      json: {
        'pdir_fid': pdirFid,
        '_page': 1,
        '_size': 100,
        '_fetch_total': 1,
        '_sort': 'file_type:asc,updated_at:desc',
        'file_type': 0,
        '_fetch_sub_dirs': 0,
        'hide_folder': 1,
      },
    );
    return [
      for (final raw in flexList(flexMap(root['data'])?['list']))
        if (flexMap(raw) case final Map<String, Object?> item) item,
    ];
  }

  Future<String> _pollPanTask(TvBoxCloudProvider provider, String taskId) async {
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    var retry = 0;
    while (DateTime.now().isBefore(deadline)) {
      final root = await _panJson(
        provider,
        'GET',
        '/task',
        params: {'task_id': taskId, 'retry_index': '$retry'},
      );
      final data = flexMap(root['data']);
      final status = flexInt(data?['status']);
      if (status == 2) {
        final saveAs = flexMap(data?['save_as']);
        for (final raw in flexList(saveAs?['save_as_top_fids'])) {
          final fid = flexStr(raw);
          if (fid.isNotEmpty) return fid;
        }
        return '';
      }
      if (status == 3) {
        final message = flexStr(data?['message']);
        throw TvBoxException(
          TvBoxErrorKind.noPlayableUrl,
          message.isEmpty ? '网盘转存任务失败' : '网盘转存任务失败：$message',
        );
      }
      retry++;
      await Future<void>.delayed(const Duration(milliseconds: 600));
    }
    return '';
  }

  Future<void> _cleanupPanTempDir(TvBoxCloudProvider provider, String tempFid, String keepFid) async {
    try {
      final items = await _listPanDir(provider, tempFid);
      final files = [
        for (final item in items)
          if (!(flexBool(item['dir']) || flexInt(item['file_type']) == 1)) item,
      ]..sort((a, b) => _panTouchedAt(b).compareTo(_panTouchedAt(a)));
      final keep = <String>{keepFid};
      for (final item in files) {
        if (keep.length >= _tempKeep) break;
        final fid = flexStr(item['fid']);
        if (fid.isNotEmpty) keep.add(fid);
      }
      final remove = [
        for (final item in files)
          if (!keep.contains(flexStr(item['fid']))) flexStr(item['fid']),
      ].where((fid) => fid.isNotEmpty).toList();
      if (remove.isEmpty) return;
      await _panJson(
        provider,
        'POST',
        '/file/delete',
        json: {'fid_list': remove, 'dir_path': '', 'file_type': 0, 'exclude_fids': <String>[]},
      );
    } on Object {
      // Cleaning old temporary files must never block playback.
    }
  }

  int _panTouchedAt(Map<String, Object?> item) {
    final updated = flexInt(item['updated_at']);
    final created = flexInt(item['created_at']);
    final legacy = flexInt(item['l_created_at']);
    var newest = updated;
    if (created > newest) newest = created;
    if (legacy > newest) newest = legacy;
    return newest;
  }

  Future<TvBoxPlayResult> _playPan(
    TvBoxCloudShare share,
    TvBoxCloudEpisode episode,
    TvBoxCloudProvider provider,
  ) async {
    _requirePanCookie(provider);
    final stoken = await _panStoken(share, provider);
    final tempFid = await _ensurePanTempDir(provider);
    final saveRoot = await _panJson(
      provider,
      'POST',
      '/share/sharepage/save',
      params: const {'entry': 'update_share'},
      json: {
        'fid_list': [episode.fileId],
        'fid_token_list': [episode.fileToken],
        'to_pdir_fid': tempFid,
        'pwd_id': share.shareId,
        'stoken': stoken,
        'pdir_fid': '0',
        'scene': 'link',
      },
    );
    final taskId = flexStr(flexMap(saveRoot['data'])?['task_id']);
    var newFid = taskId.isEmpty ? '' : await _pollPanTask(provider, taskId);
    if (newFid.isEmpty) {
      final listed = await _listPanDir(provider, tempFid);
      for (final item in listed) {
        if (flexStr(item['file_name']) == episode.fileName) {
          newFid = flexStr(item['fid']);
          break;
        }
      }
      if (newFid.isEmpty && listed.isNotEmpty) newFid = flexStr(listed.first['fid']);
    }
    if (newFid.isEmpty) {
      throw const TvBoxException(TvBoxErrorKind.noPlayableUrl, '转存到网盘失败，未拿到文件');
    }
    await _cleanupPanTempDir(provider, tempFid, newFid);
    return _panStreams(provider, newFid, episode.fileName);
  }

  Future<TvBoxPlayResult> _panStreams(TvBoxCloudProvider provider, String fid, String fileName) async {
    var downloadUrl = '';
    try {
      final root = await _panJson(provider, 'POST', '/file/download', json: {'fids': [fid]});
      final data = root['data'];
      if (data is List) {
        for (final raw in data) {
          final item = flexMap(raw);
          if (item == null) continue;
          final url = flexStr(item['download_url']);
          if (url.isNotEmpty) {
            downloadUrl = url;
            break;
          }
        }
      } else {
        final item = flexMap(data);
        if (item != null) {
          for (final key in const ['download_url', 'url']) {
            final url = flexStr(item[key]);
            if (url.isNotEmpty) {
              downloadUrl = url;
              break;
            }
          }
        }
      }
    } on Object {
      // Fall through to the play API below.
    }

    final playUrls = <String, String>{};
    try {
      final root = await _panJson(
        provider,
        'POST',
        '/file/v2/play',
        json: {'fid': fid, 'resolutions': 'normal,low,high,super,2k,4k', 'supports': 'fmp4,m3u8'},
      );
      final data = flexMap(root['data']);
      final videoList = flexMap(data?['video_list']);
      Map<String, Object?>? qualities;
      if (videoList != null) {
        final byFid = flexMap(videoList[fid]);
        if (byFid != null) {
          qualities = byFid;
        } else if (videoList.isNotEmpty) {
          qualities = flexMap(videoList.values.first) ?? videoList;
        }
      }
      if (qualities != null) {
        for (final entry in qualities.entries) {
          final resolution = '${entry.key}'.toLowerCase();
          final nested = flexMap(entry.value);
          final url = nested != null ? flexStr(nested['url']) : flexStr(entry.value);
          if (url.isNotEmpty) playUrls[resolution] = url;
        }
      }
    } on Object {
      // The download URL alone is enough to play.
    }

    final streams = <TvBoxPlayStream>[];
    final seen = <String>{};
    void addStream(String label, String url) {
      if (url.isEmpty || !seen.add(url)) return;
      streams.add(TvBoxPlayStream(label: label, url: url));
    }

    if (downloadUrl.isNotEmpty) addStream('原画', downloadUrl);
    const ordered = [
      ('4k', '原画'),
      ('2k', '2K'),
      ('super', '超清'),
      ('high', '高清'),
      ('normal', '流畅'),
      ('low', '流畅'),
    ];
    for (final (resolution, label) in ordered) {
      final url = playUrls[resolution];
      if (url != null) addStream(label, url);
    }
    for (final entry in playUrls.entries) {
      if (const {'4k', '2k', 'super', 'high', 'normal', 'low'}.contains(entry.key)) continue;
      addStream(entry.key, entry.value);
    }
    if (streams.isEmpty) {
      throw TvBoxException(
        TvBoxErrorKind.noPlayableUrl,
        '没有拿到「$fileName」的网盘播放地址，请稍后重试',
      );
    }
    final cookie = _currentCookie(provider);
    return TvBoxPlayResult(
      url: streams.first.url,
      streams: streams,
      headers: {'Cookie': cookie, 'Referer': _panReferer(provider), 'User-Agent': _panUa(provider)},
      parse: false,
    );
  }

  // ---------------------------------------------------------------- Baidu

  String _baiduSurl(TvBoxCloudShare share) {
    final id = share.shareId;
    if (id.length > 1 && id.startsWith('1')) return id.substring(1);
    if (id.length == 23) return id.substring(1);
    return id;
  }

  String _requireBaiduCookie() {
    var cookie = _currentCookie(TvBoxCloudProvider.baidu);
    if (cookie.toLowerCase().startsWith('cookie:')) cookie = cookie.substring('cookie:'.length).trim();
    if (cookie.isEmpty || !cookie.toUpperCase().contains('BDUSS')) {
      _throwCookie(TvBoxCloudProvider.baidu);
    }
    return cookie;
  }

  String _withBdclnd(String cookie, String randsk) {
    if (randsk.isEmpty) return cookie;
    final value = Uri.encodeQueryComponent(randsk);
    final re = RegExp(r'(^|;\s*)BDCLND=[^;]*');
    if (re.hasMatch(cookie)) {
      return cookie.replaceFirstMapped(re, (match) => '${match.group(1)}BDCLND=$value');
    }
    return '$cookie; BDCLND=$value';
  }

  Map<String, String> _baiduHeaders(String cookie, {String referer = 'https://pan.baidu.com/'}) => {
    'Cookie': cookie,
    'Referer': referer,
    'User-Agent': _baiduUa,
    'Accept': 'application/json, text/plain, */*',
  };

  Map<String, Object?>? _baiduJson(String body) => flexMap(_tryJson(body));

  Never _throwBaiduErrno(int errno, [String message = '']) {
    if (errno == -6 || errno == 111 || errno == 115) _throwCookie(TvBoxCloudProvider.baidu, message);
    if (errno == -9 || errno == -12 || errno == 2) {
      throw const TvBoxException(TvBoxErrorKind.invalidResponse, '百度分享需要提取码或已失效');
    }
    if (errno == -62 || errno == -63 || errno == -19) {
      throw const TvBoxException(TvBoxErrorKind.invalidResponse, '百度分享需要输入验证码，请在浏览器打开一次该分享后重试');
    }
    throw TvBoxException(
      TvBoxErrorKind.http,
      message.isEmpty ? '百度网盘请求失败（errno $errno）' : '百度网盘：$message',
    );
  }

  Future<String> _baiduVerify(String surl, String passcode, String cookie) async {
    final uri = Uri.parse('https://pan.baidu.com/share/verify').replace(
      queryParameters: {
        'surl': surl,
        't': '${DateTime.now().millisecondsSinceEpoch}',
        'channel': 'chunlei',
        'web': '1',
        'app_id': '250528',
        'clienttype': '0',
      },
    );
    final headers = {
      ..._baiduHeaders(cookie, referer: 'https://pan.baidu.com/s/1$surl'),
      'Content-Type': 'application/x-www-form-urlencoded',
    };
    final response = await _send(
      'POST',
      uri,
      headers,
      body: 'pwd=${Uri.encodeQueryComponent(passcode)}&vcode=&vcode_str=',
    );
    final root = _baiduJson(response.body);
    if (root == null) {
      throw const TvBoxException(TvBoxErrorKind.invalidResponse, '百度分享验证失败，请检查提取码');
    }
    final errno = flexInt(root['errno']);
    if (errno != 0) {
      if (errno == -9 || errno == -12 || errno == 6 || errno == 12) {
        throw const TvBoxException(TvBoxErrorKind.invalidResponse, '提取码错误或分享已失效');
      }
      _throwBaiduErrno(errno, flexStr(root['show_msg']));
    }
    var randsk = flexStr(root['randsk']);
    if (randsk.isEmpty) {
      final setCookie = response.headers['set-cookie'] ?? '';
      randsk = RegExp(r'BDCLND=([^;\s]+)').firstMatch(setCookie)?.group(1) ?? '';
      if (randsk.isNotEmpty) randsk = Uri.decodeQueryComponent(randsk);
    }
    return randsk;
  }

  Future<_BaiduShareInfo> _baiduShareInfo(TvBoxCloudShare share, String surl, String cookie) async {
    final cached = _baiduShareCache[surl];
    if (cached != null && DateTime.now().difference(cached.at) < const Duration(minutes: 10)) return cached;
    final uri = Uri.parse('https://pan.baidu.com/s/1$surl');
    final response = await _send('GET', uri, _baiduHeaders(cookie, referer: 'https://pan.baidu.com/'));
    final html = response.body;
    String find(List<String> patterns) {
      for (final pattern in patterns) {
        final match = RegExp(pattern).firstMatch(html);
        final value = match?.group(1)?.trim() ?? '';
        if (value.isNotEmpty) return value;
      }
      return '';
    }

    final info = _BaiduShareInfo(
      shareId: find([r'"shareid"\s*:\s*"?(\d+)"?', r'shareid=(\d+)']),
      uk: find([r'"share_uk"\s*:\s*"?(\d+)"?', r'"uk"\s*:\s*"?(\d+)"?', r'share_uk=(\d+)', r'[?&]uk=(\d+)']),
      sekey: find([r'"sekey"\s*:\s*"([^"]+)"']),
      at: DateTime.now(),
    );
    if (info.shareId.isNotEmpty && info.uk.isNotEmpty) _baiduShareCache[surl] = info;
    return info;
  }

  Future<List<TvBoxCloudEpisode>> _listBaidu(TvBoxCloudShare share) async {
    var cookie = _requireBaiduCookie();
    final surl = _baiduSurl(share);
    if (share.passcode.isNotEmpty) {
      final randsk = await _baiduVerify(surl, share.passcode, cookie);
      if (randsk.isNotEmpty) cookie = _withBdclnd(cookie, randsk);
    }
    final info = await _baiduShareInfo(share, surl, cookie);
    final out = <_CloudFile>[];
    await _walkBaidu(surl, info, '/', 0, cookie, out);
    return _finishEpisodes(out);
  }

  Future<void> _walkBaidu(
    String surl,
    _BaiduShareInfo info,
    String dir,
    int depth,
    String cookie,
    List<_CloudFile> out,
  ) async {
    if (out.length >= _maxFiles || depth > 2) return;
    final referer = 'https://pan.baidu.com/s/1$surl';
    var page = 1;
    while (out.length < _maxFiles) {
      final params = <String, String>{
        'shorturl': surl,
        'root': dir == '/' ? '1' : '0',
        'web': '1',
        'app_id': '250528',
        'channel': 'chunlei',
        'clienttype': '0',
        'page': '$page',
        'num': '100',
        'order': 'name',
        'desc': '0',
        'showempty': '0',
        'view_mode': '1',
      };
      if (dir != '/') params['dir'] = dir;
      var root = await _baiduListRequest(params, cookie, referer);
      if (root == null) {
        throw const TvBoxException(TvBoxErrorKind.invalidResponse, '百度分享列表无法识别，请稍后重试');
      }
      var errno = flexInt(root['errno']);
      if (errno != 0 && info.shareId.isNotEmpty && info.uk.isNotEmpty) {
        final legacy = <String, String>{
          'shareid': info.shareId,
          'uk': info.uk,
          'dir': dir,
          'page': '$page',
          'num': '100',
          'order': 'name',
          'desc': '0',
          'showempty': '0',
          'web': '1',
          'app_id': '250528',
          'channel': 'chunlei',
          'clienttype': '0',
        };
        root = await _baiduListRequest(legacy, cookie, referer);
        if (root != null) errno = flexInt(root['errno']);
      }
      if (root == null) {
        throw const TvBoxException(TvBoxErrorKind.invalidResponse, '百度分享列表无法识别，请稍后重试');
      }
      if (errno != 0) _throwBaiduErrno(errno, flexStr(root['show_msg']));
      final list = flexList(root['list']);
      for (final raw in list) {
        final item = flexMap(raw);
        if (item == null) continue;
        final isDir = flexBool(item['isdir']) || flexInt(item['isdir']) == 1;
        final name = flexStr(item['server_filename']);
        if (name.isEmpty) continue;
        final path = firstNonEmpty([flexStr(item['path']), _joinPath(dir, name)]);
        if (isDir) {
          if (depth < 2) await _walkBaidu(surl, info, path, depth + 1, cookie, out);
          continue;
        }
        if (!_isVideoFile(name)) continue;
        out.add(
          _CloudFile(
            fileName: name,
            fileId: flexStr(item['fs_id']),
            path: path,
            parentPath: dir,
            size: flexInt(item['size']),
          ),
        );
        if (out.length >= _maxFiles) break;
      }
      if (list.length < 100) break;
      page++;
      if (page > 20) break;
    }
  }

  Future<Map<String, Object?>?> _baiduListRequest(
    Map<String, String> params,
    String cookie,
    String referer,
  ) async {
    final uri = Uri.parse('https://pan.baidu.com/share/list').replace(queryParameters: params);
    final response = await _send('GET', uri, _baiduHeaders(cookie, referer: referer));
    return _baiduJson(response.body);
  }

  Future<List<Map<String, Object?>>> _baiduOwnDir(String dir, String cookie) async {
    final uri = Uri.parse('https://pan.baidu.com/api/list').replace(
      queryParameters: {
        'dir': dir,
        'order': 'name',
        'desc': '0',
        'num': '100',
        'page': '1',
        'web': '1',
        'app_id': '250528',
        'channel': 'chunlei',
        'clienttype': '0',
      },
    );
    final response = await _send('GET', uri, _baiduHeaders(cookie));
    final root = _baiduJson(response.body);
    if (root == null) return const [];
    final errno = flexInt(root['errno']);
    if (errno != 0) _throwBaiduErrno(errno, flexStr(root['show_msg']));
    return [
      for (final raw in flexList(root['list']))
        if (flexMap(raw) case final Map<String, Object?> item) item,
    ];
  }

  Future<String> _ensureBaiduTempDir(String cookie) async {
    final listed = await _baiduOwnDir('/', cookie);
    for (final item in listed) {
      final isDir = flexBool(item['isdir']) || flexInt(item['isdir']) == 1;
      if (isDir && flexStr(item['server_filename']) == _tempDirName) {
        return firstNonEmpty([flexStr(item['path']), '/$_tempDirName']);
      }
    }
    final uri = Uri.parse('https://pan.baidu.com/api/create').replace(
      queryParameters: {
        'a': 'commit',
        'web': '1',
        'app_id': '250528',
        'channel': 'chunlei',
        'clienttype': '0',
      },
    );
    final response = await _send(
      'POST',
      uri,
      {..._baiduHeaders(cookie), 'Content-Type': 'application/x-www-form-urlencoded'},
      body: 'path=${Uri.encodeQueryComponent('/$_tempDirName')}&isdir=1&block_list=[]&rt='
          '${DateTime.now().millisecondsSinceEpoch}',
    );
    final root = _baiduJson(response.body);
    final errno = flexInt(root?['errno']);
    if (root == null || (errno != 0 && errno != -8)) {
      throw TvBoxException(
        TvBoxErrorKind.http,
        '创建百度网盘「$_tempDirName」目录失败（errno $errno）',
      );
    }
    return '/$_tempDirName';
  }

  Future<void> _cleanupBaiduTemp(
    List<Map<String, Object?>> own,
    String keepFsId,
    String cookie,
  ) async {
    try {
      final files = [
        for (final item in own)
          if (!(flexBool(item['isdir']) || flexInt(item['isdir']) == 1)) item,
      ]..sort((a, b) => flexInt(b['server_mtime']).compareTo(flexInt(a['server_mtime'])));
      final keep = <String>{keepFsId};
      for (final item in files) {
        if (keep.length >= _tempKeep) break;
        final id = flexStr(item['fs_id']);
        if (id.isNotEmpty) keep.add(id);
      }
      final paths = [
        for (final item in files)
          if (!keep.contains(flexStr(item['fs_id'])))
            firstNonEmpty([
              flexStr(item['path']),
              _joinPath('/$_tempDirName', flexStr(item['server_filename'])),
            ]),
      ].where((path) => path.isNotEmpty).toList();
      if (paths.isEmpty) return;
      final uri = Uri.parse('https://pan.baidu.com/api/filemanager').replace(
        queryParameters: {
          'opera': 'delete',
          'async': '0',
          'web': '1',
          'app_id': '250528',
          'channel': 'chunlei',
          'clienttype': '0',
        },
      );
      await _send(
        'POST',
        uri,
        {..._baiduHeaders(cookie), 'Content-Type': 'application/x-www-form-urlencoded'},
        body: 'filelist=${Uri.encodeQueryComponent(jsonEncode(paths))}',
      );
    } on Object {
      // Cleaning old temporary files must never block playback.
    }
  }

  Future<TvBoxPlayResult> _playBaidu(TvBoxCloudShare share, TvBoxCloudEpisode episode) async {
    var cookie = _requireBaiduCookie();
    final surl = _baiduSurl(share);
    if (share.passcode.isNotEmpty) {
      final randsk = await _baiduVerify(surl, share.passcode, cookie);
      if (randsk.isNotEmpty) cookie = _withBdclnd(cookie, randsk);
    }
    final info = await _baiduShareInfo(share, surl, cookie);
    final tempPath = await _ensureBaiduTempDir(cookie);
    if (info.shareId.isEmpty || info.uk.isEmpty) {
      throw const TvBoxException(TvBoxErrorKind.noPlayableUrl, '百度分享链接缺少转存信息，请在浏览器打开一次该分享后重试');
    }
    final transferUri = Uri.parse('https://pan.baidu.com/share/transfer').replace(
      queryParameters: {
        'shareid': info.shareId,
        'from': info.uk,
        if (info.sekey.isNotEmpty) 'sekey': info.sekey,
        'channel': 'chunlei',
        'web': '1',
        'app_id': '250528',
        'clienttype': '0',
        'ondup': 'newcopy',
      },
    );
    final transferResponse = await _send(
      'POST',
      transferUri,
      {..._baiduHeaders(cookie, referer: 'https://pan.baidu.com/s/1$surl'), 'Content-Type': 'application/x-www-form-urlencoded'},
      body: 'fsidlist=${Uri.encodeQueryComponent('[${episode.fileId}]')}'
          '&path=${Uri.encodeQueryComponent(tempPath)}',
    );
    final transferRoot = _baiduJson(transferResponse.body);
    final transferErrno = flexInt(transferRoot?['errno']);
    if (transferRoot == null) {
      throw const TvBoxException(TvBoxErrorKind.invalidResponse, '百度网盘转存接口返回的数据无法识别');
    }
    if (transferErrno != 0 && transferErrno != 12) {
      _throwBaiduErrno(transferErrno, flexStr(transferRoot['show_msg']));
    }
    final own = await _baiduOwnDir(tempPath, cookie);
    Map<String, Object?>? target;
    for (final item in own) {
      if (flexStr(item['server_filename']) == episode.fileName) {
        target = item;
        break;
      }
    }
    if (target == null) {
      for (final item in own) {
        if (_displayName(flexStr(item['server_filename'])) == episode.name) {
          target = item;
          break;
        }
      }
    }
    if (target == null && own.isNotEmpty) {
      final sorted = [...own]..sort((a, b) => flexInt(b['server_mtime']).compareTo(flexInt(a['server_mtime'])));
      target = sorted.first;
    }
    if (target == null) {
      throw const TvBoxException(TvBoxErrorKind.noPlayableUrl, '转存后在临时目录中未找到文件');
    }
    final fsId = flexStr(target['fs_id']);
    final targetPath = firstNonEmpty([
      flexStr(target['path']),
      _joinPath(tempPath, flexStr(target['server_filename'])),
    ]);
    await _cleanupBaiduTemp(own, fsId, cookie);

    var dlink = '';
    try {
      final metaUri = Uri.parse('https://pan.baidu.com/api/filemetas').replace(
        queryParameters: {
          'dlink': '1',
          'fsids': '[$fsId]',
          'thumb': '0',
          'channel': 'chunlei',
          'web': '1',
          'app_id': '250528',
          'clienttype': '0',
        },
      );
      final metaResponse = await _send('GET', metaUri, _baiduHeaders(cookie));
      final metaRoot = _baiduJson(metaResponse.body);
      if (flexInt(metaRoot?['errno']) == 0) {
        final infoList = flexList(metaRoot?['info']);
        if (infoList.isNotEmpty) dlink = flexStr(flexMap(infoList.first)?['dlink']);
      }
    } on Object {
      // Fall back to the legacy PCS download endpoint below.
    }
    if (dlink.isEmpty) {
      dlink = 'https://d.pcs.baidu.com/rest/2.0/pcs/file?method=download&app_id=250528&path='
          '${Uri.encodeQueryComponent(targetPath)}';
    }
    return TvBoxPlayResult(
      url: dlink,
      headers: {'Cookie': cookie, 'Referer': 'https://pan.baidu.com/', 'User-Agent': _baiduPlayUa},
      parse: false,
    );
  }

  // ------------------------------------------------------------- 139 (mobile)

  ({String? authorization, String? cookie}) _mobile139Credentials() {
    var value = _currentCookie(TvBoxCloudProvider.mobile139);
    if (value.isEmpty) _throwCookie(TvBoxCloudProvider.mobile139);
    if (value.toLowerCase().startsWith('authorization:')) {
      value = value.substring('authorization:'.length).trim();
    } else if (value.toLowerCase().startsWith('cookie:')) {
      value = value.substring('cookie:'.length).trim();
    }
    if (value.toLowerCase().startsWith('basic ')) return (authorization: value, cookie: null);
    final eq = value.indexOf('=');
    if (value.contains(';') || (eq > 0 && eq < value.length - 2)) {
      return (authorization: null, cookie: value);
    }
    return (authorization: 'Basic $value', cookie: null);
  }

  Map<String, String> _mobile139Headers(({String? authorization, String? cookie}) credentials) {
    final headers = <String, String>{
      'Content-Type': 'application/json;charset=UTF-8',
      'Accept': 'application/json, text/plain, */*',
      'hcy-cool-flag': '1',
      'CMS-DEVICE': 'default',
      'x-m4c-caller': 'PC',
      'X-Yun-Api-Version': 'v1',
      'Origin': 'https://yun.139.com',
      'Referer': 'https://yun.139.com/',
      'User-Agent': _yun139Ua,
    };
    if (credentials.authorization != null) headers['Authorization'] = credentials.authorization!;
    if (credentials.cookie != null) headers['Cookie'] = credentials.cookie!;
    return headers;
  }

  Object? _decodeYun139(String body) {
    final direct = _tryJson(body);
    if (direct != null) return direct;
    final bytes = decodeBase64Loose(body.trim());
    if (bytes != null && bytes.length > 16) {
      try {
        final key = utf8.encode('PVGDwmcvfs1uV3d1');
        final iv = bytes.sublist(0, 16);
        final cipher = bytes.sublist(16);
        final plain = Aes128.decryptCbc(key, iv, cipher);
        return _tryJson(utf8.decode(plain, allowMalformed: true));
      } on Object {
        return null;
      }
    }
    return null;
  }

  Future<Map<String, Object?>> _mobile139Post(
    String path,
    Map<String, Object?> payload,
    ({String? authorization, String? cookie}) credentials,
  ) async {
    final uri = Uri.parse('$_yun139Base/$path');
    final response = await _send('POST', uri, _mobile139Headers(credentials), body: jsonEncode(payload));
    if (response.status == 401 || response.status == 403) _throwCookie(TvBoxCloudProvider.mobile139);
    final root = flexMap(_decodeYun139(response.body));
    if (root == null) {
      throw TvBoxException(
        TvBoxErrorKind.invalidResponse,
        response.status >= 400 ? '移动云盘接口请求失败（HTTP ${response.status}）' : '移动云盘接口返回的数据无法识别',
      );
    }
    final code = firstNonEmpty([flexStr(root['resultCode']), flexStr(root['rtnCode'])]);
    final desc = firstNonEmpty([flexStr(root['desc']), flexStr(root['message'])]);
    if (response.status == 401 || code == '200000401' || code == '401') {
      _throwCookie(TvBoxCloudProvider.mobile139, desc);
    }
    if (code == '9188') {
      throw const TvBoxException(TvBoxErrorKind.invalidResponse, '移动云盘分享提取码错误或已失效');
    }
    if (root['data'] != null) return root;
    final success = root['success'];
    if (success == true && desc.isEmpty) return root;
    throw TvBoxException(
      TvBoxErrorKind.invalidResponse,
      desc.isEmpty ? '移动云盘接口请求失败${code.isEmpty ? '' : '（$code）'}' : '移动云盘：$desc',
    );
  }

  String _mobile139Account(({String? authorization, String? cookie}) credentials) {
    final auth = credentials.authorization;
    if (auth == null || !auth.toLowerCase().startsWith('basic ')) return '';
    final bytes = decodeBase64Loose(auth.substring(6).trim());
    if (bytes == null) return '';
    final text = utf8.decode(bytes, allowMalformed: true);
    final parts = text.split(':');
    return parts.length >= 2 ? parts[1] : '';
  }

  Future<List<TvBoxCloudEpisode>> _listMobile139(TvBoxCloudShare share) async {
    final credentials = _mobile139Credentials();
    final out = <_CloudFile>[];
    await _walkMobile139(share, credentials, 'root', 0, out);
    return _finishEpisodes(out);
  }

  Future<void> _walkMobile139(
    TvBoxCloudShare share,
    ({String? authorization, String? cookie}) credentials,
    String pCaId,
    int depth,
    List<_CloudFile> out,
  ) async {
    if (out.length >= _maxFiles || depth > 3) return;
    var bNum = 1;
    const eNum = 200;
    while (out.length < _maxFiles) {
      final root = await _mobile139Post(
        'getOutLinkInfoV6',
        {
          'getOutLinkInfoReq': {
            'account': '',
            'linkID': share.shareId,
            'passwd': share.passcode,
            'caSrt': '',
            'coSrt': '',
            'srtDr': 1,
            'bNum': bNum,
            'eNum': eNum,
            'pCaID': pCaId,
          },
        },
        credentials,
      );
      final data = flexMap(root['data']) ?? const <String, Object?>{};
      final caLst = flexList(data['caLst']);
      final coLst = flexList(data['coLst']);
      for (final raw in caLst) {
        final ca = flexMap(raw);
        final caId = firstNonEmpty([flexStr(ca?['caID']), flexStr(ca?['catalogID'])]);
        if (caId.isEmpty) continue;
        if (depth < 3) await _walkMobile139(share, credentials, caId, depth + 1, out);
      }
      for (final raw in coLst) {
        final co = flexMap(raw);
        if (co == null) continue;
        final name = firstNonEmpty([flexStr(co['coName']), flexStr(co['fileName'])]);
        final coId = firstNonEmpty([
          flexStr(co['coID']),
          flexStr(co['contentID']),
          flexStr(co['fileID']),
        ]);
        if (name.isEmpty || coId.isEmpty || !_isVideoFile(name)) continue;
        out.add(
          _CloudFile(
            fileName: name,
            fileId: coId,
            path: firstNonEmpty([flexStr(co['path']), flexStr(co['fullPath'])]),
            parentPath: pCaId,
            size: flexInt(co['coSize']),
          ),
        );
        if (out.length >= _maxFiles) break;
      }
      if (caLst.isEmpty && coLst.isEmpty) break;
      final more = data['nextPageCursor'] != null || caLst.length + coLst.length >= eNum;
      if (!more) break;
      bNum += eNum;
      if (bNum > 2000) break;
    }
  }

  Future<TvBoxPlayResult> _playMobile139(TvBoxCloudShare share, TvBoxCloudEpisode episode) async {
    final credentials = _mobile139Credentials();
    final account = _mobile139Account(credentials);
    final target = firstNonEmpty([episode.path, episode.fileId]);
    var url = '';
    try {
      final root = await _mobile139Post(
        'dlFromOutLinkV3',
        {
          'dlFromOutLinkReqV3': {
            'account': account,
            'linkID': share.shareId,
            'coIDLst': {
              'item': [target],
            },
          },
        },
        credentials,
      );
      final data = flexMap(root['data']);
      url = firstNonEmpty([
        flexStr(data?['redrUrl']),
        flexStr(data?['redURL']),
        flexStr(data?['downloadURL']),
        flexStr(data?['url']),
      ]);
    } on Object {
      url = '';
    }
    if (url.isEmpty) {
      final root = await _mobile139Post(
        'getContentInfoFromOutLink',
        {
          'getContentInfoFromOutLinkReq': {
            'contentId': episode.fileId,
            'linkID': share.shareId,
            'account': account,
          },
        },
        credentials,
      );
      final info = flexMap(flexMap(root['data'])?['contentInfo']);
      url = firstNonEmpty([
        flexStr(info?['presentURL']),
        flexStr(info?['presentUrl']),
        flexStr(info?['downloadURL']),
        flexStr(info?['url']),
      ]);
    }
    if (url.isEmpty) {
      throw const TvBoxException(TvBoxErrorKind.noPlayableUrl, '移动云盘没有返回播放地址，请稍后重试');
    }
    final headers = <String, String>{'Referer': 'https://yun.139.com/', 'User-Agent': _yun139Ua};
    if (credentials.authorization != null) headers['Authorization'] = credentials.authorization!;
    if (credentials.cookie != null) headers['Cookie'] = credentials.cookie!;
    return TvBoxPlayResult(url: url, headers: headers, parse: false);
  }
}

final class _CloudFile {
  const new({
    required this.fileName,
    required this.fileId,
    this.fileToken = '',
    this.path = '',
    this.parentPath = '',
    this.size = 0,
  });

  final String fileName;
  final String fileId;
  final String fileToken;
  final String path;
  final String parentPath;
  final int size;
}

final class _BaiduShareInfo {
  const new({required this.shareId, required this.uk, required this.sekey, required this.at});

  final String shareId;
  final String uk;
  final String sekey;
  final DateTime at;
}

TvBoxCloudProvider? _providerByName(String name) => switch (name) {
  'quark' => TvBoxCloudProvider.quark,
  'uc' => TvBoxCloudProvider.uc,
  'baidu' => TvBoxCloudProvider.baidu,
  'mobile139' => TvBoxCloudProvider.mobile139,
  _ => null,
};

TvBoxCloudProvider? _providerFromHint(String hint) {
  final value = hint.trim().toLowerCase();
  if (value.isEmpty) return null;
  if (value.contains('quark') || value.contains('夸克')) return TvBoxCloudProvider.quark;
  if (value == 'uc' || value.contains('uc.')) return TvBoxCloudProvider.uc;
  if (value.contains('baidu') || value == 'bd' || value.contains('百度')) return TvBoxCloudProvider.baidu;
  if (value.contains('139') || value.contains('yun') || value.contains('mobile') || value.contains('移动')) {
    return TvBoxCloudProvider.mobile139;
  }
  return null;
}

String _passcodeInText(String text) {
  final patterns = [
    RegExp(
      r'(?:提取码|提取碼|访问码|訪問碼|访问密码|提取密码|passcode|pwd)\s*[:：=]?\s*([A-Za-z0-9]{2,12})',
      caseSensitive: false,
    ),
    RegExp(r'[?&](?:pwd|passcode|code)=([A-Za-z0-9]{2,12})', caseSensitive: false),
  ];
  for (final pattern in patterns) {
    final match = pattern.firstMatch(text);
    if (match != null) return match.group(1)!;
  }
  return '';
}

String _queryPasscode(Uri uri) {
  for (final key in const ['pwd', 'passcode', 'code', 'password']) {
    final value = uri.queryParameters[key]?.trim() ?? '';
    if (value.isNotEmpty) return value;
  }
  final fragment = uri.fragment;
  final mark = fragment.indexOf('?');
  if (mark >= 0 && mark + 1 < fragment.length) {
    final inner = Uri.tryParse('https://placeholder.invalid/?${fragment.substring(mark + 1)}');
    if (inner != null) {
      for (final key in const ['pwd', 'passcode', 'code', 'password']) {
        final value = inner.queryParameters[key]?.trim() ?? '';
        if (value.isNotEmpty) return value;
      }
    }
  }
  return '';
}

TvBoxCloudShare? _detectCloudText(String text, int depth) {
  if (text.isEmpty || depth > 3) return null;
  final trimmed = text.trim();
  final lower = trimmed.toLowerCase();
  if (lower.contains('push_agent') ||
      lower.startsWith('push_agent:') ||
      lower.contains('share_id=') ||
      lower.contains('linkid=') ||
      lower.contains('surl=')) {
    final nested = _detectPushAgent(trimmed, depth);
    if (nested != null) return nested;
  }
  final textPasscode = _passcodeInText(trimmed);
  final candidates = <String>[];
  final urlRe = RegExp('''(?:https?://|www\\.)[^\\s"'<>，。；;]+''', caseSensitive: false);
  for (final match in urlRe.allMatches(trimmed)) {
    candidates.add(match.group(0)!);
  }
  final bareRe = RegExp(
    r'(?:pan\.quark\.cn|drive\.uc\.cn|pan\.baidu\.com|yun\.139\.com)/[^\s"<>，。；;]+',
    caseSensitive: false,
  );
  for (final match in bareRe.allMatches(trimmed)) {
    final value = match.group(0)!;
    if (!candidates.any((candidate) => candidate.contains(value))) candidates.add(value);
  }
  if (candidates.isEmpty && lower.contains('push_agent')) {
    final inner = _decodeBase64Param(trimmed);
    if (inner != null) {
      final found = _detectCloudText(inner, depth + 1);
      if (found != null) return found;
    }
  }
  for (final candidate in candidates) {
    final share = _matchShareUrl(candidate, textPasscode);
    if (share != null) return share;
  }
  return null;
}

String? _decodeBase64Param(String text) {
  for (final match in RegExp(r'[A-Za-z0-9_\-+/]{16,}={0,2}').allMatches(text)) {
    final bytes = decodeBase64Loose(match.group(0)!);
    if (bytes == null || bytes.length < 4) continue;
    final decoded = utf8.decode(bytes, allowMalformed: true);
    if (decoded.contains('http') || decoded.contains('quark') || decoded.contains('baidu')) return decoded;
  }
  return null;
}

TvBoxCloudShare? _detectPushAgent(String text, int depth) {
  var probe = text;
  if (probe.toLowerCase().startsWith('push_agent://')) {
    probe = 'https://${probe.substring('push_agent://'.length)}';
  }
  final uri = Uri.tryParse(probe);
  if (uri == null) return null;
  final params = uri.queryParameters;
  for (final value in params.values) {
    if (value.isEmpty) continue;
    final found = _detectCloudText(value, depth + 1);
    if (found != null) return found;
  }
  for (final key in params.keys) {
    final keyLower = key.toLowerCase();
    if (keyLower == 'url' || keyLower == 'share_url' || keyLower == 'shareurl') {
      final nested = Uri.tryParse(params[key] ?? '');
      if (nested != null) {
        final inner = _queryPasscode(nested);
        final found = _matchShareUrl(params[key] ?? '', inner.isEmpty ? _passcodeInText(text) : inner);
        if (found != null) return found;
      }
    }
  }
  final hint = firstNonEmpty([
    for (final key in const ['provider', 'pan', 'type', 'from', 'api', 'scheme']) params[key] ?? '',
    uri.host == 'push_agent' ? '' : uri.host,
  ]);
  final provider = _providerFromHint(hint) ?? _providerFromHint(uri.path);
  final shareId = firstNonEmpty([
    for (final key in const [
      'share_id',
      'shareId',
      'pwd_id',
      'pwdId',
      'surl',
      'linkID',
      'linkId',
      'linkid',
      'id',
    ])
      params[key] ?? '',
  ]);
  if (provider == null || shareId.isEmpty) {
    // `push_agent://pan.quark.cn/s/xxx?pwd=1234` is itself a share URL.
    if (text.toLowerCase().startsWith('push_agent://')) {
      return _matchShareUrl(probe, _passcodeInText(text));
    }
    return null;
  }
  final passcode = firstNonEmpty([
    for (final key in const ['pwd', 'passcode', 'code', 'password']) params[key] ?? '',
    _passcodeInText(text),
  ]);
  return TvBoxCloudShare(provider: provider, shareId: shareId, passcode: passcode, rawUrl: text);
}

TvBoxCloudShare? _matchShareUrl(String rawUrl, String textPasscode) {
  var value = rawUrl.trim();
  if (value.toLowerCase().startsWith('www.')) value = 'https://$value';
  if (!isTvBoxHttpUrl(value)) value = 'https://$value';
  final uri = Uri.tryParse(value);
  if (uri == null) return null;
  final passcode = firstNonEmpty([_queryPasscode(uri), textPasscode]);
  final full = value;

  TvBoxCloudShare? make(TvBoxCloudProvider provider, String shareId) {
    if (shareId.isEmpty) return null;
    return TvBoxCloudShare(provider: provider, shareId: shareId, passcode: passcode, rawUrl: rawUrl);
  }

  final quark = RegExp(r'(?:pan|drive)\.quark\.cn/s/([A-Za-z0-9_-]+)', caseSensitive: false).firstMatch(full);
  if (quark != null) return make(TvBoxCloudProvider.quark, quark.group(1)!);

  final uc = RegExp(r'drive\.uc\.cn/s/([A-Za-z0-9_-]+)', caseSensitive: false).firstMatch(full);
  if (uc != null) return make(TvBoxCloudProvider.uc, uc.group(1)!);

  final baiduInit = RegExp(r'pan\.baidu\.com/share/init\?[^\s]*surl=([A-Za-z0-9_-]+)', caseSensitive: false)
      .firstMatch(full);
  if (baiduInit != null) return make(TvBoxCloudProvider.baidu, baiduInit.group(1)!);
  final baidu = RegExp(r'pan\.baidu\.com/s/([A-Za-z0-9_-]+)', caseSensitive: false).firstMatch(full);
  if (baidu != null) return make(TvBoxCloudProvider.baidu, baidu.group(1)!);

  if (full.toLowerCase().contains('139.com') || uri.host.toLowerCase().endsWith('139.com')) {
    final hash = RegExp(r'/(?:w/(?:group/)?i|m/i)/([A-Za-z0-9_-]+)', caseSensitive: false).firstMatch(
      '${uri.path}${uri.fragment}',
    );
    if (hash != null) return make(TvBoxCloudProvider.mobile139, hash.group(1)!);
    final linkId = uri.queryParameters['linkID'] ??
        uri.queryParameters['linkId'] ??
        uri.queryParameters['linkid'] ??
        RegExp(r'[?&]linkID=([A-Za-z0-9_-]+)', caseSensitive: false).firstMatch(full)?.group(1);
    if (linkId != null && linkId.isNotEmpty) return make(TvBoxCloudProvider.mobile139, linkId);
    final short = RegExp(r'yun\.139\.com/s/([A-Za-z0-9_-]+)', caseSensitive: false).firstMatch(full);
    if (short != null) return make(TvBoxCloudProvider.mobile139, short.group(1)!);
  }
  return null;
}
