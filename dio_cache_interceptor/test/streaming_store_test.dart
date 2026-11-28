import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio_cache_interceptor/dio_cache_interceptor.dart';
import 'package:test/test.dart';

/// In-memory [StreamingCacheStore] counting calls.
class _StreamingStore extends MemCacheStore implements StreamingCacheStore {
  final calls = <String, int>{};
  bool contentGone = false;

  /// Runs before [setHeaders] reads the entry.
  Future<void> Function()? onSetHeaders;

  /// Content version per key: changed by content writes only.
  final _versions = <String, Object>{};

  void _count(String name) => calls[name] = (calls[name] ?? 0) + 1;

  int count(String name) => calls[name] ?? 0;

  @override
  Future<CacheResponse?> get(String key) async {
    _count('get');
    return contentGone ? null : super.get(key);
  }

  @override
  Future<void> set(CacheResponse response) {
    _count('set');
    _versions[response.key] = Object();
    return super.set(response);
  }

  @override
  Future<StreamingEntry?> getHeaders(String key) async {
    _count('getHeaders');
    final e = await super.get(key);
    if (e == null) return null;
    final headers = CacheResponse(
      cacheControl: e.cacheControl,
      content: null,
      date: e.date,
      eTag: e.eTag,
      expires: e.expires,
      headers: e.headers,
      key: e.key,
      lastModified: e.lastModified,
      maxStale: e.maxStale,
      priority: e.priority,
      requestDate: e.requestDate,
      responseDate: e.responseDate,
      url: e.url,
      statusCode: e.statusCode,
    );
    return StreamingEntry(headers, _versions[key]!);
  }

  @override
  Future<Stream<List<int>>?> readContent(StreamingEntry entry) async {
    _count('readContent');
    final key = entry.response.key;
    final e = await super.get(key);
    if (e == null || contentGone || _versions[key] != entry.version) {
      return null;
    }
    return Stream.value(e.content ?? const []);
  }

  @override
  Future<bool> setHeaders(StreamingEntry entry, CacheResponse response) async {
    _count('setHeaders');
    await onSetHeaders?.call();
    final key = entry.response.key;
    final e = await super.get(key);
    if (e == null || _versions[key] != entry.version) return false;
    await super.set(response.copyWith(content: e.content));
    return true;
  }

  @override
  Future<CacheContentSink> openWrite(CacheResponse response) =>
      throw UnimplementedError();
}

class _Adapter implements HttpClientAdapter {
  final ResponseBody Function(RequestOptions options) handler;
  var fetches = 0;

  _Adapter(this.handler);

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    fetches++;
    return handler(options);
  }

  @override
  void close({bool force = false}) {}
}

ResponseBody _json(
  Object body, {
  int status = 200,
  Map<String, List<String>> headers = const {},
}) => ResponseBody.fromString(
  jsonEncode(body),
  status,
  headers: {
    Headers.contentTypeHeader: [Headers.jsonContentType],
    ...headers,
  },
);

void main() {
  const url = 'http://mock/ok';
  late _StreamingStore store;
  late CacheOptions options;

  Dio dioWith(
    ResponseBody Function(RequestOptions options) handler, {
    CacheOptions? cacheOptions,
    bool accept304 = false,
  }) {
    final dio = Dio(
      BaseOptions(
        validateStatus: accept304
            ? (s) => s != null && (s < 300 || s == 304)
            : null,
      ),
    )..httpClientAdapter = _Adapter(handler);
    dio.interceptors.add(DioCacheInterceptor(options: cacheOptions ?? options));
    return dio;
  }

  setUp(() {
    store = _StreamingStore();
    options = CacheOptions(store: store);
  });

  test('hit reads the content of its own entry once', () async {
    final dio = dioWith(
      (_) => _json(
        {'v': 1},
        headers: {
          cacheControlHeader: ['max-age=60'],
        },
      ),
      cacheOptions: options.copyWith(maxStale: const Duration(days: 1)),
    );
    await dio.get(url);
    store.calls.clear();

    final resp = await dio.get(url);
    expect(resp.data, {'v': 1});
    expect(resp.extra[extraFromNetworkKey], isFalse);
    expect(store.count('get'), 0);
    expect(store.count('readContent'), 1);
    expect(store.count('set'), 0); // maxStale refresh, if any, is headers only
  });

  test('stale entry answered by 200 never loads the content', () async {
    var n = 0;
    final dio = dioWith(
      (_) => _json(
        {'v': n++},
        headers: {
          'etag': ['1'],
        },
      ),
    );
    await dio.get(url);
    store.calls.clear();

    expect((await dio.get(url)).data, {'v': 1});
    expect(store.count('get'), 0);
    expect(store.count('readContent'), 0);
  });

  for (final accept304 in [false, true]) {
    test(
      '304 updates headers only (validateStatus accepts 304: $accept304)',
      () async {
        final dio = dioWith(
          (rq) => rq.headers.containsKey(ifNoneMatchHeader)
              ? _json(
                  {},
                  status: 304,
                  headers: {
                    'etag': ['1'],
                    cacheControlHeader: ['max-age=5'],
                  },
                )
              : _json(
                  {'v': 1},
                  headers: {
                    'etag': ['1'],
                  },
                ),
          accept304: accept304,
        );
        await dio.get(url);
        store.calls.clear();

        final resp = await dio.get(url);
        expect(resp.statusCode, 200);
        expect(resp.data, {'v': 1});
        expect(resp.headers.value(cacheControlHeader), 'max-age=5');
        expect(store.count('setHeaders'), 1);
        expect(store.count('set'), 0);

        final key = options.keyBuilder(url: Uri.parse(url));
        expect((await store.getHeaders(key))!.response.cacheControl.maxAge, 5);
        expect(utf8.decode((await store.get(key))!.content!), '{"v":1}');
      },
    );
  }

  for (final accept304 in [false, true]) {
    test('304 never writes over an entry replaced or deleted meanwhile '
        '(validateStatus accepts 304: $accept304)', () async {
      final dio = dioWith(
        (rq) => rq.headers.containsKey(ifNoneMatchHeader)
            ? _json(
                {},
                status: 304,
                headers: {
                  'etag': ['1'],
                  cacheControlHeader: ['max-age=5'],
                },
              )
            : _json(
                {'v': 1},
                headers: {
                  'etag': ['1'],
                },
              ),
        accept304: accept304,
      );
      final key = options.keyBuilder(url: Uri.parse(url));

      // Replaced by another content, same ETag.
      await dio.get(url);
      store.onSetHeaders = () async {
        store.onSetHeaders = null;
        final stored = (await store.get(key))!;
        await store.set(stored.copyWith(content: utf8.encode('{"v":2}')));
      };
      expect((await dio.get(url)).data, {'v': 1});
      final stored = (await store.get(key))!;
      expect(stored.cacheControl.maxAge, isNot(5));
      expect(utf8.decode(stored.content!), '{"v":2}');

      // Deleted (e.g. cache cleared): not brought back.
      await store.clean();
      await dio.get(url);
      store.onSetHeaders = () async {
        store.onSetHeaders = null;
        await store.delete(key);
      };
      expect((await dio.get(url)).data, {'v': 1});
      expect(await store.exists(key), isFalse);
    });
  }

  test('fallback skips the content of an entry past maxStale', () async {
    var fail = false;
    final dio = dioWith(
      (rq) {
        if (fail) throw DioException(requestOptions: rq);
        return _json(
          {'v': 1},
          headers: {
            'etag': ['1'],
          },
        );
      },
      cacheOptions: options.copyWith(
        maxStale: const Duration(milliseconds: 1),
        hitCacheOnNetworkFailure: true,
      ),
    );
    await dio.get(url);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    store.calls.clear();

    fail = true;
    await expectLater(dio.get(url), throwsA(isA<DioException>()));
    expect(store.count('readContent'), 0);
  });

  test('content gone at hit falls back to the network', () async {
    final adapter = _Adapter(
      (_) => _json(
        {'v': 1},
        headers: {
          cacheControlHeader: ['max-age=60'],
        },
      ),
    );
    final dio = Dio()..httpClientAdapter = adapter;
    dio.interceptors.add(DioCacheInterceptor(options: options));
    await dio.get(url);

    store.contentGone = true;
    expect((await dio.get(url)).data, {'v': 1});
    expect(adapter.fetches, 2);
  });

  test('cipher disables streaming', () async {
    final dio = dioWith(
      (_) => _json(
        {'v': 1},
        headers: {
          cacheControlHeader: ['max-age=60'],
        },
      ),
      cacheOptions: options.copyWith(
        cipher: CacheCipher(
          encrypt: (bytes) async => bytes,
          decrypt: (bytes) async => bytes,
        ),
      ),
    );
    await dio.get(url);
    expect((await dio.get(url)).data, {'v': 1});
    expect(store.count('get'), 2); // Miss, then hit.
    expect(store.count('getHeaders'), 0);
  });
}
