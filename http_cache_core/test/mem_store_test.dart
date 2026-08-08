import 'dart:typed_data';

import 'package:http_cache_core/http_cache_core.dart';
import 'package:http_cache_store_tester/common_store_testing.dart';
import 'package:test/test.dart';

void main() {
  late MemCacheStore store;

  setUp(() {
    store = MemCacheStore(maxEntrySize: 100000, maxSize: 500000);
  });

  tearDown(() async {
    await store.close();
  });

  Future<void> storeResponse(
    String key,
    List<int> content,
    List<int>? headers,
  ) {
    final now = DateTime.now();

    return store.set(
      CacheResponse(
        cacheControl: CacheControl(),
        content: content,
        date: now,
        eTag: 'etag/$key',
        expires: null,
        headers: headers,
        key: key,
        lastModified: null,
        maxStale: null,
        priority: CachePriority.normal,
        requestDate: now.subtract(const Duration(milliseconds: 50)),
        responseDate: now,
        url: 'https://foo.com',
        statusCode: 200,
      ),
    );
  }

  test('Exceeds maxSize', () async {
    final content = Uint8List(100000);

    for (var i = 0; i < 50; ++i) {
      await storeResponse('foo_$i', content, null);
    }

    var valid = <String>[];
    var recycled = <String>[];
    for (var i = 0; i < 50; ++i) {
      final resp = await store.get('foo_$i');
      if (resp != null) {
        valid.add('foo_$i');
      } else {
        recycled.add('foo_$i');
      }
    }

    expect(valid.length, equals(5), reason: 'valid entries length');
    expect(valid.first, equals('foo_45'), reason: 'valid entries first');
    expect(valid.last, equals('foo_49'), reason: 'valid entries last');

    expect(recycled.length, equals(45), reason: 'recycled entries length');
    expect(recycled.first, equals('foo_0'), reason: 'recycled entries first');
    expect(recycled.last, equals('foo_44'), reason: 'recycled entries last');
  });

  test('maxEntrySize at max', () async {
    await storeResponse('foo1', Uint8List(100000), null);
    expect(await store.exists('foo1'), isTrue);

    await storeResponse('foo2', Uint8List(99998), Uint8List(2));
    expect(await store.exists('foo2'), isTrue);
  });

  test('maxEntrySize above max', () async {
    await storeResponse('foo1', Uint8List(100001), null);
    expect(await store.exists('foo1'), isFalse);

    await storeResponse('foo2', Uint8List(99998), Uint8List(3));
    expect(await store.exists('foo2'), isFalse);
  });

  test('pathExists does not throw on a malformed url', () {
    expect(
      store.pathExists('http://[bad', RegExp('.*'), queryParams: {'a': null}),
      isFalse,
    );
    expect(store.pathExists('http://[bad', RegExp('.*')), isTrue);
  });

  test('pathExists matches any value of a repeated query key', () {
    const url = 'https://ok.org/items?tag=a&tag=b';
    expect(
      store.pathExists(url, RegExp('items'), queryParams: {'tag': 'a'}),
      isTrue,
    );
    expect(
      store.pathExists(url, RegExp('items'), queryParams: {'tag': 'b'}),
      isTrue,
    );
    expect(
      store.pathExists(url, RegExp('items'), queryParams: {'tag': 'c'}),
      isFalse,
    );
  });

  commonStoreTests(() => store, persistent: false);
}
