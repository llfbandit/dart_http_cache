import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http_cache_core/http_cache_core.dart';
import 'package:http_cache_file_store/http_cache_file_store.dart';
import 'package:http_cache_store_tester/common_store_testing.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

void main() {
  late FileCacheStore store;
  final dirPath = '${Directory.current.path}/test/data/file_store';
  final fooFile = File(path.join(dirPath, CachePriority.normal.name, 'foo'));

  setUpAll(() {
    store = FileCacheStore(dirPath, cleanInterval: null);
  });

  setUp(() async {
    await store.clean();
  });

  tearDownAll(() async {
    await store.close();
  });

  commonStoreTests(() => store, persistent: true);
  streamingStoreTests(() => store);

  Future<StreamingEntry> entry() async => (await store.getHeaders('foo'))!;

  Future<bool> setETag(StreamingEntry from, String eTag, {int pad = 0}) {
    return store.setHeaders(
      from,
      from.response.copyWith(
        eTag: eTag,
        headers: utf8.encode(jsonEncode({'pad': 'x' * pad})),
      ),
    );
  }

  /// Reader of foo paused after its first chunk, holding the file open.
  Future<StreamSubscription<List<int>>> openReader() async {
    await store.set(
      (await store.get(
        'foo',
      ))!.copyWith(content: List<int>.filled(300 * 1024, 1)),
    );
    final opened = Completer<void>();
    final sub = (await store.readContent(await entry()))!.listen(null);
    sub.onData((_) {
      sub.pause();
      if (!opened.isCompleted) opened.complete();
    });
    await opened.future;
    return sub;
  }

  test('openWrite leaves no temp file', () async {
    final tempDir = Directory(path.join(dirPath, '.tmp'));
    await addFooResponse(store);
    final response = (await store.get('foo'))!;

    final committed = await store.openWrite(response);
    await committed.add([1, 2]);
    await committed.commit();

    final aborted = await store.openWrite(response);
    await aborted.add([1, 2]);
    await aborted.abort();

    expect(tempDir.listSync(), isEmpty);
  });

  test('torn record: the last valid one wins, then compacted', () async {
    await addFooResponse(store);
    expect(await setETag(await entry(), 'e2'), isTrue);

    // Crash in the middle of an append.
    fooFile.writeAsBytesSync([80, 0, 0, 0, 1, 2, 3], mode: FileMode.append);
    expect((await entry()).response.eTag, 'e2');

    // Not appended after garbage: rewritten.
    expect(await setETag(await entry(), 'e3'), isTrue);
    final resp = (await store.get('foo'))!;
    expect(resp.eTag, 'e3');
    expect(utf8.decode(resp.content!), 'fooéèàç');
    expect(fooFile.readAsBytesSync().reversed.take(3), isNot([3, 2, 1]));
  });

  test('records are compacted past their size limit', () async {
    await addFooResponse(store);
    final from = await entry();
    for (var i = 0; i < 40; i++) {
      expect(await setETag(from, 'e$i', pad: 8 * 1024), isTrue);
    }

    expect(fooFile.lengthSync(), lessThan(80 * 1024));
    final resp = (await store.get('foo'))!;
    expect(resp.eTag, 'e39');
    expect(utf8.decode(resp.content!), 'fooéèàç');
    // Same content: still readable from the entry read first.
    expect(await (await store.readContent(from))!.toList(), isNotEmpty);
  });

  test('record appended to another entry file is ignored', () async {
    await addFooResponse(store);
    await setETag(await entry(), 'old');
    final old = fooFile.readAsBytesSync();
    final oldRecords = old.sublist(
      32 + ByteData.sublistView(old).getInt64(20, Endian.little),
    );

    await store.set((await store.get('foo'))!.copyWith(eTag: 'new'));
    fooFile.writeAsBytesSync(oldRecords, mode: FileMode.append);

    expect((await entry()).response.eTag, 'new');
  });

  test('corrupted content size', () async {
    await addFooResponse(store);
    final from = await entry();

    final bytes = fooFile.readAsBytesSync();
    ByteData.sublistView(bytes).setInt64(20, 0x7FFFFFF0, Endian.little);
    fooFile.writeAsBytesSync(bytes);

    expect(await setETag(from, 'e2'), isFalse);
    expect(fooFile.existsSync(), isFalse);

    await addFooResponse(store);
    fooFile.writeAsBytesSync(bytes);
    expect(await store.getHeaders('foo'), isNull);
    expect(fooFile.existsSync(), isFalse);
  });

  test('truncated file', () async {
    await addFooResponse(store);
    final bytes = fooFile.readAsBytesSync();
    fooFile.writeAsBytesSync(bytes.sublist(0, bytes.length ~/ 2));

    expect(await store.get('foo'), isNull);
    expect(fooFile.existsSync(), isFalse);
  });

  test('older format file is dropped', () async {
    fooFile.parent.createSync(recursive: true);
    fooFile.writeAsBytesSync(List<int>.generate(200, (i) => i));

    expect(await store.exists('foo'), isFalse);
    expect(await store.get('foo'), isNull);
    expect(fooFile.existsSync(), isFalse);
  });

  group('automatic clean', () {
    final root = '${Directory.current.path}/test/data/auto_clean';
    final now = DateTime.now();

    tearDown(() async {
      final dir = Directory(root);
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    /// Folder [name] with a stale entry, and a marker dated [cleaned].
    Future<String> seed(String name, {DateTime? cleaned}) async {
      final dir = path.join(root, name);
      final seeder = FileCacheStore(dir, cleanInterval: null);
      await addFooResponse(
        seeder,
        key: 'stale',
        maxStale: now.subtract(const Duration(days: 1)),
      );
      await seeder.close();
      if (cleaned != null) {
        File(path.join(dir, '.cleaned'))
          ..writeAsBytesSync(const [])
          ..setLastModifiedSync(cleaned);
      }
      return dir;
    }

    bool hasStale(String dir) =>
        File(path.join(dir, CachePriority.normal.name, 'stale')).existsSync();

    test('runs once per interval, on a call after a delay', () async {
      final never = await seed('never');
      final old = await seed(
        'old',
        cleaned: now.subtract(const Duration(days: 2)),
      );
      final recent = await seed('recent', cleaned: now);
      final future = await seed(
        'future',
        cleaned: now.add(const Duration(days: 1)),
      );
      final disabled = await seed('disabled');
      final reopened = await seed('reopened');
      final explicit = await seed('explicit-first');
      final idle = await seed('idle');

      // Cleaned at once by the app: no automatic clean after.
      final explicitStore = FileCacheStore(explicit);
      await explicitStore.clean(staleOnly: true);
      await addFooResponse(
        explicitStore,
        key: 'stale',
        maxStale: now.subtract(const Duration(days: 1)),
      );

      // Used again after close: still cleaned.
      final reopenedStore = FileCacheStore(reopened);
      await reopenedStore.close();

      final stores = [
        explicitStore,
        reopenedStore,
        FileCacheStore(never),
        FileCacheStore(old),
        FileCacheStore(recent),
        FileCacheStore(future),
        FileCacheStore(disabled, cleanInterval: null),
      ];
      // Never called: never cleaned.
      stores.add(FileCacheStore(idle));
      for (final store in stores) {
        addTearDown(store.close);
      }

      // The clean starts on a call, once the delay is over.
      Future<void> callAll() async {
        for (final store in stores.take(stores.length - 1)) {
          await store.exists('foo');
        }
      }

      await Future<void>.delayed(const Duration(seconds: 1));
      await callAll();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(hasStale(never), isTrue);

      // Waits for the cleans, without a fixed time.
      final limit = DateTime.now().add(const Duration(seconds: 15));
      while ((hasStale(never) ||
              hasStale(old) ||
              hasStale(future) ||
              hasStale(reopened)) &&
          DateTime.now().isBefore(limit)) {
        await callAll();
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(hasStale(never), isFalse);
      expect(hasStale(old), isFalse);
      expect(hasStale(recent), isTrue);
      expect(hasStale(future), isFalse);
      expect(hasStale(disabled), isTrue);
      expect(hasStale(reopened), isFalse);
      expect(hasStale(explicit), isTrue);
      expect(hasStale(idle), isTrue);

      final marker = File(path.join(never, '.cleaned'));
      expect(marker.lastModifiedSync().isAfter(now), isTrue);
    });

    test('clean() saves the clean date', () async {
      final dir = await seed('explicit');
      final s = FileCacheStore(dir, cleanInterval: null);
      addTearDown(s.close);
      await s.clean(staleOnly: true);

      expect(hasStale(dir), isFalse);
      expect(File(path.join(dir, '.cleaned')).existsSync(), isTrue);
    });

    test('partial clean deletes old temp files, keeps the date', () async {
      final dir = await seed('partial');
      final s = FileCacheStore(dir, cleanInterval: null);
      addTearDown(s.close);
      final temp = File(path.join(dir, '.tmp', 'orphan'))
        ..createSync(recursive: true)
        ..setLastModifiedSync(now.subtract(const Duration(hours: 2)));

      await s.clean(priorityOrBelow: CachePriority.low);

      expect(temp.existsSync(), isFalse);
      expect(File(path.join(dir, '.cleaned')).existsSync(), isFalse);
    });
  });

  group('while read (Windows file sharing)', () {
    test('replacement is dropped, never two files', () async {
      await addFooResponse(store, priority: CachePriority.low);
      final lowFile = File(path.join(dirPath, CachePriority.low.name, 'foo'));
      await store.set((await store.get('foo'))!);
      final sub = await openReader();

      await expectLater(
        addFooResponse(store, priority: CachePriority.normal),
        throwsA(isA<FileSystemException>()),
      );
      await sub.cancel();

      expect(lowFile.existsSync(), isTrue);
      expect(fooFile.existsSync(), isFalse);
      expect(Directory(path.join(dirPath, '.tmp')).listSync(), isEmpty);
    });

    test('setHeaders appends', () async {
      await addFooResponse(store);
      final sub = await openReader();

      expect(await setETag(await entry(), 'e2'), isTrue);
      expect((await entry()).response.eTag, 'e2');
      await sub.cancel();
    });

    test('delete hides the entry until clean', () async {
      await addFooResponse(store);
      final sub = await openReader();

      await store.delete('foo');
      expect(await store.exists('foo'), isFalse);
      expect(await store.get('foo'), isNull);
      expect(await store.getHeaders('foo'), isNull);

      await sub.cancel();
      await store.clean();
      expect(fooFile.existsSync(), isFalse);
    });
  }, skip: Platform.isWindows ? false : 'Windows file sharing only');
}
