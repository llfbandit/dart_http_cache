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

/// Registers the [StreamingCacheStore] test suite.
///
/// [store] is read lazily so it can be created in `setUp`/`setUpAll`.
void streamingStoreTests(StreamingCacheStore Function() store) {
  test('getHeaders skips content', () => getHeadersSkipsContent(store()));
  test('readContent', () => readContent(store()));
  test(
    'readContent never gives a newer content',
    () => readContentNeverNewer(store()),
  );
  test(
    'reader opened before a replacement reads its own content',
    () => readerSurvivesReplacement(store()),
  );
  test('setHeaders keeps content', () => setHeadersKeepsContent(store()));
  test(
    'setHeaders refused once the entry left',
    () => setHeadersRefusedWhenLeft(store()),
  );
  test(
    'setHeaders from the same entry all succeed',
    () => setHeadersSameEntry(store()),
  );
  test('openWrite commit', () => openWriteCommit(store()));
  test('openWrite abort', () => openWriteAbort(store()));
}

/// Response tagged [eTag], see [_body].
CacheResponse _streamedResponse({
  String key = 'foo',
  String eTag = 'an, etag',
  List<int>? headers,
  CachePriority priority = CachePriority.normal,
}) {
  return CacheResponse(
    cacheControl: CacheControl(maxAge: 10),
    content: null,
    date: DateTime.now(),
    eTag: eTag,
    expires: null,
    headers: headers,
    key: key,
    lastModified: null,
    maxStale: null,
    priority: priority,
    requestDate: DateTime.now().subtract(const Duration(milliseconds: 50)),
    responseDate: DateTime.now(),
    url: 'https://foo.com',
    statusCode: 200,
  );
}

/// Content of the response tagged [eTag]: the headers and content of a read
/// must match.
List<int> _body(String eTag) => utf8.encode('body of $eTag');

Future<void> _setTagged(StreamingCacheStore store, String eTag) =>
    store.set(_streamedResponse(eTag: eTag).copyWith(content: _body(eTag)));

Future<void> _writeTagged(StreamingCacheStore store, String eTag) async {
  final sink = await store.openWrite(_streamedResponse(eTag: eTag));
  await sink.add(_body(eTag));
  await sink.commit();
}

Future<List<int>?> _readAll(
  StreamingCacheStore store,
  StreamingEntry entry,
) async {
  final stream = await store.readContent(entry);
  if (stream == null) return null;
  return [for (final chunk in await stream.toList()) ...chunk];
}

Future<StreamingEntry> _entry(
  StreamingCacheStore store, [
  String key = 'foo',
]) async => (await store.getHeaders(key))!;

/// The stored entry is one response: its content matches its headers.
Future<void> _expectConsistent(StreamingCacheStore store) async {
  final entry = await _entry(store);
  expect(await _readAll(store, entry), _body(entry.response.eTag!));
}

Future<void> getHeadersSkipsContent(StreamingCacheStore store) async {
  expect(await store.getHeaders('foo'), isNull);

  final headers = utf8.encode(jsonEncode({'a': 'b'}));
  await addFooResponse(store, headers: headers);

  final full = await store.get('foo');
  final resp = (await _entry(store)).response;
  expect(resp.content, isNull);
  expect(resp.eTag, full!.eTag);
  expect(resp.headers, headers);
  expect(resp.url, full.url);
  expect(resp.statusCode, full.statusCode);
  expect(resp.priority, full.priority);
}

Future<void> readContent(StreamingCacheStore store) async {
  await addFooResponse(store);
  final entry = await _entry(store);
  expect(utf8.decode((await _readAll(store, entry))!), 'fooéèàç');

  // Several chunks.
  final big = List<int>.generate(300 * 1024, (i) => i % 251);
  await store.set(_streamedResponse(key: 'big').copyWith(content: big));
  expect(await _readAll(store, await _entry(store, 'big')), big);

  await store.set(_streamedResponse(key: 'none'));
  expect(await _readAll(store, await _entry(store, 'none')), isEmpty);

  // Gone.
  await store.delete('foo');
  expect(await store.readContent(entry), isNull);
}

Future<void> readContentNeverNewer(StreamingCacheStore store) async {
  for (final replace in [_setTagged, _writeTagged]) {
    await _setTagged(store, 'v1');
    final entry = await _entry(store);
    await replace(store, 'v2');

    // Its own content, or none: never v2 with the headers of v1.
    expect(await _readAll(store, entry), anyOf(isNull, _body('v1')));
    await _expectConsistent(store);
  }

  // Stream taken before the replacement, listened after.
  await _setTagged(store, 'v1');
  final stream = (await store.readContent(await _entry(store)))!;
  await _setTagged(store, 'v2');
  final chunks = <int>[];
  try {
    await stream.forEach(chunks.addAll);
    expect(chunks, _body('v1'));
  } catch (_) {
    expect(chunks, isEmpty, reason: 'fails before its first chunk only');
  }
}

Future<void> readerSurvivesReplacement(StreamingCacheStore store) async {
  // Several chunks, so the reader is paused in the middle.
  final big = List<int>.generate(300 * 1024, (i) => i % 251);
  await store.set(_streamedResponse(eTag: 'big').copyWith(content: big));

  final read = <int>[];
  final firstChunk = Completer<void>();
  final done = Completer<void>();
  final sub = (await store.readContent(await _entry(store)))!.listen(
    (chunk) {
      read.addAll(chunk);
      if (!firstChunk.isCompleted) firstChunk.complete();
    },
    onDone: done.complete,
    onError: done.completeError,
  );
  await firstChunk.future;
  sub.pause();

  // Replaced twice while read. Each may be refused by the store (e.g. files
  // held open on Windows), never mixed.
  for (final eTag in ['v2', 'v3']) {
    try {
      await (eTag == 'v2' ? _writeTagged : _setTagged)(store, eTag);
    } catch (_) {}
  }
  final current = await _entry(store);
  if (current.response.eTag != 'big') await _expectConsistent(store);

  sub.resume();
  await done.future;
  expect(read, big);
}

Future<void> setHeadersKeepsContent(StreamingCacheStore store) async {
  await addFooResponse(store, priority: CachePriority.low);
  final entry = await _entry(store);

  // Longer, then shorter fields than the stored ones.
  for (final eTag in ['a much longer etag than before', 'e']) {
    final updated = _streamedResponse(
      eTag: eTag,
      headers: utf8.encode(jsonEncode({'etag': eTag})),
      priority: CachePriority.high,
    );
    expect(await store.setHeaders(entry, updated), isTrue);

    final resp = await store.get('foo');
    expect(resp!.eTag, eTag);
    expect(resp.priority, CachePriority.high);
    expect(utf8.decode(resp.headers!), jsonEncode({'etag': eTag}));
    expect(utf8.decode(resp.content!), 'fooéèàç');
  }

  // Same content: the entry read before is still readable.
  expect(utf8.decode((await _readAll(store, entry))!), 'fooéèàç');
}

Future<void> setHeadersRefusedWhenLeft(StreamingCacheStore store) async {
  // Deleted.
  await _setTagged(store, 'v1');
  final deleted = await _entry(store);
  await store.delete('foo');
  expect(
    await store.setHeaders(deleted, _streamedResponse(eTag: 'v1')),
    isFalse,
  );
  expect(await store.exists('foo'), isFalse);

  // Replaced.
  for (final replace in [_setTagged, _writeTagged]) {
    await _setTagged(store, 'v1');
    final entry = await _entry(store);
    await replace(store, 'v2');

    expect(
      await store.setHeaders(entry, _streamedResponse(eTag: 'v1')),
      isFalse,
    );
    expect((await _entry(store)).response.eTag, 'v2');
    await _expectConsistent(store);
  }
}

Future<void> setHeadersSameEntry(StreamingCacheStore store) async {
  // Two revalidations of the same content.
  await _setTagged(store, 'v1');
  final entry = await _entry(store);

  final results = await Future.wait([
    for (final name in ['first', 'second'])
      store.setHeaders(
        entry,
        _streamedResponse(eTag: 'v1', headers: utf8.encode(name)),
      ),
  ]);
  expect(results, [isTrue, isTrue]);

  final stored = await _entry(store);
  expect(utf8.decode(stored.response.headers!), anyOf('first', 'second'));
  await _expectConsistent(store);
}

Future<void> openWriteCommit(StreamingCacheStore store) async {
  await addFooResponse(store, priority: CachePriority.low);

  final sink = await store.openWrite(
    _streamedResponse(eTag: 'new', priority: CachePriority.high),
  );
  await sink.add(utf8.encode('ab'));
  await sink.add(utf8.encode('cd'));

  // Not published before commit.
  expect((await store.get('foo'))!.eTag, 'an, etag');

  await sink.commit();

  final resp = await store.get('foo');
  expect(resp!.eTag, 'new');
  expect(resp.priority, CachePriority.high);
  expect(utf8.decode(resp.content!), 'abcd');
  expect(() => sink.add([1]), throwsStateError);
}

Future<void> openWriteAbort(StreamingCacheStore store) async {
  final sink = await store.openWrite(_streamedResponse());
  await sink.add(utf8.encode('ab'));
  await sink.abort();
  expect(await store.exists('foo'), isFalse);

  await addFooResponse(store);
  final replaced = await store.openWrite(_streamedResponse(eTag: 'new'));
  await replaced.add(utf8.encode('ab'));
  await replaced.abort();
  expect((await store.get('foo'))!.eTag, 'an, etag');
}
