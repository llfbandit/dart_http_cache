import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http_cache_core/http_cache_core.dart';
import 'package:test/test.dart';

import 'http_cache_client_cache_call_mocks.dart';

void main() {
  late CacheStore store;
  late CacheOptions options;

  setUp(() async {
    store = MemCacheStore();
    await store.clean();
    options = CacheOptions(store: store);
  });

  test('Fetch with cipher', () async {
    final cipherOptions = options.copyWith(
      cipher: CacheCipher(
        decrypt: (bytes) =>
            Future.value(bytes.reversed.toList(growable: false)),
        encrypt: (bytes) =>
            Future.value(bytes.reversed.toList(growable: false)),
      ),
    );

    var resp = await getOk(cipherOptions);
    final key = options.keyBuilder(url: resp.request!.url);
    expect(await store.exists(key), isTrue);
    expect(jsonDecode(resp.body)['path'], equals('/ok'));

    resp = await getOk(cipherOptions);
    expect(await store.exists(key), isTrue);
    expect(jsonDecode(resp.body)['path'], equals('/ok'));
  });

  test('Fetch 200', () async {
    final resp = await getOk(options);

    expect(jsonDecode(resp.body)['path'], equals('/ok'));
    expect(resp.statusCode, equals(200));
    final key = options.keyBuilder(url: resp.request!.url);
    expect(await store.exists(key), isTrue);
  });

  test('Fetch 304', () async {
    final resp = await getOk(options);

    final key = options.keyBuilder(url: resp.request!.url);
    expect(await store.exists(key), isTrue);
    final cacheResp1 = await store.get(key);
    expect(resp.headers[ageHeader], equals('1'));

    final resp304 = await getOk(options);
    expect(resp304.statusCode, equals(200));
    final cacheResp2 = await store.get(key);
    expect(resp304.headers[ageHeader], equals('10'));
    expect(cacheResp1, isNotNull);
    expect(cacheResp2, isNotNull);
    expect(cacheResp2!.eTag, equals('5678'));
    expect(cacheResp2.getHeaders()[ageHeader], equals('10'));
  });

  test('Fetch noCache policy', () async {
    final resp = await getOk(options.copyWith(policy: CachePolicy.noCache));
    expect(resp.statusCode, equals(200));
    final key = options.keyBuilder(url: resp.request!.url);
    expect(await store.exists(key), isFalse);
  });

  test('Fetch force policy', () async {
    // 1st time fetch
    var resp = await getOkNoDirective(
      options.copyWith(policy: CachePolicy.forceCache),
    );
    expect(resp.statusCode, equals(200));
    final key = options.keyBuilder(url: resp.request!.url);
    expect(await store.exists(key), isTrue);
    final cacheResp1 = await store.get(key);

    await Future.delayed(Duration(seconds: 1));

    // 2nd time cache
    resp = await getOkNoDirective(
      options.copyWith(policy: CachePolicy.forceCache),
    );
    expect(resp.statusCode, equals(200));
    final cacheResp2 = await store.get(key);
    expect(cacheResp1, equals(cacheResp2));
    expect(cacheResp1?.responseDate, equals(cacheResp2?.responseDate));

    await Future.delayed(Duration(seconds: 1));

    // 3rd time fetch
    resp = await getOkNoDirective(
      options.copyWith(policy: CachePolicy.refreshForceCache),
    );
    expect(resp.statusCode, equals(200));
    final cacheResp3 = await store.get(key);
    expect(cacheResp1?.requestDate, isNot(equals(cacheResp3?.requestDate)));
    expect(cacheResp1?.responseDate, isNot(equals(cacheResp3?.responseDate)));
  });

  test('Fetch refresh policy', () async {
    var resp = await getOk(options);

    final key = options.keyBuilder(url: resp.request!.url);
    expect(await store.exists(key), isTrue);
    final cacheResp1 = await store.get(key);

    await Future.delayed(Duration(seconds: 1));

    resp = await getOk(
      options.copyWith(
        policy: CachePolicy.refresh,
        maxStale: Duration(minutes: 10),
      ),
    );

    expect(resp.statusCode, equals(200));
    expect(await store.exists(key), isTrue);
    final cacheResp2 = await store.get(key);

    expect(cacheResp1!.date, isNot(equals(cacheResp2!.date)));
  });

  test('Fetch post skip request', () async {
    final resp = await postOk(options);

    expect(resp.statusCode, equals(200));
    expect(jsonDecode(resp.body)['path'], equals('/ok'));

    final key = options.keyBuilder(url: resp.request!.url);
    expect(await store.exists(key), isFalse);
  });

  test('Fetch post doesn\'t skip request', () async {
    final resp = await postOk(options.copyWith(allowPostMethod: true));

    expect(resp.statusCode, equals(200));
    expect(jsonDecode(resp.body)['path'], equals('/ok'));

    final key = options.keyBuilder(url: resp.request!.url);
    expect(await store.exists(key), isTrue);
  });

  test('Fetch hitCacheOnErrorCodes 500', () async {
    var resp = await getOk(options);

    final key = options.keyBuilder(url: resp.request!.url);
    expect(await store.exists(key), isTrue);
    expect(resp.statusCode, equals(200));

    resp = await getOk(
      options.copyWith(hitCacheOnErrorCodes: []),
      headers: {'x-err': '500'},
    );
    expect(resp.statusCode, equals(500));

    resp = await getOk(
      options.copyWith(hitCacheOnErrorCodes: [], policy: CachePolicy.refresh),
      headers: {'x-err': '500'},
    );
    expect(resp.statusCode, equals(500));
  });

  test('Fetch hitCacheOnErrorCodes 500 valid', () async {
    var resp = await getOk(options);

    final key = options.keyBuilder(url: resp.request!.url);
    expect(await store.exists(key), isTrue);

    resp = await getOk(
      options.copyWith(
        hitCacheOnErrorCodes: [500],
        policy: CachePolicy.refresh,
      ),
      headers: {'x-err': '500'},
    );

    expect(resp.statusCode, equals(200));
    expect(jsonDecode(resp.body)['path'], equals('/ok'));
    // The 500's validators must not leak into the cached entry.
    expect((await store.get(key))?.eTag, equals('1234'));
  });

  test('Fetch hitCacheOnNetworkFailure ignores entry past maxStale', () async {
    final staleOptions = options.copyWith(
      maxStale: const Duration(milliseconds: 1),
      hitCacheOnNetworkFailure: true,
    );
    await getException(staleOptions);
    await Future.delayed(const Duration(milliseconds: 10));

    expect(
      () => getException(staleOptions, headers: {'x-err': '500'}),
      throwsA(isA<http.ClientException>()),
    );
  });

  test('Fetch hitCacheOnNetworkFailure valid', () async {
    var resp = await getException(options);

    final key = options.keyBuilder(url: resp.request!.url);
    expect(await store.exists(key), isTrue);

    resp = await getException(
      options.copyWith(hitCacheOnNetworkFailure: true),
      headers: {'x-err': '500'},
    );

    expect(resp.statusCode, equals(200));
    expect(jsonDecode(resp.body)['path'], equals('/exception'));
  });

  test('Fetch Cache-Control', () async {
    final resp = await cacheControl(options);

    final key = options.keyBuilder(url: resp.request!.url);
    expect(await store.exists(key), isTrue);
    final cacheResp1 = await store.get(key);

    await Future.delayed(Duration(seconds: 1));

    var resp304 = await cacheControl(options);
    expect(resp304.statusCode, equals(200));
    expect(await store.exists(key), isTrue);

    final cacheResp2 = await store.get(key);

    expect(cacheResp1?.expires, isNot(equals(cacheResp2?.expires)));
  });

  test('Fetch Cache-Control expired with etag', () async {
    final resp = await cacheControlExpired(options);

    final key = options.keyBuilder(url: resp.request!.url);
    expect(await store.exists(key), isTrue);
    final cacheResp1 = await store.get(key);

    await Future.delayed(Duration(seconds: 1));

    var resp304 = await cacheControlExpired(options);
    expect(resp304.statusCode, equals(200));
    expect(await store.exists(key), isTrue);

    final cacheResp2 = await store.get(key);

    expect(cacheResp1, cacheResp2);
  });

  test('Fetch Cache-Control no-store', () async {
    final resp = await cacheControlNoStore(options);

    final key = options.keyBuilder(url: resp.request!.url);
    expect(await store.exists(key), isFalse);
  });

  test('Fetch max-age', () async {
    final resp = await maxAge(options);

    final key = options.keyBuilder(url: resp.request!.url);
    final cacheResp = await store.get(key);
    expect(cacheResp, isNotNull);

    // We're before max-age: 1
    expect(cacheResp!.isExpired(CacheControl()), isFalse);
    // We're after max-age: 1
    await Future.delayed(const Duration(seconds: 1));
    expect(cacheResp.isExpired(CacheControl()), isTrue);
  });

  test('Skip downloads', () async {
    final resp = await download(options);
    expect(resp.statusCode, equals(200));

    final key = options.keyBuilder(url: resp.request!.url);
    expect(await store.exists(key), isFalse);
  });

  test('304 with evicted entry is passed through without storing', () async {
    final resp200 = await getOk(options);
    final key = options.keyBuilder(url: resp200.request!.url);
    expect(await store.exists(key), isTrue);

    // Evict the entry between requests.
    await store.delete(key);
    expect(await store.exists(key), isFalse);

    // Known etag triggers a 304 from the mock.
    final resp304 = await getOk(options, headers: {ifNoneMatchHeader: '1234'});
    expect(resp304.statusCode, equals(304));
    expect(await store.exists(key), isFalse);
  });

  test(
    'custom keyBuilder: conditional headers are stripped from the key',
    () async {
      final customOptions = CacheOptions(
        store: store,
        keyBuilder:
            ({required Uri url, Map<String, String>? headers, Object? body}) =>
                '${url.path}:${headers?[ifNoneMatchHeader] ?? ''}',
      );

      // Cache miss — key is '/ok:'.
      final resp1 = await getOk(customOptions);
      expect(resp1.statusCode, equals(200));
      expect(await store.exists('/ok:'), isTrue);

      // Revalidation injects if-none-match; the key must stay '/ok:'.
      await getOk(customOptions);
      expect(await store.exists('/ok:'), isTrue);
      expect(await store.exists('/ok:1234'), isFalse);
      expect(await store.exists('/ok:5678'), isFalse);
    },
  );

  test(
    'repeated cache hits within half window do not rewrite the store',
    () async {
      final opts = CacheOptions(
        store: store,
        policy: CachePolicy.forceCache,
        maxStale: const Duration(minutes: 10),
      );

      await getOkNoDirective(opts);
      final key = opts.keyBuilder(url: Uri.http('ok.org', '/ok-nodirective'));
      final cache1 = await store.get(key);

      await Future.delayed(const Duration(milliseconds: 5));
      await getOkNoDirective(opts);
      await getOkNoDirective(opts);

      final cache2 = await store.get(key);
      expect(cache2!.maxStale, equals(cache1!.maxStale));
    },
  );

  test('send() caches a cacheable GET and revalidates from cache', () async {
    final resp = await sendGet(options);
    expect(resp.statusCode, equals(200));

    final key = options.keyBuilder(url: resp.request!.url);
    expect(await store.exists(key), isTrue);

    // Second send revalidates against the stored entry (age refreshed to 10).
    final resp2 = await sendGet(options);
    expect(resp2.headers[ageHeader], equals('10'));
  });

  test('non-ClientException network error falls back to cache', () async {
    final failOptions = options.copyWith(hitCacheOnNetworkFailure: true);

    final resp = await getNonClientError(failOptions);
    final key = options.keyBuilder(url: resp.request!.url);
    expect(await store.exists(key), isTrue);

    final cached = await getNonClientError(
      failOptions,
      headers: {'x-err': '1'},
    );
    expect(cached.statusCode, equals(200));
    expect(jsonDecode(cached.body)['path'], equals('/ok'));
  });

  group('store failure', () {
    test('get throwing falls back to the network', () async {
      final failing = _FailingStore()..failGet = true;
      final resp = await getOk(CacheOptions(store: failing));
      expect(resp.statusCode, equals(200));
      expect(jsonDecode(resp.body)['path'], equals('/ok'));
    });

    test('set throwing still returns the response', () async {
      final failing = _FailingStore()..failSet = true;
      final resp = await getOk(CacheOptions(store: failing));
      expect(resp.statusCode, equals(200));
      expect(jsonDecode(resp.body)['path'], equals('/ok'));
    });

    test('failed maxStale write still serves the cache hit', () async {
      final failing = _FailingStore();
      final forceOptions = CacheOptions(
        store: failing,
        policy: CachePolicy.forceCache,
      );
      await getOk(forceOptions);

      failing.failSet = true;
      // x-err would make the network answer 500: a 200 proves a cache hit.
      final resp = await getOk(
        forceOptions.copyWith(maxStale: const Duration(minutes: 10)),
        headers: {'x-err': '500'},
      );
      expect(resp.statusCode, equals(200));
    });

    test('failed write on 304 still returns the cached body', () async {
      final failing = _FailingStore();
      final failOptions = CacheOptions(store: failing);
      await getOk(failOptions);

      failing.failSet = true;
      final resp = await getOk(failOptions);
      expect(resp.statusCode, equals(200));
      expect(jsonDecode(resp.body)['path'], equals('/ok'));
    });

    test('unreadable entry on 304 serves the validated entry', () async {
      final failing = _FailingStore();
      final failOptions = CacheOptions(store: failing);
      await getOk(failOptions);

      // get #2 builds the conditional request, get #3 would merge the 304.
      failing.failGetAt = 3;
      final resp = await getOk(failOptions);
      expect(resp.statusCode, equals(200));
      expect(resp.request!.headers.containsKey(ifNoneMatchHeader), isFalse);
      expect(jsonDecode(resp.body)['path'], equals('/ok'));
    });

    test('entry evicted before a 304 serves the validated entry', () async {
      final failing = _FailingStore();
      final failOptions = CacheOptions(store: failing);
      await getOk(failOptions);

      failing.missGetAt = 3;
      final resp = await getOk(failOptions);
      expect(resp.statusCode, equals(200));
      expect(jsonDecode(resp.body)['path'], equals('/ok'));
    });

    test('get throwing in error fallback keeps the transport error', () async {
      final failing = _FailingStore()..failGet = true;
      expect(
        () => getException(
          CacheOptions(store: failing, hitCacheOnNetworkFailure: true),
          headers: {'x-err': '500'},
        ),
        throwsA(isA<http.ClientException>()),
      );
    });
  });

  test('keyBuilder headers are case-insensitive', () async {
    final keyOptions = options.copyWith(
      keyBuilder:
          ({required Uri url, Map<String, String>? headers, Object? body}) =>
              '${url.path}:${headers?['accept-language']}',
    );
    await getException(keyOptions, headers: {'Accept-Language': 'fr'});
    expect(await store.exists('/exception:fr'), isTrue);
  });

  test('Mixed-case If-None-Match is stripped before keyBuilder', () async {
    final keyOptions = options.copyWith(
      keyBuilder:
          ({required Uri url, Map<String, String>? headers, Object? body}) =>
              '${url.path}:${headers?.keys.join(',')}',
    );
    await getException(keyOptions, headers: {'If-None-Match': 'abc'});
    expect(await store.exists('/exception:'), isTrue);
  });
}

class _FailingStore extends MemCacheStore {
  bool failGet = false;
  bool failSet = false;

  /// 1-based index of the get() call that throws / returns null.
  int? failGetAt;
  int? missGetAt;
  int _getCalls = 0;

  @override
  Future<CacheResponse?> get(String key) {
    _getCalls++;
    if (failGet || _getCalls == failGetAt) {
      return Future.error(Exception('Store read failure'));
    }
    if (_getCalls == missGetAt) return Future.value();
    return super.get(key);
  }

  @override
  Future<void> set(CacheResponse response) => failSet
      ? Future.error(Exception('Store write failure'))
      : super.set(response);
}
