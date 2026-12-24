import 'dart:io';

import 'package:live_store/live_store.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sqlite3;
import 'package:test/test.dart';

import 'support.dart';

void main() {
  test('a fresh store has the bilibili local marks table at schema 11', () async {
    final store = await memoryStore();
    addTearDown(store.close);
    expect(store.database.schemaVersion, 11);
    expect(StoreTables.bilibiliLocalMarks, 'bilibili_local_marks');
    await store.database.run('INSERT INTO bilibili_local_marks (kind, bvid, payload, at) VALUES (?, ?, ?, ?)', [
      'history',
      'BV1fixture',
      '{"title":"Kept"}',
      3,
    ]);
    final rows = await store.database.rows(
      "SELECT payload, at FROM bilibili_local_marks WHERE kind = 'history' AND bvid = 'BV1fixture'",
    );
    expect(rows.single.read<String>('payload'), '{"title":"Kept"}');
    expect(rows.single.read<int>('at'), 3);
  });

  test('schema10 upgrade preserves existing data and creates only the bilibili table', () async {
    final dir = await Directory.systemTemp.createTemp('swipeflow-bilibili-migration-');
    addTearDown(() => dir.delete(recursive: true));
    var store = await LiveStore.open(dir, cipher: const FakeCipher());
    await store.database.run(
      'INSERT INTO downloads (id, source, kind, title, payload, status, created_at, updated_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
      ['d1', 'youtube', 'hls', 'Kept', '{}', 'queued', 1, 2],
    );
    await store.close();
    final path = p.join(dir.path, LiveStore.fileName);
    sqlite3.sqlite3.open(path)
      ..execute('DROP TABLE bilibili_local_marks')
      ..execute('PRAGMA user_version = 10')
      ..close();
    final retained = await File(path).copy(p.join(dir.path, 'retained-schema10.db'));
    final before = await retained.readAsBytes();
    store = await LiveStore.open(dir, cipher: const FakeCipher());
    addTearDown(store.close);
    expect(store.database.schemaVersion, 11);
    expect((await store.database.rows('PRAGMA user_version')).single.read<int>('user_version'), 11);
    final kept = await store.database.rows('SELECT title FROM downloads');
    expect(kept.single.read<String>('title'), 'Kept');
    expect(await store.database.rows('SELECT * FROM bilibili_local_marks'), isEmpty);
    expect(await retained.readAsBytes(), before);
  });
}
