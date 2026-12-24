import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:vod_tvbox/vod_tvbox.dart';

typedef _Result = ({int status, Map<String, String> headers, String body, Uri finalUri});

_Result _ok(String body, Uri uri) => (status: 200, headers: const {}, body: body, finalUri: uri);

void main() {
  group('config decoding', () {
    test('plain JSON passes through', () {
      expect(decodeTvBoxConfigText(' {"sites":[]} '), '{"sites":[]}');
    });

    test('** base64 wrapper', () {
      expect(
        decodeTvBoxConfigText(
          'x8Ab3dEf**eyJzaXRlcyI6W3sia2V5IjoiYSIsIm5hbWUiOiJBIiwidHlwZSI6MSwiYXBpIjoiaHR0cHM6Ly9leGFtcGxlLmNvbS9hcGkifV19',
        ),
        '{"sites":[{"key":"a","name":"A","type":1,"api":"https://example.com/api"}]}',
      );
    });

    test('2423 hex AES-CBC wrapper', () {
      expect(
        decodeTvBoxConfigText(
          '24236b65793132332324b59fe4430ac23198af1fd2df49c807a821a1c325c989d1b5bcc731ad27f3e1dd74dde4c53b155ef71d1b5763759be9eb36b1d24c7e2f8e25f0079b87afa2e6f07ec73e4cc6879628e3a084200ff70deb69763132333435363738393031',
        ),
        '{"sites":[{"key":"a","name":"A","type":1,"api":"https://example.com/api"}]}',
      );
    });

    test('JSON comments are stripped outside strings', () {
      expect(stripTvBoxJsonComments('{"a":"http://x",// note\n"b":1}'), '{"a":"http://x",\n"b":1}');
    });

    test('relative refs resolve against the config url, js query untouched', () {
      final fixed = fixTvBoxRelativeRefs(
        'https://cfg.example.com/dir/config.json',
        '{"api":"./api.php","ext":"./lib/token.json","js":"./lib/x.js?ext=./y.json"}',
      );
      expect(fixed, contains('"api":"https://cfg.example.com/dir/api.php"'));
      expect(fixed, contains('"ext":"https://cfg.example.com/dir/lib/token.json"'));
      expect(fixed, contains('"js":"https://cfg.example.com/dir/lib/x.js?ext=./y.json"'));
    });

    test(r'play routes split on $$$ # and $', () {
      final routes = parseTvBoxRoutes(
        r'线路1$$$m3u8',
        r'第1集$https://cdn.example.com/1.m3u8#第2集$https://cdn.example.com/2.m3u8$$$HD$https://cdn.example.com/hd.mp4',
      );
      expect(routes.length, 2);
      expect(routes.first.episodes.map((e) => e.name), ['第1集', '第2集']);
      expect(routes.last.flag, 'm3u8');
      expect(pickTvBoxDefaultRoute(routes), 1);
      expect(parseTvBoxRoutes('', 'https://cdn.example.com/a.mp4').single.flag, '默认线路');
    });

    test('inline headers and safe media urls', () {
      final split = splitTvBoxInlineHeaders(
        'https://cdn.example.com/p.jpg@Referer=https://api.example.com/@User-Agent=Mozilla/5.0',
      );
      expect(split.url, 'https://cdn.example.com/p.jpg');
      expect(split.headers['Referer'], 'https://api.example.com/');
      expect(split.headers['User-Agent'], 'Mozilla/5.0');
      expect(
        safeTvBoxMediaUrl('https://cdn.example.com/HD中字/index.m3u8'),
        'https://cdn.example.com/HD%E4%B8%AD%E5%AD%97/index.m3u8',
      );
      expect(isTvBoxDirectMediaUrl('https://cdn.example.com/a.m3u8?x=1'), isTrue);
      expect(isTvBoxDirectMediaUrl('https://example.com/watch/1'), isFalse);
    });

    test('local proxy wrappers unwrap', () {
      expect(
        unwrapTvBoxLocalProxyUrl('http://127.0.0.1:10079/1/0/null/https://cdn.example.com/a.m3u8'),
        'https://cdn.example.com/a.m3u8',
      );
    });

    test('built-in loopback proxy URLs are never unwrapped', () {
      const builtIn =
          'http://127.0.0.1:10079/proxy?do=jar&siteKey=demo&url=https%3A%2F%2Fcdn.example.com%2Fa.m3u8';
      expect(unwrapTvBoxLocalProxyUrl(builtIn), builtIn);
      const otherPort =
          'http://127.0.0.1:43210/proxy?do=js&siteKey=demo&url=https%3A%2F%2Fcdn.example.com%2Fa.m3u8';
      expect(unwrapTvBoxLocalProxyUrl(otherPort), otherPort);
    });
  });

  TvBoxClient clientWith(
    Future<_Result> Function(String method, Uri uri, Map<String, String> headers, String? body) transport,
  ) => TvBoxClient(transport: transport);

  test('loadConfig parses sites/parses/lives, relative api, type3 kept', () async {
    final client = clientWith((method, uri, headers, body) async {
      expect(headers['User-Agent'], 'okhttp/3.15');
      return _ok(
        jsonEncode({
          'sites': [
            {'key': 'cms', 'name': 'CMS站', 'type': 1, 'api': './api.php/provide/vod', 'searchable': '1'},
            {'key': 'xml', 'name': 'XML站', 'type': '0', 'api': 'https://xml.example.com/api/xml'},
            {'key': 't4', 'name': 'T4站', 'type': 4, 'api': 'https://t4.example.com/t4/token', 'ext': 'ext-data'},
            {'key': 'jar', 'name': '安卓站', 'type': 3, 'api': 'csp_Wogg', 'jar': './spider.jar;md5;abc'},
            {'key': 'hidden', 'name': '隐藏站', 'type': 1, 'api': 'https://h.example.com/api', 'hide': 1},
          ],
          'parses': [
            {
              'name': '解析一',
              'type': 1,
              'url': 'https://jx.example.com/?url=',
              'ext': {
                'flag': ['m3u8'],
                'header': {'Referer': 'https://jx.example.com/'},
              },
            },
          ],
          'lives': [
            {'name': '直播一', 'type': 0, 'url': './live.m3u', 'ua': 'LiveUA/1.0'},
          ],
          'flags': ['m3u8'],
          'spider': './all.jar',
        }),
        uri,
      );
    });
    final config = await client.loadConfig('https://cfg.example.com/dir/config.json');
    expect(config.sites.map((s) => s.key), ['cms', 'xml', 't4', 'jar']);
    expect(config.sites.first.api, 'https://cfg.example.com/dir/api.php/provide/vod');
    expect(config.sites.first.searchable, 1);
    expect(config.sites[3].type, TvBoxSiteType.spider);
    expect(config.sites[3].jar, 'https://cfg.example.com/dir/spider.jar;md5;abc');
    expect(config.diag.totalSites, 5);
    expect(config.diag.supportedSites, 3);
    expect(config.diag.type3Sites, 1);
    expect(config.parses.single.flags, ['m3u8']);
    expect(config.parses.single.headers['Referer'], 'https://jx.example.com/');
    expect(config.lives.single.url, 'https://cfg.example.com/dir/live.m3u');
    expect(config.lives.single.headers['User-Agent'], 'LiveUA/1.0');
    expect(client.parses.single.name, '解析一');

    await expectLater(
      client.home(config.sites[3]),
      throwsA(isA<TvBoxException>().having((e) => e.kind, 'kind', TvBoxErrorKind.unsupportedType3)),
    );
    await expectLater(
      client.play(config.sites[3], 'flag', 'id'),
      throwsA(isA<TvBoxException>().having((e) => e.kind, 'kind', TvBoxErrorKind.unsupportedType3)),
    );
  });

  test('spider-only config gets builtin fallback and kind diagnostics', () async {
    final client = TvBoxClient();
    final config = await client.parseTextConfig(
      jsonEncode({
        'sites': [
          {'key': 'jar', 'name': 'JAR站', 'type': 3, 'api': 'csp_Wogg', 'jar': 'https://x.example.com/s.jar'},
          {'key': 'js', 'name': 'JS站', 'type': 3, 'api': 'https://x.example.com/drpy.js'},
          {'key': 'py', 'name': 'PY站', 'type': 3, 'api': 'https://x.example.com/spider.py'},
          {'key': 'odd', 'name': '怪站', 'type': 9, 'api': 'https://x.example.com/api'},
        ],
      }),
    );
    expect(config.diag.totalSites, 4);
    expect(config.diag.jarSites, 1);
    expect(config.diag.jsSites, 1);
    expect(config.diag.pySites, 1);
    expect(config.diag.otherSites, 1);
    expect(config.diag.builtinSites, TvBoxClient.builtinSites.length);
    expect(config.sites.where((s) => s.type.supported).length, TvBoxClient.builtinSites.length);
    expect(config.diag.hint, contains('共 4 个站点'));
    expect(config.diag.hint, contains('JS 脚本 1 个'));
  });

  test('jar spider routes through the injected host', () async {
    final calls = <String>[];
    final client = TvBoxClient(
      spiderHost: (site, action, args) async {
        calls.add(action);
        return jsonEncode({
          'class': [
            {'type_id': '1', 'type_name': '电影'},
          ],
          'list': [
            {'vod_id': '9', 'vod_name': '片名', 'vod_pic': 'https://x.example.com/p.jpg'},
          ],
        });
      },
    );
    final config = await client.parseTextConfig(
      jsonEncode({
        'sites': [
          {'key': 'jar', 'name': 'JAR站', 'type': 3, 'api': 'csp_Wogg', 'jar': 'https://x.example.com/s.jar'},
        ],
      }),
    );
    expect(config.diag.supportedSites, 1);
    expect(config.diag.builtinSites, 0);
    final home = await client.home(config.sites.single);
    expect(calls, ['home']);
    expect(home.categories.single.name, '电影');
    expect(home.items.single.title, '片名');
  });

  test('js spider routes through the injected host and counts as supported', () async {
    final calls = <String>[];
    final client = TvBoxClient(
      spiderHost: (site, action, args) async {
        calls.add(action);
        return jsonEncode({
          'class': [
            {'type_id': '1', 'type_name': '电影'},
          ],
          'list': [
            {'vod_id': '9', 'vod_name': '片名', 'vod_pic': 'https://x.example.com/p.jpg'},
          ],
        });
      },
    );
    final config = await client.parseTextConfig(
      jsonEncode({
        'sites': [
          {
            'key': 'js',
            'name': 'JS站',
            'type': 3,
            'api': 'https://x.example.com/lib/drpy2.min.js',
            'ext': 'https://x.example.com/js/rule.js',
          },
          {'key': 'py', 'name': 'PY站', 'type': 3, 'api': 'https://x.example.com/spider.py'},
        ],
      }),
    );
    expect(config.diag.supportedSites, 2);
    expect(config.diag.jsSites, 1);
    expect(config.diag.pySites, 1);
    expect(config.diag.builtinSites, 0);
    expect(config.diag.hint, contains('JS 脚本 1 个'));
    expect(config.diag.hint, contains('PY 脚本 1 个'));
    expect(config.diag.hint, isNot(contains('暂不支持')));
    expect(config.sites.first.canSearch, isTrue);
    expect(config.sites.last.canSearch, isTrue);
    final home = await client.home(config.sites.first);
    expect(calls, ['home']);
    expect(home.items.single.title, '片名');
  });

  test('douban poster fill via rexxar for empty and dead covers', () async {
    final client = TvBoxClient(
      transport: (method, uri, headers, body) async {
        if (uri.host == 'm.douban.com') {
          return _ok(
            jsonEncode({
              'items': [
                {
                  'target': {
                    'title': '测试片',
                    'cover_url':
                        'https://qnmob3-sign.doubanio.com/view/photo/large/public/p1234567.jpg?sa_cv=x',
                    'rating': {'value': 8.5},
                  },
                },
              ],
            }),
            uri,
          );
        }
        if (method == 'HEAD') {
          return (status: 403, headers: const {}, body: '', finalUri: uri);
        }
        return _ok(
          jsonEncode({
            'class': [
              {'type_id': '1', 'type_name': '电影'},
            ],
            'list': [
              {'vod_id': '1', 'vod_name': '测试片', 'vod_pic': ''},
              {'vod_id': '2', 'vod_name': '测试片', 'vod_pic': 'https://dead.example.com/p.jpg'},
            ],
          }),
          uri,
        );
      },
    );
    final config = await client.parseTextConfig(
      jsonEncode({
        'sites': [
          {'key': 'cms', 'name': 'CMS站', 'type': 1, 'api': 'https://cms.example.com/api.php/provide/vod/'},
        ],
      }),
    );
    final home = await client.home(config.sites.single);
    expect(home.items[0].coverUrl, 'https://img9.doubanio.com/view/photo/m_ratio_poster/public/p1234567.jpg');
    expect(home.items[0].score, '8.5');
    expect(home.items[1].coverUrl, 'https://img9.doubanio.com/view/photo/m_ratio_poster/public/p1234567.jpg');
  });

  test('poster title cleaning, fallback ladder and year preference', () async {
    final queries = <String>[];
    final client = TvBoxClient(
      transport: (method, uri, headers, body) async {
        if (method == 'HEAD') {
          return (status: 403, headers: const {}, body: '', finalUri: uri);
        }
        if (uri.host == 'm.douban.com') {
          final q = uri.queryParameters['q'] ?? '';
          queries.add(q);
          if (q == '测试片') {
            return _ok(
              jsonEncode({
                'items': [
                  {
                    'target': {
                      'title': '测试片',
                      'year': '2020',
                      'cover_url': 'https://qnmob3-sign.doubanio.com/view/photo/large/public/p1111111.jpg',
                      'rating': {'value': 7.0},
                    },
                  },
                  {
                    'target': {
                      'title': '测试片',
                      'year': '2024',
                      'cover_url': 'https://qnmob3-sign.doubanio.com/view/photo/large/public/p2222222.jpg',
                      'rating': {'value': 8.2},
                    },
                  },
                ],
              }),
              uri,
            );
          }
          if (q == '星海传奇') {
            return _ok(
              jsonEncode({
                'items': [
                  {
                    'target': {
                      'title': '星海传奇',
                      'cover_url': 'https://qnmob3-sign.doubanio.com/view/photo/large/public/p3333333.jpg',
                      'rating': {'value': 8.8},
                    },
                  },
                ],
              }),
              uri,
            );
          }
          return _ok(jsonEncode({'items': <Object?>[]}), uri);
        }
        if (uri.host == 'cms.example.com') {
          return _ok(
            jsonEncode({
              'class': [
                {'type_id': '1', 'type_name': '电影'},
              ],
              'list': [
                {'vod_id': '1', 'vod_name': '测试片【4K国语中字】', 'vod_year': '2024', 'vod_pic': ''},
                {'vod_id': '2', 'vod_name': '星海传奇：终章 第二季', 'vod_pic': ''},
                {'vod_id': '3', 'vod_name': '猫眼图', 'vod_pic': 'https://p0.meituan.net/movie/poster.jpg'},
              ],
            }),
            uri,
          );
        }
        return (status: 403, headers: const {}, body: '', finalUri: uri);
      },
    );
    final config = await client.parseTextConfig(
      jsonEncode({
        'sites': [
          {'key': 'cms', 'name': 'CMS站', 'type': 1, 'api': 'https://cms.example.com/api.php/provide/vod/'},
        ],
      }),
    );
    final home = await client.home(config.sites.single);
    expect(home.items[0].coverUrl, 'https://img9.doubanio.com/view/photo/m_ratio_poster/public/p2222222.jpg');
    expect(home.items[0].score, '8.2');
    expect(queries, contains('测试片'));
    expect(home.items[1].coverUrl, 'https://img9.doubanio.com/view/photo/m_ratio_poster/public/p3333333.jpg');
    expect(queries, contains('星海传奇：终章 第二季'));
    expect(queries, contains('星海传奇'));
    expect(home.items[2].coverUrl, 'https://p0.meituan.net/movie/poster.jpg');
    expect(home.items[2].coverHeaders['Referer'], 'https://m.maoyan.com/');
  });

  test('douban-list detail falls back to cross-site search', () async {
    final client = TvBoxClient(
      spiderHost: (site, action, args) async => switch (action) {
        'detail' => jsonEncode({
          'list': [
            {'vod_id': args['ids'], 'vod_name': '云初令', 'vod_pic': ''},
          ],
        }),
        'search' => jsonEncode({'list': <Object?>[]}),
        _ => '{}',
      },
      transport: (method, uri, headers, body) async {
        if (uri.host == 'm.douban.com' || uri.host == 'm.maoyan.com') {
          return (status: 403, headers: const {}, body: '', finalUri: uri);
        }
        final params = uri.queryParameters;
        if (params['wd'] != null) {
          return _ok(
            jsonEncode({
              'list': [
                {'vod_id': '99', 'vod_name': '云初令', 'vod_pic': 'https://img.example.com/y.jpg'},
              ],
            }),
            uri,
          );
        }
        return _ok(
          jsonEncode({
            'list': [
              {
                'vod_id': '99',
                'vod_name': '云初令',
                'vod_pic': 'https://img.example.com/y.jpg',
                'vod_play_from': 'm3u8',
                'vod_play_url': '第1集\$https://cdn.example.com/1.m3u8',
              },
            ],
          }),
          uri,
        );
      },
    );
    const douban = TvBoxSite(key: 'db', name: '首页 | 熵侦', type: TvBoxSiteType.spider, api: 'csp_Douban');
    const cms = TvBoxSite(
      key: 'cms',
      name: 'CMS站',
      type: TvBoxSiteType.cmsJson,
      api: 'https://cms.example.com/api.php/provide/vod/',
    );
    final detail = await client.detail(douban, '36528284', title: '云初令', fallbackSites: const [douban, cms]);
    expect(detail.routes.single.episodes.single.name, '第1集');
    expect(detail.sourceSite?.key, 'cms');
  });

  test('multi-repo depot resolves the selected child', () async {
    final client = clientWith((method, uri, headers, body) async {
      if (uri.path == '/repos.json') {
        return _ok(
          jsonEncode({
            'urls': [
              {'name': '仓一', 'url': './one.json'},
              {'name': '仓二', 'url': 'https://cfg.example.com/two.json'},
            ],
          }),
          uri,
        );
      }
      return _ok(
        jsonEncode({
          'sites': [
            {'key': 's', 'name': uri.path, 'type': 1, 'api': 'https://api.example.com/vod'},
          ],
        }),
        uri,
      );
    });
    final config = await client.loadConfig(
      'https://cfg.example.com/repos.json',
      depotUrl: 'https://cfg.example.com/two.json',
    );
    expect(config.depots.length, 2);
    expect(config.activeDepot, 'https://cfg.example.com/two.json');
    expect(config.sites.single.name, '/two.json');
  });

  test('bare CMS endpoint becomes a single site; site lines parse', () async {
    final client = clientWith((method, uri, headers, body) async {
      return _ok(jsonEncode({'code': 1, 'msg': '数据列表', 'class': <Object?>[], 'list': <Object?>[]}), uri);
    });
    final config = await client.loadConfig('https://cms.example.com/api.php/provide/vod');
    expect(config.sites.single.type, TvBoxSiteType.cmsJson);
    expect(config.sites.single.name, contains('cms.example.com'));

    final pasted = await client.parseTextConfig(
      '甲站|https://a.example.com/api.php/provide/vod\n乙站,https://b.example.com/t4/tok',
    );
    expect(pasted.sites.map((s) => s.name), ['甲站', '乙站']);
    expect(pasted.sites.last.type, TvBoxSiteType.t4);
  });

  const cmsSite = TvBoxSite(
    key: 'cms',
    name: 'CMS站',
    type: TvBoxSiteType.cmsJson,
    api: 'https://cms.example.com/api.php/provide/vod',
  );

  Map<String, Object?> vodJson() => {
    'vod_id': 42,
    'vod_name': '测试剧',
    'vod_pic': 'https://img.example.com/p.jpg',
    'vod_remarks': '更新至2集',
    'vod_year': 2026,
    'vod_score': '8.5',
    'vod_content': '<p>简介<br>第二行</p>',
    'vod_play_from': r'线路1$$$m3u8',
    'vod_play_url':
        r'第1集$https://cdn.example.com/1.m3u8#第2集$https://cdn.example.com/2.m3u8$$$HD$https://share.example.com/watch/9',
  };

  test('JSON CMS home/category/detail/search/play', () async {
    final seen = <String>[];
    final client = clientWith((method, uri, headers, body) async {
      seen.add('${uri.path}?${uri.query}');
      return _ok(
        jsonEncode({
          'code': 1,
          'msg': '数据列表',
          'page': '1',
          'pagecount': 3,
          'total': 60,
          'limit': 20,
          'class': [
            {'type_id': 1, 'type_name': '电影'},
            {'type_id': '2', 'type_name': '电视剧'},
          ],
          'filters': {
            '1': [
              {
                'key': 'area',
                'name': '地区',
                'value': [
                  {'n': '全部', 'v': ''},
                  {'n': '美国', 'v': '美国'},
                ],
              },
            ],
          },
          'list': [vodJson()],
        }),
        uri,
      );
    });
    final home = await client.home(cmsSite);
    expect(home.categories.map((c) => c.name), ['电影', '电视剧']);
    expect(home.categories.first.filters.single.options.last.value, '美国');
    expect(home.items.single.id, '42');
    expect(home.items.single.content, '简介\n第二行');

    final page = await client.category(cmsSite, '1', page: 2, filters: {'area': '美国'});
    expect(page.pageCount, 3);
    expect(page.hasMore, isTrue);
    expect(seen.last, contains('ac=detail'));
    expect(seen.last, contains('t=1'));
    expect(seen.last, contains('pg=2'));

    final detail = await client.detail(cmsSite, '42');
    expect(detail.routes.length, 2);
    expect(detail.routes.first.episodes.length, 2);

    final search = await client.search(cmsSite, '测试');
    expect(search.items.single.title, '测试剧');

    final direct = await client.play(cmsSite, '线路1', 'https://cdn.example.com/1.m3u8');
    expect(direct.parse, isFalse);
    expect(direct.url, 'https://cdn.example.com/1.m3u8');
  });

  test('detail times out with a clear message instead of hanging', () async {
    final client = clientWith((method, uri, headers, body) => Completer<_Result>().future);
    await expectLater(
      client.detail(cmsSite, '42'),
      throwsA(
        isA<TvBoxException>()
            .having((e) => e.kind, 'kind', TvBoxErrorKind.http)
            .having((e) => e.message, 'message', contains('超时')),
      ),
    );
  });

  test('CMS play falls through to a type-1 JSON parse rule', () async {
    final client = clientWith((method, uri, headers, body) async {
      if (uri.host == 'cfg.example.com') {
        return _ok(
          jsonEncode({
            'sites': [
              {'key': 'cms', 'name': 'CMS站', 'type': 1, 'api': 'https://cms.example.com/api'},
            ],
            'parses': [
              {
                'name': '解析',
                'type': 1,
                'url': 'https://jx.example.com/parse?url=',
                'ext': {
                  'flag': ['m3u8'],
                },
              },
            ],
          }),
          uri,
        );
      }
      expect(uri.host, 'jx.example.com');
      expect(uri.queryParameters['url'], 'https://share.example.com/watch/9');
      return _ok(
        jsonEncode({
          'url': 'https://cdn.example.com/real.m3u8',
          'header': {'Referer': 'https://share.example.com/'},
        }),
        uri,
      );
    });
    await client.loadConfig('https://cfg.example.com/config.json');
    final result = await client.play(cmsSite, 'm3u8', 'https://share.example.com/watch/9');
    expect(result.url, 'https://cdn.example.com/real.m3u8');
    expect(result.parse, isFalse);
    expect(result.headers['Referer'], 'https://share.example.com/');
  });

  test('parse=1 web page is sniffed by the injected WebView sniffer', () async {
    final seen = <String>[];
    final client = TvBoxClient(
      webSniffer: (url, headers, {timeoutMs = 15000}) async {
        seen.add(url);
        expect(headers['Referer'], 'https://share.example.com/');
        expect(headers['User-Agent'], isNotEmpty);
        return const TvBoxSniffResult(
          url: 'https://cdn.example.com/real.m3u8',
          headers: {
            'Referer': 'https://sniff.example.com/',
            'User-Agent': 'SniffUA/1.0',
            'Cookie': 'token=1',
          },
        );
      },
    );
    await client.parseTextConfig(
      jsonEncode({
        'sites': [
          {'key': 'cms', 'name': 'CMS站', 'type': 1, 'api': 'https://cms.example.com/api'},
        ],
      }),
    );
    const site = TvBoxSite(
      key: 'cms',
      name: 'CMS站',
      type: TvBoxSiteType.cmsJson,
      api: 'https://cms.example.com/api',
      headers: {'Referer': 'https://share.example.com/'},
    );
    final result = await client.play(site, '线路1', 'https://share.example.com/watch/9');
    expect(seen, ['https://share.example.com/watch/9']);
    expect(result.url, 'https://cdn.example.com/real.m3u8');
    expect(result.streams, isEmpty);
    expect(result.parse, isFalse);
    expect(result.jx, isFalse);
    expect(result.headers['Referer'], 'https://sniff.example.com/');
    expect(result.headers['User-Agent'], 'SniffUA/1.0');
    expect(result.headers['Cookie'], 'token=1');
  });

  test('web sniffer falls back to a matching type-0 sniff parse rule', () async {
    final calls = <String>[];
    const source = 'https://share.example.com/watch/9';
    final ruleTarget = 'https://jx.example.com/play?url=${Uri.encodeQueryComponent(source)}';
    final client = TvBoxClient(
      webSniffer: (url, headers, {timeoutMs = 15000}) async {
        calls.add(url);
        if (url == ruleTarget) {
          expect(headers['Referer'], 'https://jx.example.com/');
          return const TvBoxSniffResult(
            url: 'https://cdn.example.com/rule.m3u8',
            headers: {'Referer': 'https://jx.example.com/', 'Cookie': 'sid=9'},
          );
        }
        return null;
      },
    );
    await client.parseTextConfig(
      jsonEncode({
        'sites': [
          {'key': 'cms', 'name': 'CMS站', 'type': 1, 'api': 'https://cms.example.com/api'},
        ],
        'parses': [
          {
            'name': '网页嗅探',
            'type': 0,
            'url': 'https://jx.example.com/play?url=',
            'ext': {
              'flag': ['线路1'],
              'header': {'Referer': 'https://jx.example.com/'},
            },
          },
          {
            'name': '不匹配线路',
            'type': 0,
            'url': 'https://other.example.com/?url=',
            'ext': {'flag': ['其他线路']},
          },
        ],
      }),
    );
    final result = await client.play(cmsSite, '线路1', source);
    expect(calls, [source, ruleTarget]);
    expect(result.url, 'https://cdn.example.com/rule.m3u8');
    expect(result.parse, isFalse);
    expect(result.jx, isFalse);
    expect(result.headers['Referer'], 'https://jx.example.com/');
    expect(result.headers['Cookie'], 'sid=9');
  });

  test('XML CMS home and detail with CDATA routes', () async {
    const xmlSite = TvBoxSite(
      key: 'xml',
      name: 'XML站',
      type: TvBoxSiteType.cmsXml,
      api: 'https://xml.example.com/api/xml',
    );
    final client = clientWith((method, uri, headers, body) async {
      expect(uri.queryParameters['ac'], anyOf(isNull, 'videolist'));
      return _ok(r'''
<?xml version="1.0" encoding="utf-8"?>
<rss version="5.0"><class><ty id="1">电影</ty><ty id="2">电视剧</ty></class>
<list page="1" pagecount="2" pagesize="20" recordcount="35">
<video><id>7</id><name><![CDATA[XML剧]]></name><type>电视剧</type><pic>https://img.example.com/x.jpg</pic><lang>国语</lang><area>大陆</area><year>2025</year><note>全2集</note><actor>甲</actor><director>乙</director><des>简介</des>
<dl><dd flag="m3u8"><![CDATA[第1集$https://cdn.example.com/x1.m3u8#第2集$https://cdn.example.com/x2.m3u8]]></dd></dl></video>
</list></rss>''', uri);
    });
    final home = await client.home(xmlSite);
    expect(home.categories.map((c) => c.name), ['电影', '电视剧']);
    expect(home.items.single.title, 'XML剧');
    final detail = await client.detail(xmlSite, '7');
    expect(detail.routes.single.flag, 'm3u8');
    expect(detail.routes.single.episodes.length, 2);
    final page = await client.category(xmlSite, '2');
    expect(page.total, 35);
    expect(page.hasMore, isTrue);
  });

  test('T4 home/category ext/play with multi-quality streams', () async {
    const t4Site = TvBoxSite(
      key: 't4',
      name: 'T4站',
      type: TvBoxSiteType.t4,
      api: 'https://t4.example.com/t4/token',
      ext: 'ext-data',
    );
    final seen = <Uri>[];
    final client = clientWith((method, uri, headers, body) async {
      seen.add(uri);
      if (uri.queryParameters.containsKey('play')) {
        return _ok(
          jsonEncode({
            'parse': 0,
            'jx': 0,
            'url': ['1080P', 'https://cdn.example.com/1080.m3u8', '720P', 'https://cdn.example.com/720.m3u8'],
            'header': {'Referer': 'https://t4.example.com/'},
            'subs': [
              {'url': 'https://cdn.example.com/zh.srt', 'name': '中文', 'lang': 'zh', 'format': 'srt'},
            ],
            'danmaku': 'https://cdn.example.com/dm.xml',
          }),
          uri,
        );
      }
      return _ok(
        jsonEncode({
          'class': [
            {'type_id': 'movie', 'type_name': '电影'},
          ],
          'list': [vodJson()],
          'page': 1,
          'pagecount': 1,
          'total': 1,
          'limit': 20,
        }),
        uri,
      );
    });
    final home = await client.home(t4Site);
    expect(home.categories.single.id, 'movie');
    expect(seen.first.queryParameters['filter'], 'true');
    expect(seen.first.queryParameters['extend'], 'ext-data');

    await client.category(t4Site, 'movie', filters: {'area': '美国'});
    final ext = seen.last.queryParameters['ext']!;
    expect(utf8.decode(base64Url.decode(base64Url.normalize(ext))), contains('美国'));

    final play = await client.play(t4Site, '线路1', 'ep-id-1');
    expect(play.url, 'https://cdn.example.com/1080.m3u8');
    expect(play.streams.map((s) => s.label), ['1080P', '720P']);
    expect(play.headers['Referer'], 'https://t4.example.com/');
    expect(play.subs.single.format, 'srt');
    expect(play.danmakuUrl, 'https://cdn.example.com/dm.xml');
    expect(seen.last.queryParameters['flag'], '线路1');
  });

  test('live playlists: M3U groups/headers and TXT genre lines', () async {
    final client = clientWith((method, uri, headers, body) async {
      return _ok('''
#EXTM3U
#EXTINF:-1 tvg-name="CCTV1" tvg-logo="https://img.example.com/c1.png" group-title="央视",CCTV-1 综合
https://live.example.com/cctv1.m3u8|User-Agent=LiveUA/2.0
#EXTINF:-1 group-title="央视",CCTV-1 综合
https://live2.example.com/cctv1.m3u8
#EXTINF:-1 group-title="卫视",湖南卫视
#EXTVLCOPT:http-referrer=https://live.example.com/
https://live.example.com/hunan.m3u8
''', uri);
    });
    final groups = await client.loadLive(
      const TvBoxLiveSource(name: '直播', url: 'https://cfg.example.com/live.m3u', remote: true),
    );
    expect(groups.map((g) => g.name), ['央视', '卫视']);
    expect(groups.first.channels.single.urls.length, 2);
    expect(groups.first.channels.single.headers['User-Agent'], 'LiveUA/2.0');
    expect(groups.last.channels.single.headers['Referer'], 'https://live.example.com/');

    final txt = parseTvBoxPlaylist(
      '央视,#genre#\nCCTV1,https://live.example.com/1.m3u8\$线路一#https://live.example.com/1b.m3u8\n',
    );
    expect(txt.single.group, '央视');
    expect(txt.single.urls.length, 2);
  });

  test('aggregated search skips unsearchable and type3 sites', () async {
    final client = clientWith((method, uri, headers, body) async {
      return _ok(
        jsonEncode({
          'list': [vodJson()],
        }),
        uri,
      );
    });
    final hits = await client.searchSites(const [
      cmsSite,
      TvBoxSite(key: 'jar', name: '安卓站', type: TvBoxSiteType.spider, api: 'csp_X'),
      TvBoxSite(key: 'off', name: '禁搜站', type: TvBoxSiteType.cmsJson, api: 'https://x.example.com/api', searchable: 0),
    ], '测试');
    expect(hits.single.siteKey, 'cms');
    expect(hits.single.items.single.title, '测试剧');
  });

  test('root headers/hosts/proxy/doh parse and host headers merge on requests', () async {
    final seen = <Uri, Map<String, String>>{};
    final pushed = <Map<String, Object?>>[];
    final client = TvBoxClient(
      netConfigSink: (config) async {
        pushed.add(config);
      },
      transport: (method, uri, headers, body) async {
        seen[uri] = headers;
        if (uri.host == 'cfg.example.com') {
          return _ok(
            jsonEncode({
              'headers': [
                {
                  'host': '*.example.com',
                  'header': {'Referer': 'https://cfg.example.com/', 'X-Root': 'yes'},
                },
                {
                  'host': '*.example.com',
                  'header': {'X-Coffee': 'tea'},
                },
                {
                  'host': 'other.test',
                  'header': {'X-Other': '1'},
                },
              ],
              'hosts': 'api.example.com=1.2.3.4\ncdn.example.com=5.6.7.8',
              'proxy': [
                {
                  'hosts': ['*.proxy.test'],
                  'urls': ['https://proxied.test/api/'],
                  'url': 'http://127.0.0.1:7890',
                },
              ],
              'doh': [
                {
                  'name': 'dns',
                  'url': 'https://dns.example.com/dns-query',
                  'ips': ['1.1.1.1'],
                },
              ],
              'sites': [
                {
                  'key': 'cms',
                  'name': 'CMS',
                  'type': 1,
                  'api': 'https://api.example.com/vod/',
                  'header': {'Referer': 'https://site-own/', 'X-Site': '1'},
                },
              ],
              'flags': ['m3u8', 'json'],
            }),
            uri,
          );
        }
        return _ok(jsonEncode({'class': <Object?>[], 'list': <Object?>[]}), uri);
      },
    );
    final config = await client.loadConfig('https://cfg.example.com/config.json');
    expect(config.headers.length, 3);
    expect(tvBoxHostMatches('*.example.com', 'api.example.com'), isTrue);
    expect(tvBoxHostMatches('*.example.com', 'example.com'), isFalse);
    expect(tvBoxHostMatches('*', 'anything.test'), isTrue);
    expect(tvBoxHostMatches('api.example.com', 'api.example.com'), isTrue);
    expect(tvBoxHeadersForHost(config.headers, 'api.example.com')['X-Root'], 'yes');
    expect(tvBoxHeadersForHost(config.headers, 'api.example.com')['X-Coffee'], 'tea');
    expect(tvBoxHeadersForHost(config.headers, 'nope.test'), isEmpty);
    expect(config.hosts.map((h) => '${h.host}=${h.ip}'), ['api.example.com=1.2.3.4', 'cdn.example.com=5.6.7.8']);
    expect(config.proxy.single.proxy, 'http://127.0.0.1:7890');
    expect(tvBoxProxyForHost(config.proxy, 'sub.proxy.test'), 'http://127.0.0.1:7890');
    expect(tvBoxProxyForHost(config.proxy, 'a.test', url: 'https://proxied.test/api/list'), 'http://127.0.0.1:7890');
    expect(tvBoxProxyForHost(config.proxy, 'a.test'), '');
    expect(config.doh.single.url, 'https://dns.example.com/dns-query');
    expect(config.doh.single.ips, ['1.1.1.1']);
    expect(pushed.single['hosts'], {'api.example.com': '1.2.3.4', 'cdn.example.com': '5.6.7.8'});

    await client.home(config.sites.single);
    final apiUri = seen.keys.firstWhere((u) => u.host == 'api.example.com');
    final apiHeaders = seen[apiUri]!;
    expect(apiHeaders['X-Root'], 'yes');
    expect(apiHeaders['X-Coffee'], 'tea');
    expect(apiHeaders['Referer'], 'https://site-own/');
    expect(apiHeaders['X-Site'], '1');
    expect(apiHeaders.containsKey('X-Other'), isFalse);
    // Map-shaped root headers are accepted too.
    final mapHeaders = parseTvBoxRootHeaders({
      '*.map.test': {'Referer': 'https://map.test/'},
    });
    expect(mapHeaders.single.host, '*.map.test');
    expect(mapHeaders.single.headers['Referer'], 'https://map.test/');
  });

  test('play passes config flags as vipFlags to the spider host', () async {
    Map<String, Object?>? playArgs;
    final client = TvBoxClient(
      spiderHost: (site, action, args) async {
        if (action == 'play') playArgs = args;
        return jsonEncode({'url': 'https://cdn.example.com/1.m3u8', 'parse': 0});
      },
    );
    final config = await client.parseTextConfig(
      jsonEncode({
        'flags': ['m3u8', 'json'],
        'sites': [
          {'key': 'jar', 'name': 'JAR', 'type': 3, 'api': 'csp_Wogg', 'jar': 'https://x.example.com/s.jar'},
        ],
      }),
    );
    final play = await client.play(config.sites.single, 'm3u8', 'ep-1');
    expect(play.url, 'https://cdn.example.com/1.m3u8');
    expect(playArgs!['flag'], 'm3u8');
    expect(playArgs!['id'], 'ep-1');
    expect(playArgs!['vipFlags'], ['m3u8', 'json']);
  });

  test('deflate bodies inflate in raw and zlib shapes', () {
    final source = utf8.encode('{"list":[1,2,3]}');
    final raw = ZLibEncoder(raw: true).convert(source);
    final zlib = ZLibEncoder().convert(source);
    expect(utf8.decode(decodeTvBoxDeflateBody(raw)!), '{"list":[1,2,3]}');
    expect(utf8.decode(decodeTvBoxDeflateBody(zlib)!), '{"list":[1,2,3]}');
    expect(decodeTvBoxDeflateBody(utf8.encode('not deflate')), isNull);
  });

  group('cloud drive share links', () {
    test('detects Quark, UC, Baidu and 139 shares with passcodes', () {
      final quark = detectCloudShare('https://pan.quark.cn/s/abc123XYZ?pwd=9f2k');
      expect(quark, isNotNull);
      expect(quark!.provider, TvBoxCloudProvider.quark);
      expect(quark.shareId, 'abc123XYZ');
      expect(quark.passcode, '9f2k');

      final uc = detectCloudShare('链接：https://drive.uc.cn/s/42e08284433b4 提取码：NZQb 复制内容打开UC网盘');
      expect(uc!.provider, TvBoxCloudProvider.uc);
      expect(uc.shareId, '42e08284433b4');
      expect(uc.passcode, 'NZQb');

      final baidu = detectCloudShare('https://pan.baidu.com/s/1ZJlsIF4s0Euc71AyDM0hnw 提取码: ab12');
      expect(baidu!.provider, TvBoxCloudProvider.baidu);
      expect(baidu.shareId, '1ZJlsIF4s0Euc71AyDM0hnw');
      expect(baidu.passcode, 'ab12');

      final baiduInit = detectCloudShare('https://pan.baidu.com/share/init?surl=ZJlsIF4s0Euc71AyDM0hnw&pwd=ab12');
      expect(baiduInit!.provider, TvBoxCloudProvider.baidu);
      expect(baiduInit.shareId, 'ZJlsIF4s0Euc71AyDM0hnw');
      expect(baiduInit.passcode, 'ab12');

      final mobile = detectCloudShare('https://yun.139.com/shareweb/#/w/i/2qidG1XEkUKi0 提取码:d78q');
      expect(mobile!.provider, TvBoxCloudProvider.mobile139);
      expect(mobile.shareId, '2qidG1XEkUKi0');
      expect(mobile.passcode, 'd78q');

      final mobilePwd = detectCloudShare('https://yun.139.com/shareweb/#/w/i/2qidG1XEkUKi0?pwd=d78q');
      expect(mobilePwd!.provider, TvBoxCloudProvider.mobile139);
      expect(mobilePwd.shareId, '2qidG1XEkUKi0');
      expect(mobilePwd.passcode, 'd78q');

      final mobileQuery = detectCloudShare('https://yun.139.com/shareweb/index.html?linkID=2xTrGM6yFun6u&pwd=f6ro');
      expect(mobileQuery!.provider, TvBoxCloudProvider.mobile139);
      expect(mobileQuery.shareId, '2xTrGM6yFun6u');
      expect(mobileQuery.passcode, 'f6ro');
    });

    test('detects push_agent wrapped and local proxy links', () {
      final wrapped = detectCloudShare(
        'http://127.0.0.1:10079?do=push_agent&api=python&type=m3u8&url=https%3A%2F%2Fpan.quark.cn%2Fs%2FpushedId%3Fpwd%3Dq1w2',
      );
      expect(wrapped!.provider, TvBoxCloudProvider.quark);
      expect(wrapped.shareId, 'pushedId');
      expect(wrapped.passcode, 'q1w2');

      final paramId = detectCloudShare('push_agent://quark?share_id=directId&pwd=z9y8');
      expect(paramId!.provider, TvBoxCloudProvider.quark);
      expect(paramId.shareId, 'directId');
      expect(paramId.passcode, 'z9y8');

      final local = detectCloudShare('http://127.0.0.1:10079/1/0/null/https://drive.uc.cn/s/ucProxyId');
      expect(local!.provider, TvBoxCloudProvider.uc);
      expect(local.shareId, 'ucProxyId');

      expect(detectCloudShare('https://example.com/watch/1'), isNull);
      expect(detectCloudShare(''), isNull);
    });

    test('cloud episode urls round-trip share and file fields', () {
      const share = TvBoxCloudShare(provider: TvBoxCloudProvider.quark, shareId: 'abc', passcode: 'pp');
      const episode = TvBoxCloudEpisode(
        name: '第1集',
        index: 0,
        fileId: 'fid1',
        fileToken: 'tok1',
        fileName: '第1集.mp4',
        path: '/剧/第1集.mp4',
        parentPath: 'dir1',
        size: 1234,
      );
      final url = encodeTvBoxCloudEpisodeUrl(share, episode);
      expect(isTvBoxCloudEpisodeUrl(url), isTrue);
      final parsed = parseTvBoxCloudEpisodeUrl(url);
      expect(parsed, isNotNull);
      expect(parsed!.share.provider, TvBoxCloudProvider.quark);
      expect(parsed.share.shareId, 'abc');
      expect(parsed.share.passcode, 'pp');
      expect(parsed.episode.fileId, 'fid1');
      expect(parsed.episode.fileToken, 'tok1');
      expect(parsed.episode.name, '第1集');
      expect(parsed.episode.fileName, '第1集.mp4');
      expect(parsed.episode.path, '/剧/第1集.mp4');
      expect(parsed.episode.parentPath, 'dir1');
      expect(parseTvBoxCloudEpisodeUrl('https://pan.quark.cn/s/abc'), isNull);
    });
  });
}
