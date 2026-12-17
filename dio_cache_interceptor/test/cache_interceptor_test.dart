import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio_cache_interceptor/dio_cache_interceptor.dart';
import 'package:test/test.dart';

import 'mock_httpclient_adapter.dart';

void main() {
  late Dio dio;
  late CacheStore store;
  late CacheOptions options;

  setUp(() async {
    dio = Dio(
      BaseOptions(
        sendTimeout: Duration(seconds: 2),
        connectTimeout: Duration(seconds: 2),
        receiveTimeout: Duration(seconds: 2),
      ),
    )..httpClientAdapter = MockHttpClientAdapter();

    store = MemCacheStore();
    await store.clean();
    options = CacheOptions(store: store);

    dio.interceptors.add(DioCacheInterceptor(options: options));
  });

  tearDown(() async {
    dio.close();
  });

  test('Fetch stream 200', () async {
    final resp = await dio.get(
      '${MockHttpClientAdapter.mockBase}/ok-stream',
      options: Options(responseType: ResponseType.stream),
    );
    expect(await store.exists(resp.extra[extraCacheKey] ?? ''), isFalse);
  });

  test('Fetch canceled', () async {
    try {
      await dio.get(
        '${MockHttpClientAdapter.mockBase}/ok',
        cancelToken: CancelToken()..cancel(),
      );
    } catch (err) {
      expect(err is DioException, isTrue);
      expect((err as DioException).type == DioExceptionType.cancel, isTrue);
      return;
    }

    expect(false, isTrue, reason: 'Should never reach this check');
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

    var resp = await dio.get(
      '${MockHttpClientAdapter.mockBase}/ok',
      options: cipherOptions.toOptions(),
    );
    expect(await store.exists(resp.extra[extraCacheKey]), isTrue);
    expect(resp.data['path'], equals('/ok'));

    resp = await dio.get(
      '${MockHttpClientAdapter.mockBase}/ok',
      options: cipherOptions.toOptions(),
    );
    expect(await store.exists(resp.extra[extraCacheKey]), isTrue);
    expect(resp.data['path'], equals('/ok'));
  });

  test('Fetch 200', () async {
    final resp = await dio.get('${MockHttpClientAdapter.mockBase}/ok');
    expect(resp.data['path'], equals('/ok'));
    expect(await store.exists(resp.extra[extraCacheKey]), isTrue);
  });

  test('Fetch bytes 200', () async {
    final resp = await dio.get('${MockHttpClientAdapter.mockBase}/ok-bytes');
    expect(await store.exists(resp.extra[extraCacheKey]), isTrue);
  });

  test('Fetch 304', () async {
    final resp = await dio.get('${MockHttpClientAdapter.mockBase}/ok');
    final key = resp.extra[extraCacheKey];
    expect(await store.exists(key), isTrue);
    expect(resp.headers[ageHeader], equals(['1']));

    var resp304 = await dio.get('${MockHttpClientAdapter.mockBase}/ok');
    expect(resp304.statusCode, equals(200));
    expect(resp.data['path'], equals('/ok'));
    expect(resp304.extra[extraCacheKey], equals(key));
    expect(resp304.extra[extraFromNetworkKey], isTrue);
    expect(resp304.headers[ageHeader], equals(['10']));
    expect(resp304.headers['etag'], equals(['5678']));
  });

  test('Fetch cacheStoreNo policy', () async {
    final resp = await dio.get(
      '${MockHttpClientAdapter.mockBase}/ok',
      options: options.copyWith(policy: CachePolicy.noCache).toOptions(),
    );
    expect(resp.statusCode, equals(200));
    expect(resp.extra[extraCacheKey], isNull);
  });

  test('Fetch force policy', () async {
    // 1st time fetch
    var resp = await dio.get(
      '${MockHttpClientAdapter.mockBase}/ok-nodirective',
      options: options.copyWith(policy: CachePolicy.forceCache).toOptions(),
    );
    expect(resp.statusCode, equals(200));
    expect(resp.extra[extraFromNetworkKey], isTrue);
    // 2nd time cache
    resp = await dio.get(
      '${MockHttpClientAdapter.mockBase}/ok-nodirective',
      options: options.copyWith(policy: CachePolicy.forceCache).toOptions(),
    );
    expect(resp.statusCode, equals(200));
    expect(resp.extra[extraFromNetworkKey], isFalse);
    // 3rd time fetch
    resp = await dio.get(
      '${MockHttpClientAdapter.mockBase}/ok-nodirective',
      options: options
          .copyWith(policy: CachePolicy.refreshForceCache)
          .toOptions(),
    );
    expect(resp.statusCode, equals(200));
    expect(resp.extra[extraFromNetworkKey], isTrue);
  });

  group('callResponseInterceptorsOnCacheHit', () {
    Future<List<bool>> fetchTwice({required bool callOnHit}) async {
      final seen = <bool>[]; // true = cache hit
      final forceOptions = options.copyWith(policy: CachePolicy.forceCache);
      final d = Dio()
        ..httpClientAdapter = MockHttpClientAdapter()
        ..interceptors.addAll([
          // Registered before the cache interceptor on purpose.
          InterceptorsWrapper(
            onResponse: (r, h) {
              seen.add(r.extra[extraFromNetworkKey] == false);
              h.next(r);
            },
          ),
          DioCacheInterceptor(
            options: forceOptions,
            callResponseInterceptorsOnCacheHit: callOnHit,
          ),
        ]);

      final url = '${MockHttpClientAdapter.mockBase}/ok-nodirective';
      expect((await d.get(url)).extra[extraFromNetworkKey], isTrue);
      expect((await d.get(url)).extra[extraFromNetworkKey], isFalse);
      d.close();
      return seen;
    }

    test('calls response interceptors by default', () async {
      expect(await fetchTwice(callOnHit: true), equals([false, true]));
    });

    test('skips response interceptors when disabled', () async {
      expect(await fetchTwice(callOnHit: false), equals([false]));
    });
  });

  test('Fetch refresh policy', () async {
    final resp = await dio.get('${MockHttpClientAdapter.mockBase}/ok');
    final key = resp.extra[extraCacheKey];
    expect(await store.exists(key), isTrue);

    final resp200 = await dio.get(
      '${MockHttpClientAdapter.mockBase}/ok',
      options: options
          .copyWith(
            policy: CachePolicy.refresh,
            maxStale: Duration(minutes: 10),
          )
          .toOptions(),
    );
    expect(resp200.statusCode, equals(200));
    expect(resp.data['path'], equals('/ok'));
  });

  test('Fetch post skip request', () async {
    final resp = await dio.post('${MockHttpClientAdapter.mockBase}/post');
    expect(resp.statusCode, equals(200));
    expect(resp.data['path'], equals('/post'));
    expect(resp.extra[extraCacheKey], isNull);
  });

  test('Fetch post doesn\'t skip request', () async {
    final resp = await dio.post(
      '${MockHttpClientAdapter.mockBase}/post',
      options: Options(
        extra: options.copyWith(allowPostMethod: true).toExtra(),
      ),
    );

    expect(resp.statusCode, equals(200));
    expect(resp.data['path'], equals('/post'));
    expect(resp.extra[extraCacheKey], isNotNull);
  });

  group('QUERY', () {
    const url = '${MockHttpClientAdapter.mockBase}/query';

    Future<Response> query(Object? data, [Dio? client]) =>
        (client ?? dio).request(
          url,
          data: data,
          options: Options(method: 'QUERY'),
        );

    test('is cached by body', () async {
      final a = await query({'q': 'a'});
      expect(a.extra[extraFromNetworkKey], isTrue);

      final hit = await query({'q': 'a'});
      expect(hit.extra[extraFromNetworkKey], isFalse);
      expect(hit.data['body'], '{q: a}');

      final b = await query({'q': 'b'});
      expect(b.extra[extraFromNetworkKey], isTrue);
      expect(b.data['body'], '{q: b}');
      expect(b.extra[extraCacheKey], isNot(a.extra[extraCacheKey]));
    });

    test('does not share the GET entry', () async {
      final get = await dio.get(url);
      final rq = await query('');
      expect(rq.extra[extraFromNetworkKey], isTrue);
      expect(rq.extra[extraCacheKey], isNot(get.extra[extraCacheKey]));
    });

    test('is cached before the implied content type', () async {
      final first = Dio()..httpClientAdapter = MockHttpClientAdapter();
      first.interceptors.insert(0, DioCacheInterceptor(options: options));
      addTearDown(first.close);

      await query({'q': 'a'}, first);
      final hit = await query({'q': 'a'}, first);
      expect(hit.extra[extraFromNetworkKey], isFalse);
    });

    test('with a body it can\'t key is not cached', () async {
      final resp = await query(FormData.fromMap({'q': 'a'}));
      expect(resp.statusCode, 200);
      expect(resp.extra[extraCacheKey], isNull);
    });
  });

  test('Fetch hitCacheOnErrorCodes 500', () async {
    var resp = await dio.get('${MockHttpClientAdapter.mockBase}/ok');
    final key = resp.extra[extraCacheKey];
    expect(await store.exists(key), isTrue);
    expect(resp.statusCode, equals(200));

    try {
      resp = await dio.get(
        '${MockHttpClientAdapter.mockBase}/ok',
        options: Options(
          extra:
              options
                  .copyWith(
                    hitCacheOnErrorCodes: [],
                    policy: CachePolicy.refresh,
                  )
                  .toExtra()
                ..addAll({'x-err': '500'}),
        ),
      );
    } catch (err) {
      expect((err as DioException).response?.statusCode, equals(500));
    }

    try {
      resp = await dio.get(
        '${MockHttpClientAdapter.mockBase}/ok',
        options: Options(
          extra:
              options
                  .copyWith(
                    hitCacheOnErrorCodes: [],
                    policy: CachePolicy.refresh,
                  )
                  .toExtra()
                ..addAll({'x-err': '500'}),
        ),
      );
    } catch (err) {
      expect((err as DioException).response?.statusCode, equals(500));
      return;
    }

    expect(false, isTrue, reason: 'Should never reach this check');
  });

  test('Fetch hitCacheOnErrorCodes 500 valid', () async {
    final resp = await dio.get('${MockHttpClientAdapter.mockBase}/ok');
    final key = resp.extra[extraCacheKey];
    expect(await store.exists(key), isTrue);
    expect(resp.statusCode, equals(200));

    final resp2 = await dio.get(
      '${MockHttpClientAdapter.mockBase}/ok',
      options: Options(
        extra:
            options
                .copyWith(
                  hitCacheOnErrorCodes: [500],
                  policy: CachePolicy.refresh,
                )
                .toExtra()
              ..addAll({'x-err': '500'}),
      ),
    );

    expect(resp2.statusCode, equals(200));
    expect(resp2.data['path'], equals('/ok'));
    // The 500's validators must not leak into the cached entry.
    expect((await store.get(key))?.eTag, equals('1234'));
  });

  test('Fetch hitCacheOnNetworkFailure ignores entry past maxStale', () async {
    final staleOptions = options.copyWith(
      maxStale: const Duration(milliseconds: 1),
      hitCacheOnNetworkFailure: true,
    );
    final url = '${MockHttpClientAdapter.mockBase}/exception';
    await dio.get(url, options: staleOptions.toOptions());
    await Future.delayed(const Duration(milliseconds: 10));

    expect(
      () => dio.get(
        url,
        options: Options(extra: staleOptions.toExtra()..['x-err'] = '500'),
      ),
      throwsA(isA<DioException>()),
    );
  });

  test('Mixed-case request Cache-Control is honoured', () async {
    final url = '${MockHttpClientAdapter.mockBase}/max-age';
    await dio.get(url);

    final resp = await dio.get(
      url,
      options: Options(headers: {'Cache-Control': 'no-cache'}),
    );
    expect(resp.extra[extraFromNetworkKey], isTrue);
  });

  test('Mixed-case If-None-Match is stripped before keyBuilder', () async {
    dio.interceptors
      ..clear()
      ..add(
        DioCacheInterceptor(
          options: CacheOptions(
            store: store,
            policy: CachePolicy.forceCache,
            keyBuilder:
                ({
                  required Uri url,
                  Map<String, String>? headers,
                  Object? body,
                }) => '${url.path}:${headers?.keys.join(',')}',
          ),
        ),
      );

    final resp = await dio.get(
      '${MockHttpClientAdapter.mockBase}/ok-nodirective',
      options: Options(headers: {'If-None-Match': 'abc'}),
    );
    expect(resp.extra[extraCacheKey], equals('/ok-nodirective:'));
  });

  test('Stream request ignores a cached entry', () async {
    final url = '${MockHttpClientAdapter.mockBase}/ok-nodirective';
    final forceOptions = options.copyWith(policy: CachePolicy.forceCache);
    await dio.get(url, options: forceOptions.toOptions());

    final resp = await dio.get(
      url,
      options: forceOptions.toOptions().copyWith(
        responseType: ResponseType.stream,
      ),
    );
    expect(resp.data, isA<ResponseBody>());
  });

  test('304 in onError serves an entry past maxStale', () async {
    final staleOptions = options.copyWith(
      maxStale: const Duration(milliseconds: 1),
    );
    final url = '${MockHttpClientAdapter.mockBase}/ok';
    await dio.get(url, options: staleOptions.toOptions());
    await Future.delayed(const Duration(milliseconds: 10));

    // Default validateStatus routes the 304 through onError.
    final resp = await dio.get(
      url,
      options: staleOptions.toOptions().copyWith(
        headers: {'if-none-match': '1234'},
      ),
    );
    expect(resp.statusCode, equals(200));
    expect(resp.data['path'], equals('/ok'));
  });

  test('Failed maxStale write still serves the cache hit', () async {
    final countingStore = _CountingStore(MemCacheStore());
    final forceOptions = CacheOptions(
      store: countingStore,
      policy: CachePolicy.forceCache,
    );
    dio.interceptors
      ..clear()
      ..add(DioCacheInterceptor(options: forceOptions));
    final url = '${MockHttpClientAdapter.mockBase}/ok-nodirective';
    await dio.get(url);

    countingStore.failSet = true;
    final resp = await dio.get(
      url,
      options: forceOptions
          .copyWith(maxStale: const Duration(minutes: 10))
          .toOptions(),
    );
    expect(resp.extra[extraFromNetworkKey], isFalse);
  });

  test('Stream request does not read the cache on error', () async {
    final countingStore = _CountingStore(MemCacheStore());
    final fallbackOptions = CacheOptions(
      store: countingStore,
      hitCacheOnNetworkFailure: true,
    );
    dio.interceptors
      ..clear()
      ..add(DioCacheInterceptor(options: fallbackOptions));
    final url = '${MockHttpClientAdapter.mockBase}/exception';
    await dio.get(url);
    final getsAfterPrime = countingStore.getCount;

    await expectLater(
      dio.get(
        url,
        options: Options(
          responseType: ResponseType.stream,
          extra: fallbackOptions.toExtra()..['x-err'] = '500',
        ),
      ),
      throwsA(isA<DioException>()),
    );
    expect(countingStore.getCount, equals(getsAfterPrime));
  });

  test('keyBuilder headers are case-insensitive', () async {
    dio.interceptors
      ..clear()
      ..add(
        DioCacheInterceptor(
          options: CacheOptions(
            store: store,
            policy: CachePolicy.forceCache,
            keyBuilder:
                ({
                  required Uri url,
                  Map<String, String>? headers,
                  Object? body,
                }) => '${url.path}:${headers?['accept-language']}',
          ),
        ),
      );

    final resp = await dio.get(
      '${MockHttpClientAdapter.mockBase}/ok-nodirective',
      options: Options(headers: {'Accept-Language': 'fr'}),
    );
    expect(resp.extra[extraCacheKey], equals('/ok-nodirective:fr'));
  });

  test('Fetch hitCacheOnNetworkFailure valid', () async {
    final resp = await dio.get('${MockHttpClientAdapter.mockBase}/exception');
    final key = resp.extra[extraCacheKey];
    expect(await store.exists(key), isTrue);

    final resp2 = await dio.get(
      '${MockHttpClientAdapter.mockBase}/exception',
      options: Options(
        extra: options.copyWith(hitCacheOnNetworkFailure: true).toExtra()
          ..addAll({'x-err': '500'}),
      ),
    );

    expect(resp2.statusCode, equals(200));
    expect(resp2.data['path'], equals('/exception'));
  });

  test('Fetch Cache-Control', () async {
    final resp = await dio.get(
      '${MockHttpClientAdapter.mockBase}/cache-control',
    );
    var key = resp.extra[extraCacheKey];
    expect(await store.exists(key), isTrue);

    var resp304 = await dio.get(
      '${MockHttpClientAdapter.mockBase}/cache-control',
    );
    expect(resp304.statusCode, equals(200));
    expect(resp304.extra[extraCacheKey], equals(key));
    expect(resp304.extra[extraFromNetworkKey], isTrue);
  });

  test('Fetch Cache-Control expired with etag', () async {
    final resp = await dio.get(
      '${MockHttpClientAdapter.mockBase}/cache-control-expired',
    );
    var key = resp.extra[extraCacheKey];
    expect(await store.exists(key), isTrue);

    final resp304 = await dio.get(
      '${MockHttpClientAdapter.mockBase}/cache-control-expired',
    );
    expect(resp304.statusCode, equals(200));
    key = resp304.extra[extraCacheKey];
    expect(await store.exists(key), isTrue);
    expect(resp304.extra[extraFromNetworkKey], isTrue);
  });

  test('Fetch Cache-Control no-store', () async {
    final resp = await dio.get(
      '${MockHttpClientAdapter.mockBase}/cache-control-no-store',
    );
    final key = resp.extra[extraCacheKey];
    expect(key, isNull);
  });

  test('Fetch max-age', () async {
    final resp = await dio.get('${MockHttpClientAdapter.mockBase}/max-age');
    final key = resp.extra[extraCacheKey];
    final cacheResp = await store.get(key);
    expect(cacheResp, isNotNull);

    // We're before max-age: 1
    expect(cacheResp!.isExpired(CacheControl()), isFalse);
    // We're after max-age: 1
    await Future.delayed(const Duration(seconds: 1));
    expect(cacheResp.isExpired(CacheControl()), isTrue);
  });

  test('Skip downloads', () async {
    final resp = await dio.get('${MockHttpClientAdapter.mockBase}/download');
    final key = resp.extra[extraCacheKey];
    expect(key, isNull);
  });

  test(
    'conditional headers set by cache strategy are forwarded to the server',
    () async {
      // Prime cache — mock returns etag 1234.
      await dio.get('${MockHttpClientAdapter.mockBase}/ok');

      // Second request: cache is expired.
      final resp = await dio.get('${MockHttpClientAdapter.mockBase}/ok');
      expect(resp.headers['etag'], equals(['5678']));
    },
  );

  test(
    'Fetch 304 with evicted cache entry is passed through without storing',
    () async {
      // Prime the cache so we know the etag.
      final resp200 = await dio.get('${MockHttpClientAdapter.mockBase}/ok');
      final key = resp200.extra[extraCacheKey] as String;
      expect(await store.exists(key), isTrue);

      // Simulate eviction of the entry after onRequest but before onResponse.
      await store.delete(key);
      expect(await store.exists(key), isFalse);

      // Re-request with the known etag; the mock returns 304.
      // validateStatus routes the 304 through onResponse rather than onError.
      final resp304 = await dio.get(
        '${MockHttpClientAdapter.mockBase}/ok',
        options: Options(
          validateStatus: (s) => s == 304,
          headers: {'if-none-match': resp200.headers['etag']!.first},
        ),
      );

      // 304 is passed through as-is — no broken entry stored.
      expect(resp304.statusCode, equals(304));
      expect(resp304.extra[extraCacheKey], isNull);
      expect(await store.exists(key), isFalse);
    },
  );

  test('Fetch 304 handle in response flow', () async {
    final resp = await dio.get('${MockHttpClientAdapter.mockBase}/ok');
    final key = resp.extra[extraCacheKey];
    expect(await store.exists(key), isTrue);

    expect(resp.headers['etag'], ['1234']);

    final resp304 = await dio.get(
      '${MockHttpClientAdapter.mockBase}/ok',
      options: Options(validateStatus: (status) => status == 304),
    );

    expect(resp304.statusCode, equals(200));
    expect(resp304.extra[extraCacheKey], equals(key));
    expect(resp304.extra[extraFromNetworkKey], isTrue);

    final cacheResp = await store.get(key);
    expect(
      cacheResp?.content,
      equals(Uint8List.fromList('{"path":"/ok"}'.codeUnits)),
    );
    expect(cacheResp?.eTag, equals('5678'));
  });

  test(
    'toCacheResponse does not crash when extraRequestSentDateKey is absent',
    () async {
      // Simulates DioCacheInterceptor.onRequest being bypassed.
      final request = RequestOptions(
        path: '${MockHttpClientAdapter.mockBase}/ok',
      );
      // extraRequestSentDateKey is intentionally absent from request.extra.
      expect(request.extra.containsKey(extraRequestSentDateKey), isFalse);

      final response = Response<dynamic>(
        data: {'path': '/ok'},
        statusCode: 200,
        requestOptions: request,
        headers: Headers.fromMap({
          Headers.contentTypeHeader: [Headers.jsonContentType],
          'etag': ['1234'],
        }),
      );

      final cacheResp = await response.toCacheResponse(
        key: 'test_key',
        options: CacheOptions(store: MemCacheStore()),
      );

      expect(cacheResp.requestDate, isNotNull);
    },
  );

  test(
    'custom keyBuilder: if-none-match is stripped before being passed to keyBuilder',
    () async {
      final customOptions = CacheOptions(
        store: store,
        keyBuilder:
            ({required Uri url, Map<String, String>? headers, Object? body}) =>
                '${url.path}:${headers?[ifNoneMatchHeader] ?? ''}',
      );

      dio.interceptors.clear();
      dio.interceptors.add(DioCacheInterceptor(options: customOptions));

      // First request: cache miss — no if-none-match yet → key is '/ok:'.
      final resp1 = await dio.get('${MockHttpClientAdapter.mockBase}/ok');
      expect(resp1.statusCode, equals(200));
      final key1 = resp1.extra[extraCacheKey] as String;
      expect(key1, equals('/ok:'));

      // Second request: cache is expired (no max-age) — interceptor injects
      // if-none-match: 1234.  Without the fix, _saveResponse stores at '/ok:1234'.
      final resp2 = await dio.get('${MockHttpClientAdapter.mockBase}/ok');
      expect(resp2.statusCode, equals(200));
      final key2 = resp2.extra[extraCacheKey] as String?;

      // Key must be stable — if-none-match must be stripped before keyBuilder.
      expect(key2, equals(key1));
    },
  );

  test(
    'repeated cache hits with maxStale do not write to the store on every hit',
    () async {
      final countingStore = _CountingStore(MemCacheStore());

      dio.interceptors.clear();
      dio.interceptors.add(
        DioCacheInterceptor(
          options: CacheOptions(
            store: countingStore,
            policy: CachePolicy.forceCache,
            maxStale: const Duration(minutes: 10),
          ),
        ),
      );

      // First request: cache miss — network fetch + _saveResponse stores entry.
      await dio.get('${MockHttpClientAdapter.mockBase}/ok');
      final writesAfterPrime = countingStore.setCount;

      // Subsequent cache hits within the half-window (5 min) must not write.
      await dio.get('${MockHttpClientAdapter.mockBase}/ok');
      await dio.get('${MockHttpClientAdapter.mockBase}/ok');

      expect(
        countingStore.setCount,
        equals(writesAfterPrime),
        reason:
            'no store write expected while maxStale is still >half-window away',
      );
    },
  );

  group('store exception handling', () {
    test(
      'store.get() throwing in onRequest falls back to the network',
      () async {
        dio.interceptors.clear();
        dio.interceptors.add(
          DioCacheInterceptor(
            options: CacheOptions(store: _ThrowingOnGetStore()),
          ),
        );

        final resp = await dio.get('${MockHttpClientAdapter.mockBase}/ok');
        expect(resp.statusCode, equals(200));
        expect(resp.data['path'], equals('/ok'));
      },
    );

    test(
      'store.set() throwing in onResponse still returns the response',
      () async {
        dio.interceptors.clear();
        dio.interceptors.add(
          DioCacheInterceptor(
            options: CacheOptions(store: _ThrowingOnSetStore()),
          ),
        );

        final resp = await dio.get('${MockHttpClientAdapter.mockBase}/ok');
        expect(resp.statusCode, equals(200));
        expect(resp.data['path'], equals('/ok'));
      },
    );

    test(
      'store.get() throwing in onError does not hang — completes with DioException',
      () async {
        dio.interceptors.clear();
        dio.interceptors.add(
          DioCacheInterceptor(
            options: CacheOptions(
              store: _ThrowingOnGetStore(),
              hitCacheOnNetworkFailure: true,
            ),
          ),
        );

        // Must complete (not hang) and produce a DioException.
        expect(
          () => dio.get(
            '${MockHttpClientAdapter.mockBase}/exception',
            options: Options(extra: {'x-err': '500'}),
          ),
          throwsA(isA<DioException>()),
        );
      },
    );
  });
}

/// Store that delegates to [_inner] and counts [set] calls.
class _CountingStore implements CacheStore {
  _CountingStore(this._inner);

  final CacheStore _inner;
  int setCount = 0;
  int getCount = 0;
  bool failSet = false;

  @override
  Future<void> clean({
    CachePriority priorityOrBelow = CachePriority.high,
    bool staleOnly = false,
  }) => _inner.clean(priorityOrBelow: priorityOrBelow, staleOnly: staleOnly);

  @override
  Future<void> close() => _inner.close();

  @override
  Future<void> delete(String key, {bool staleOnly = false}) =>
      _inner.delete(key, staleOnly: staleOnly);

  @override
  Future<bool> exists(String key) => _inner.exists(key);

  @override
  Future<CacheResponse?> get(String key) {
    getCount++;
    return _inner.get(key);
  }

  @override
  Future<void> set(CacheResponse response) {
    setCount++;
    if (failSet) return Future.error(Exception('Store write failure'));
    return _inner.set(response);
  }

  @override
  Future<List<CacheResponse>> getFromPath(
    RegExp pathPattern, {
    Map<String, String?>? queryParams,
  }) => _inner.getFromPath(pathPattern, queryParams: queryParams);

  @override
  Future<void> deleteFromPath(
    RegExp pathPattern, {
    Map<String, String?>? queryParams,
  }) => _inner.deleteFromPath(pathPattern, queryParams: queryParams);

  @override
  bool pathExists(
    String url,
    RegExp pathPattern, {
    Map<String, String?>? queryParams,
  }) => _inner.pathExists(url, pathPattern, queryParams: queryParams);
}

/// Store that throws on [get] to simulate read failures.
class _ThrowingOnGetStore implements CacheStore {
  @override
  Future<void> clean({
    CachePriority priorityOrBelow = CachePriority.high,
    bool staleOnly = false,
  }) async {}

  @override
  Future<void> close() async {}

  @override
  Future<void> delete(String key, {bool staleOnly = false}) async {}

  @override
  Future<bool> exists(String key) async => false;

  @override
  Future<CacheResponse?> get(String key) =>
      Future.error(Exception('Store read failure'));

  @override
  Future<void> set(CacheResponse response) async {}

  @override
  Future<List<CacheResponse>> getFromPath(
    RegExp pathPattern, {
    Map<String, String?>? queryParams,
  }) async => [];

  @override
  Future<void> deleteFromPath(
    RegExp pathPattern, {
    Map<String, String?>? queryParams,
  }) async {}

  @override
  bool pathExists(
    String url,
    RegExp pathPattern, {
    Map<String, String?>? queryParams,
  }) => false;
}

/// Store that throws on [set] to simulate write failures (reads succeed with null).
class _ThrowingOnSetStore implements CacheStore {
  @override
  Future<void> clean({
    CachePriority priorityOrBelow = CachePriority.high,
    bool staleOnly = false,
  }) async {}

  @override
  Future<void> close() async {}

  @override
  Future<void> delete(String key, {bool staleOnly = false}) async {}

  @override
  Future<bool> exists(String key) async => false;

  @override
  Future<CacheResponse?> get(String key) async => null;

  @override
  Future<void> set(CacheResponse response) =>
      Future.error(Exception('Store write failure'));

  @override
  Future<List<CacheResponse>> getFromPath(
    RegExp pathPattern, {
    Map<String, String?>? queryParams,
  }) async => [];

  @override
  Future<void> deleteFromPath(
    RegExp pathPattern, {
    Map<String, String?>? queryParams,
  }) async {}

  @override
  bool pathExists(
    String url,
    RegExp pathPattern, {
    Map<String, String?>? queryParams,
  }) => false;
}
