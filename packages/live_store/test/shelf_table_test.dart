import 'dart:io';

import 'package:live_store/live_store.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sqlite3;
import 'package:test/test.dart';

import 'support.dart';

void main() {
  test('a fresh store has the retained shelf table at schema 9', () async {
    final store = await memoryStore();
    addTearDown(store.close);
    expect(store.database.schemaVersion, 11);
    expect(StoreTables.fanqieShelf, 'fanqie_shelf');
    await store.database.run('INSERT INTO fanqie_shelf (book_id, payload, added_at, updated_at) VALUES (?, ?, ?, ?)', [
      'b1',
      '{"title":"Fixture"}',
      1,
      2,
    ]);
    final rows = await store.database.rows(
      "SELECT payload, chapter_id, chapter_index, chapter_title, scroll_offset, on_shelf FROM fanqie_shelf WHERE book_id = 'b1'",
    );
    expect(rows.single.read<String>('payload'), '{"title":"Fixture"}');
    // Progress defaults: no chapter opened yet.
    expect(rows.single.read<String>('chapter_id'), '');
    expect(rows.single.read<int>('chapter_index'), -1);
    expect(rows.single.read<String>('chapter_title'), '');
    expect(rows.single.read<double>('scroll_offset'), 0);
    expect(rows.single.read<int>('on_shelf'), 1);
  });

  test('schema8 upgrade preserves existing data and creates only the retained shelf table', () async {
    final dir = await Directory.systemTemp.createTemp('swipeflow-shelf-migration-');
    addTearDown(() => dir.delete(recursive: true));
    var store = await LiveStore.open(dir, cipher: const FakeCipher());
    await store.database.run(
      'INSERT INTO overseas_local_marks (kind, platform, item_id, payload, at) VALUES (?, ?, ?, ?, ?)',
      ['collect', 'youtube', 'v1', '{"title":"Kept"}', 1],
    );
    await store.close();
    final path = p.join(dir.path, LiveStore.fileName);
    sqlite3.sqlite3.open(path)
      ..execute('DROP TABLE fanqie_shelf')
      ..execute('PRAGMA user_version = 8')
      ..close();
    final retained = await File(path).copy(p.join(dir.path, 'retained-schema8.db'));
    final before = await retained.readAsBytes();
    store = await LiveStore.open(dir, cipher: const FakeCipher());
    addTearDown(store.close);
    expect(store.database.schemaVersion, 11);
    expect((await store.database.rows('PRAGMA user_version')).single.read<int>('user_version'), 11);
    final kept = await store.database.rows('SELECT payload FROM overseas_local_marks');
    expect(kept.single.read<String>('payload'), '{"title":"Kept"}');
    expect(await store.database.rows('SELECT * FROM fanqie_shelf'), isEmpty);
    expect(await retained.readAsBytes(), before);
  });
}
