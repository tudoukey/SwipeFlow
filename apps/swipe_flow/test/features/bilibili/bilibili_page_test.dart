import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:swipe_flow/app/bilibili_gateway.dart';
import 'package:swipe_flow/features/bilibili/bilibili_mine_page.dart';
import 'package:swipe_flow/features/bilibili/bilibili_page.dart';
import 'package:swipe_flow/shared/navigation/home_menu_button.dart';
import 'package:vod_bilibili/vod_bilibili.dart';

void main() {
  BilibiliGatewayClient clientWith(
    Future<({int status, String body})> Function(String, Uri, Map<String, String>, String?) transport,
  ) => BilibiliGatewayClient(
    endpoint: () async => (base: Uri.parse('http://127.0.0.1:9'), token: 'tok'),
    transport: transport,
  );

  testWidgets('recommend shows gateway videos', (tester) async {
    final client = clientWith((method, uri, headers, body) async {
      return switch (uri.path) {
        '/api/bili/recommend' => (
          status: 200,
          body: jsonEncode({
            'items': [
              {
                'aid': 42,
                'bvid': 'BV1',
                'cid': 7,
                'title': '测试视频',
                'cover': '',
                'durationMs': 61000,
                'author': 'UP甲',
                'authorMid': 100,
                'view': 12345,
              },
            ],
          }),
        ),
        '/api/bili/partitions' => (
          status: 200,
          body: jsonEncode({
            'home': [
              {'id': 0, 'name': '推荐'},
              {'id': 1005, 'name': '动画'},
            ],
            'rank': [
              {'id': 0, 'name': '全站'},
            ],
          }),
        ),
        '/api/bili/auth/status' => (
          status: 200,
          body: jsonEncode({
            'loggedIn': false,
            'account': {'mid': 0, 'name': ''},
          }),
        ),
        _ => (status: 404, body: jsonEncode({'error': 'unknown ${uri.path}'})),
      };
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: [bilibiliGatewayProvider.overrideWithValue(client)],
        child: const MaterialApp(home: BilibiliPage()),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('测试视频'), findsOneWidget);
    expect(find.text('UP甲 · 1.2万'), findsOneWidget);
    expect(find.text('1:01'), findsOneWidget);
  });

  testWidgets('mine signed out shows the QR sign-in', (tester) async {
    final client = clientWith((method, uri, headers, body) async {
      return switch (uri.path) {
        '/api/bili/auth/status' => (
          status: 200,
          body: jsonEncode({
            'loggedIn': false,
            'account': {'mid': 0, 'name': ''},
          }),
        ),
        '/api/bili/auth/qr' => (
          status: 200,
          body: jsonEncode({
            'url': 'https://passport.example/q',
            'key': 'k1',
            // 1x1 transparent PNG.
            'qrPngBase64':
                'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8Xw8AAwMCAO+ip1sAAAAASUVORK5CYII=',
          }),
        ),
        '/api/bili/auth/poll' => (
          status: 200,
          body: jsonEncode({
            'status': 'waiting',
            'message': '',
            'account': {'mid': 0, 'name': ''},
          }),
        ),
        _ => (status: 404, body: jsonEncode({'error': 'unknown ${uri.path}'})),
      };
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: [bilibiliGatewayProvider.overrideWithValue(client)],
        child: const MaterialApp(home: BilibiliMinePage()),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(Image), findsOneWidget);
    // Translations are not loaded in this test, so i18n shows the key.
    expect(find.text('bilibili_vod_login_waiting'), findsOneWidget);
    // Leave no periodic timer behind.
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('home actions hide the Android-only gateways off Android', () {
    expect(homeActions(multiView: true, android: true), HomeAction.values);
    expect(homeActions(multiView: false, android: true), [
      HomeAction.search,
      HomeAction.history,
      HomeAction.openLink,
      HomeAction.douyinFeed,
      HomeAction.hongguo,
      HomeAction.bilibili,
      HomeAction.youtube,
    ]);
    expect(homeActions(multiView: true, android: false), [
      HomeAction.search,
      HomeAction.history,
      HomeAction.openLink,
      HomeAction.multiview,
    ]);
  });
}
