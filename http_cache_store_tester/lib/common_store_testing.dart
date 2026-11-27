import 'dart:async';
import 'dart:convert';

import 'package:http_cache_core/http_cache_core.dart';
import 'package:test/test.dart';

/// Registers the common [CacheStore] test suite.
///
/// [store] is read lazily so it can be created in `setUp`/`setUpAll`.
/// Set [persistent] when data must survive [CacheStore.close].
void commonStoreTests(CacheStore Function() store, {required bool persistent}) {
  test('Empty by default', () => emptyByDefault(store()));
  test('Add item', () => addItem(store()));
  test('Get item', () => getItem(store()));
  test('Delete item', () => deleteItem(store()));
  test('Clean', () => clean(store()));
  test('Clean stale only', () => cleanStaleOnly(store()));
  test('Expires', () => expires(store()));
  test('LastModified', () => lastModified(store()));
  test('Cache-Control round trip', () => cacheControlRoundTrip(store()));
  test('pathExists', () => pathExists(store()));
  test('deleteFromPath', () => deleteFromPath(store()));
  test('deleteFromPath many entries', () => deleteFromPathManyEntries(store()));
  test('getFromPath', () => getFromPath(store()));
  test(
    'Concurrent access',
    () => concurrentAccess(store()),
    timeout: Timeout(Duration(minutes: 2)),
  );
  test('Concurrent set on same key', () => concurrentSetSameKey(store()));
  if (persistent) {
    test('Reopen after close', () => reopenAfterClose(store()));
  }
}

Future<void> addFooResponse(
  CacheStore store, {
  String key = 'foo',
  CacheControl? cacheControl,
  DateTime? expires,
  String? lastModified,
  List<int>? headers,
  DateTime? maxStale,
  String url = 'https://foo.com',
  CachePriority priority = CachePriority.normal,
}) {
  final resp = CacheResponse(
    cacheControl: cacheControl ?? CacheControl(),
    content: utf8.encode('fooéèàç'),
    date: DateTime.now(),
    eTag: 'an, etag',
    expires: expires,
    headers: headers,
    key: key,
    lastModified: lastModified,
    maxStale: maxStale,
    priority: priority,
    requestDate: DateTime.now().subtract(const Duration(milliseconds: 50)),
    responseDate: DateTime.now(),
    url: url,
    statusCode: 200,
  );

  return store.set(resp);
}

Future<void> emptyByDefault(CacheStore store) async {
  expect(await store.exists('foo'), isFalse);
  expect(await store.get('foo'), isNull);
}

Future<void> addItem(CacheStore store) async {
  await addFooResponse(store, priority: CachePriority.low);
  var resp = await store.get('foo');
  expect(resp?.priority, CachePriority.low);

  await addFooResponse(store, priority: CachePriority.normal);
  resp = await store.get('foo');
  expect(resp?.priority, CachePriority.normal);

  await addFooResponse(store, priority: CachePriority.high);
  resp = await store.get('foo');
  expect(resp?.priority, CachePriority.high);
}

Future<void> getItem(CacheStore store) async {
  final headers = utf8.encode(
    jsonEncode({
      contentTypeHeader: [jsonContentType],
    }),
  );
  final cacheControl = CacheControl(maxAge: 10, privacy: 'public');
  final expires = DateTime.now();
  final lastModified = HttpDate.format(DateTime.now());

  await addFooResponse(
    store,
    maxStale: DateTime.now().add(const Duration(days: 1)),
    headers: headers,
    cacheControl: cacheControl,
    priority: CachePriority.high,
    expires: expires,
    lastModified: lastModified,
  );

  final resp = await store.get('foo');
  expect(resp, isNotNull);
  expect(resp?.key, equals('foo'));
  expect(resp?.url, equals('https://foo.com'));
  expect(resp?.eTag, equals('an, etag'));
  expect(resp?.lastModified, lastModified);
  expect(resp?.maxStale, isNotNull);
  expect(resp?.content, equals(utf8.encode('fooéèàç')));
  expect(resp?.headers, equals(headers));
  expect(resp?.priority, CachePriority.high);
  expect(resp?.cacheControl, equals(cacheControl));
  expect(resp?.statusCode, equals(200));
  expect(
    resp!.expires!.millisecondsSinceEpoch ~/ 1000,
    equals(expires.millisecondsSinceEpoch ~/ 1000),
  );
}

Future<void> deleteItem(CacheStore store) async {
  await addFooResponse(store);
  expect(await store.exists('foo'), isTrue);

  await store.delete('foo');
  expect(await store.exists('foo'), isFalse);
  await store.delete('foo'); // check for non exception

  await addFooResponse(
    store,
    maxStale: DateTime.now().add(const Duration(days: 1)),
  );
  expect(await store.exists('foo'), isTrue);

  await store.delete('foo', staleOnly: true);
  expect(await store.exists('foo'), isTrue);
}

Future<void> clean(CacheStore store) async {
  await addFooResponse(
    store,
    key: 'not-stale',
    maxStale: DateTime.now().add(const Duration(days: 1)),
  );
  await addFooResponse(
    store,
    key: 'stale',
    maxStale: DateTime.now().subtract(const Duration(days: 1)),
  );

  expect(await store.exists('not-stale'), isTrue);
  expect(await store.exists('stale'), isTrue);

  await store.clean(priorityOrBelow: CachePriority.low);
  expect(await store.exists('not-stale'), isTrue);
  expect(await store.exists('stale'), isTrue);

  await store.clean(staleOnly: true);
  expect(await store.exists('not-stale'), isTrue);
  expect(await store.exists('stale'), isFalse);

  await store.clean();
  expect(await store.exists('not-stale'), isFalse);
  expect(await store.exists('stale'), isFalse);
}

Future<void> expires(CacheStore store) async {
  final now = DateTime.now();
  await addFooResponse(store, expires: DateTime.now());
  final resp = await store.get('foo');
  expect(
    resp!.expires!.subtract(
      Duration(
        milliseconds: resp.expires!.millisecond,
        microseconds: resp.expires!.microsecond,
      ),
    ),
    equals(
      now.subtract(
        Duration(milliseconds: now.millisecond, microseconds: now.microsecond),
      ),
    ),
  );
}

Future<void> lastModified(CacheStore store) async {
  final lastModified = 'Wed, 21 Oct 2015 07:28:00 GMT';

  await addFooResponse(store, lastModified: lastModified);
  final resp = await store.get('foo');
  expect(resp!.lastModified, equals(lastModified));
}

Future<void> concurrentAccess(CacheStore store) async {
  final lastModified = 'Wed, 21 Oct 2015 07:28:00 GMT';

  final max = 3000;

  // Wait for every operation, so none leaks into the next test.
  await Future.wait([
    for (var i = 1; i <= max; i++)
      () async {
        final key = i % 3 == 0 ? 'bar' : 'foo';
        await addFooResponse(store, key: key, lastModified: lastModified);
        await store.get(key);

        if (i % 3 == 0) {
          await store.exists(key);
        } else if (i % 4 == 0) {
          await store.clean();
        } else if (i % 5 == 0) {
          await store.delete(key);
        }
      }(),
  ]);
}

void pathExists(CacheStore store) {
  // Match regex with no query params
  expect(store.pathExists('/foo', RegExp('/foo')), isTrue);
  expect(store.pathExists('/foo', RegExp('/bar')), isFalse);

  // Match with null query params (matches all query params)
  expect(
    store.pathExists(
      Uri(path: '/foo', queryParameters: {'bar': 'foobar'}).toString(),
      RegExp('/foo'),
      queryParams: null,
    ),
    isTrue,
  );

  // Match with null value query param (matches key with any value)
  expect(
    store.pathExists(
      Uri(path: '/foo', queryParameters: {'bar': 'foobar'}).toString(),
      RegExp('/foo'),
      queryParams: {'bar': null},
    ),
    isTrue,
  );

  // Match with exact query params
  expect(
    store.pathExists(
      Uri(path: '/foo', queryParameters: {'bar': 'foobar'}).toString(),
      RegExp('/foo'),
      queryParams: {'bar': 'foobar'},
    ),
    isTrue,
  );

  // No match on different query param value
  expect(
    store.pathExists(
      Uri(path: '/foo', queryParameters: {'bar': 'foobar'}).toString(),
      RegExp('/foo'),
      queryParams: {'bar': 'baz'},
    ),
    isFalse,
  );

  // No match on query params with different values
  expect(
    store.pathExists(
      Uri(
        path: '/foo',
        queryParameters: {'bar': 'foo', 'qux': 'bar'},
      ).toString(),
      RegExp('/foo'),
      queryParams: {'bar': 'foo', 'qux': 'foo'},
    ),
    isFalse,
  );
}

Future<void> deleteFromPath(CacheStore store) async {
  await addFooResponse(store);
  expect(await store.exists('foo'), isTrue);
  await store.deleteFromPath(RegExp('https://foo.com'));
  expect(await store.exists('foo'), isFalse);

  await addFooResponse(store, url: 'https://foo.com?bar=bar');
  expect(await store.exists('foo'), isTrue);
  await store.deleteFromPath(
    RegExp('https://foo.com'),
    queryParams: {'bar': null},
  );
  expect(await store.exists('foo'), isFalse);

  await addFooResponse(store, url: 'https://foo.com?bar=bar');
  expect(await store.exists('foo'), isTrue);
  await store.deleteFromPath(
    RegExp('https://foo.com'),
    queryParams: {'bar': 'bar'},
  );
  expect(await store.exists('foo'), isFalse);

  await addFooResponse(store, url: 'https://foo.com?bar=bar');
  expect(await store.exists('foo'), isTrue);
  await store.deleteFromPath(
    RegExp('https://foo.com'),
    queryParams: {'bar': 'foobar'},
  );
  expect(await store.exists('foo'), isTrue);
}

Future<void> getFromPath(CacheStore store) async {
  await addFooResponse(store);
  var list = await store.getFromPath(RegExp('https://foo.com'));
  expect(list.length, 1);

  await addFooResponse(store, url: 'https://foo.com?bar=bar');
  list = await store.getFromPath(
    RegExp('https://foo.com'),
    queryParams: {'bar': null},
  );
  expect(list.length, 1);

  await addFooResponse(store, url: 'https://foo.com?bar=bar');
  list = await store.getFromPath(
    RegExp('https://foo.com'),
    queryParams: {'bar': 'bar'},
  );
  expect(list.length, 1);

  await addFooResponse(store, url: 'https://foo.com?bar=bar');
  list = await store.getFromPath(
    RegExp('https://foo.com'),
    queryParams: {'bar': 'foobar'},
  );
  expect(list.length, 0);
}

Future<void> deleteFromPathManyEntries(CacheStore store) async {
  // More entries than a typical paging size.
  for (var i = 0; i < 25; i++) {
    await addFooResponse(store, key: 'foo$i');
  }
  await store.deleteFromPath(RegExp('https://foo.com'));
  expect(await store.getFromPath(RegExp('.*')), isEmpty);
}

Future<void> cacheControlRoundTrip(CacheStore store) async {
  final cacheControl = CacheControl(
    maxAge: 10,
    privacy: 'private',
    noCache: true,
    noStore: true,
    other: ['stale-while-revalidate=30'],
    maxStale: 20,
    minFresh: 5,
    mustRevalidate: true,
  );
  await addFooResponse(store, cacheControl: cacheControl);

  final resp = await store.get('foo');
  expect(resp?.cacheControl.maxAge, 10);
  expect(resp?.cacheControl.privacy, 'private');
  expect(resp?.cacheControl.noCache, isTrue);
  expect(resp?.cacheControl.noStore, isTrue);
  expect(resp?.cacheControl.other, ['stale-while-revalidate=30']);
  expect(resp?.cacheControl.maxStale, 20);
  expect(resp?.cacheControl.minFresh, 5);
  expect(resp?.cacheControl.mustRevalidate, isTrue);
}

Future<void> concurrentSetSameKey(CacheStore store) async {
  await Future.wait([
    addFooResponse(store),
    addFooResponse(store),
    addFooResponse(store),
  ]);
  expect(await store.getFromPath(RegExp('.*')), hasLength(1));

  await store.delete('foo');
  expect(await store.exists('foo'), isFalse);
}

Future<void> cleanStaleOnly(CacheStore store) async {
  final past = DateTime.now().subtract(const Duration(days: 1));
  final future = DateTime.now().add(const Duration(days: 1));
  await addFooResponse(store, key: 'stale', maxStale: past);
  await addFooResponse(store, key: 'fresh', maxStale: future);
  await addFooResponse(store, key: 'noMaxStale');

  await store.clean(staleOnly: true);
  expect(await store.exists('stale'), isFalse);
  expect(await store.exists('fresh'), isTrue);
  expect(await store.exists('noMaxStale'), isTrue);
}

/// For persistent stores only: data must survive [CacheStore.close].
Future<void> reopenAfterClose(CacheStore store) async {
  await addFooResponse(store);
  await store.close();
  expect(await store.exists('foo'), isTrue);
}
