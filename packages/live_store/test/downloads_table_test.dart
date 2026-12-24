import 'dart:io';

import 'package:live_store/live_store.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sqlite3;
import 'package:test/test.dart';

import 'support.dart';

void main() {
  test('a fresh store has the downloads table at schema 11', () async {
    final store = await memoryStore();
    addTearDown(store.close);
    expect(store.database.schemaVersion, 11);
    expect(StoreTables.downloads, 'downloads');
    await store.database.run(
      'INSERT INTO downloads (id, source, kind, title, payload, status, created_at, updated_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
      ['d1', 'youtube', 'hls', 'Fixture EP1', '{"url":"https://example.invalid/a.m3u8"}', 'queued', 1, 2],
    );
    final rows = await store.database.rows(
      "SELECT source, kind, status, downloaded_bytes, total_bytes, file_path FROM downloads WHERE id = 'd1'",
    );
    expect(rows.single.read<String>('source'), 'youtube');
    expect(rows.single.read<String>('kind'), 'hls');
    expect(rows.single.read<String>('status'), 'queued');
    // Progress defaults: nothing downloaded, size unknown, no file yet.
    expect(rows.single.read<int>('downloaded_bytes'), 0);
    expect(rows.single.read<int>('total_bytes'), 0);
    expect(rows.single.read<String>('file_path'), '');
  });

  test('schema9 upgrade preserves existing data and creates only the downloads table', () async {
    final dir = await Directory.systemTemp.createTemp('swipeflow-downloads-migration-');
    addTearDown(() => dir.delete(recursive: true));
    var store = await LiveStore.open(dir, cipher: const FakeCipher());
    await store.database.run('INSERT INTO fanqie_shelf (book_id, payload, added_at, updated_at) VALUES (?, ?, ?, ?)', [
      'b1',
      '{"title":"Kept"}',
      1,
      2,
    ]);
    await store.close();
    final path = p.join(dir.path, LiveStore.fileName);
    sqlite3.sqlite3.open(path)
      ..execute('DROP TABLE downloads')
      ..execute('PRAGMA user_version = 9')
      ..close();
    final retained = await File(path).copy(p.join(dir.path, 'retained-schema9.db'));
    final before = await retained.readAsBytes();
    store = await LiveStore.open(dir, cipher: const FakeCipher());
    addTearDown(store.close);
    expect(store.database.schemaVersion, 11);
    expect((await store.database.rows('PRAGMA user_version')).single.read<int>('user_version'), 11);
    final kept = await store.database.rows('SELECT payload FROM fanqie_shelf');
    expect(kept.single.read<String>('payload'), '{"title":"Kept"}');
    expect(await store.database.rows('SELECT * FROM downloads'), isEmpty);
    expect(await retained.readAsBytes(), before);
  });
}
