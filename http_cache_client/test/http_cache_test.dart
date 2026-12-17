import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http_cache_client/http_cache_client.dart';
import 'package:test/test.dart';

class _StreamClient extends http.BaseClient {
  final Future<http.StreamedResponse> Function(http.BaseRequest) handler;
  final sent = <http.BaseRequest>[];

  _StreamClient(this.handler);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    sent.add(request);
    return handler(request);
  }
}

class _FailingSetStore extends MemCacheStore {
  @override
  Future<void> set(CacheResponse response) =>
      Future.error(Exception('Store write failure'));
}

http.StreamedResponse _streamed(
  http.BaseRequest request,
  Stream<List<int>> body, {
  int status = 200,
  Map<String, String> headers = const {etagHeader: '1234'},
}) => http.StreamedResponse(body, status, headers: headers, request: request);

void main() {
  final url = Uri.http('ok.org', '/ok');
  late CacheStore store;
  late CacheOptions options;
  late String key;

  setUp(() {
    store = MemCacheStore();
    options = CacheOptions(store: store);
    key = options.keyBuilder(url: url);
  });

  test('caller request is not modified by revalidation', () async {
    final inner = _StreamClient(
      (rq) async => rq.headers.containsKey(ifNoneMatchHeader)
          ? _streamed(rq, const Stream.empty(), status: 304)
          : _streamed(rq, Stream.value(utf8.encode('body'))),
    );
    final client = CacheClient(inner, options: options);

    await client.get(url);

    final request = http.Request('GET', url);
    final resp = await http.Response.fromStream(await client.send(request));

    expect(resp.body, 'body');
    expect(request.headers.containsKey(ifNoneMatchHeader), isFalse);
    expect(inner.sent.last, isNot(same(request)));
    expect(inner.sent.last.headers[ifNoneMatchHeader], '1234');
  });

  test('abort trigger is kept on the revalidation copy', () async {
    final inner = _StreamClient(
      (rq) async => rq.headers.containsKey(ifNoneMatchHeader)
          ? _streamed(rq, const Stream.empty(), status: 304)
          : _streamed(rq, Stream.value(utf8.encode('body'))),
    );
    final client = CacheClient(inner, options: options);
    await client.get(url);

    final trigger = Completer<void>().future;
    await client.send(http.AbortableRequest('GET', url, abortTrigger: trigger));

    final sent = inner.sent.last;
    expect(sent, isA<http.Abortable>());
    expect((sent as http.Abortable).abortTrigger, same(trigger));
  });

  test('non storable response is passed through unbuffered', () async {
    final body = StreamController<List<int>>();
    final inner = _StreamClient(
      (rq) async => _streamed(
        rq,
        body.stream,
        headers: {contentTypeHeader: 'text/event-stream'},
      ),
    );
    final client = CacheClient(inner, options: options);

    final resp = await client.send(http.Request('GET', url));
    final first = resp.stream.first;
    body.add(utf8.encode('data: 1\n\n'));

    expect(utf8.decode(await first), 'data: 1\n\n');
    await body.close();
    expect(await store.exists(key), isFalse);
  });

  test('event stream is never stored, even with cache directives', () async {
    final inner = _StreamClient(
      (rq) async => _streamed(
        rq,
        Stream.value(utf8.encode('data: 1\n\n')),
        headers: {
          contentTypeHeader: 'Text/Event-Stream; charset=utf-8',
          etagHeader: '1234',
          cacheControlHeader: 'max-age=60',
        },
      ),
    );
    final client = CacheClient(inner, options: options);

    final resp = await client.send(http.Request('GET', url));
    expect(await resp.stream.bytesToString(), 'data: 1\n\n');
    expect(await store.exists(key), isFalse);
  });

  test('body over maxBodySize is forwarded but not stored', () async {
    final inner = _StreamClient(
      (rq) async => _streamed(
        rq,
        Stream.fromIterable([utf8.encode('abc'), utf8.encode('def')]),
      ),
    );
    final client = CacheClient(inner, options: options, maxBodySize: 4);

    final resp = await client.send(http.Request('GET', url));
    expect(await resp.stream.bytesToString(), 'abcdef');
    expect(await store.exists(key), isFalse);
  });

  test('content-length over maxBodySize is not stored', () async {
    final inner = _StreamClient(
      (rq) async => http.StreamedResponse(
        Stream.value(utf8.encode('abcdef')),
        200,
        contentLength: 6,
        headers: {etagHeader: '1234'},
        request: rq,
      ),
    );
    final client = CacheClient(inner, options: options, maxBodySize: 4);

    final resp = await client.send(http.Request('GET', url));
    expect(await resp.stream.bytesToString(), 'abcdef');
    expect(await store.exists(key), isFalse);
  });

  test('body within maxBodySize is stored', () async {
    final inner = _StreamClient(
      (rq) async => _streamed(rq, Stream.value(utf8.encode('abcd'))),
    );
    final client = CacheClient(inner, options: options, maxBodySize: 4);

    await client.get(url);
    expect(await store.exists(key), isTrue);
  });

  for (final noStore in [false, true]) {
    test('network response after validators points to the caller request '
        '(${noStore ? 'pass-through' : 'stored'})', () async {
      var calls = 0;
      final inner = _StreamClient((rq) async {
        final first = calls++ == 0;
        return _streamed(
          rq,
          Stream.value(utf8.encode('body')),
          headers: {
            etagHeader: '1234',
            if (!first && noStore) cacheControlHeader: 'no-store',
          },
        );
      });
      final client = CacheClient(inner, options: options);
      await client.get(url);

      final request = http.Request('GET', url);
      final resp = await client.send(request);
      await resp.stream.drain<void>();

      expect(inner.sent.last.headers[ifNoneMatchHeader], '1234');
      expect(resp.request, same(request));
    });
  }

  test('get shares one body buffer with the store', () async {
    final inner = _StreamClient(
      (rq) async => _streamed(
        rq,
        Stream.fromIterable([utf8.encode('ab'), utf8.encode('cd')]),
        headers: {etagHeader: '1234', cacheControlHeader: 'max-age=60'},
      ),
    );
    final client = CacheClient(inner, options: options);

    final network = await client.get(url);
    final stored = (await store.get(key))!.content;
    expect(network.body, 'abcd');
    expect(identical(network.bodyBytes, stored), isTrue);

    final hit = await client.get(url);
    expect(inner.sent, hasLength(1));
    expect(identical(hit.bodyBytes, stored), isTrue);
  });

  test('get reads a body over maxBodySize without storing it', () async {
    final inner = _StreamClient(
      (rq) async => _streamed(rq, Stream.value(utf8.encode('abcdef'))),
    );
    final client = CacheClient(inner, options: options, maxBodySize: 4);

    expect((await client.get(url)).body, 'abcdef');
    expect(await store.exists(key), isFalse);
  });

  test('storable response is forwarded by chunks and saved on done', () async {
    final body = StreamController<List<int>>();
    final inner = _StreamClient((rq) async => _streamed(rq, body.stream));
    final client = CacheClient(inner, options: options);

    final resp = await client.send(http.Request('GET', url));
    final chunks = <String>[];
    final done = resp.stream
        .listen((c) => chunks.add(utf8.decode(c)))
        .asFuture<void>();

    body.add(utf8.encode('a'));
    await pumpEventQueue();
    expect(chunks, ['a']);
    expect(await store.exists(key), isFalse);

    body.add(utf8.encode('b'));
    await body.close();
    await done;

    expect(chunks, ['a', 'b']);
    final cached = await store.get(key);
    expect(utf8.decode(cached!.content!), 'ab');
  });

  test('cancelled body is not saved', () async {
    final body = StreamController<List<int>>();
    final inner = _StreamClient((rq) async => _streamed(rq, body.stream));
    final client = CacheClient(inner, options: options);

    final resp = await client.send(http.Request('GET', url));
    final sub = resp.stream.listen(null);
    body.add(utf8.encode('a'));
    await pumpEventQueue();
    await sub.cancel();

    expect(await store.exists(key), isFalse);
  });

  test('optionsFor applies to send()', () async {
    final inner = _StreamClient(
      (rq) async => _streamed(rq, Stream.value(utf8.encode('body'))),
    );
    final client = CacheClient(
      inner,
      options: options,
      optionsFor: (rq) => rq.url.path == '/ok'
          ? options.copyWith(policy: CachePolicy.noCache)
          : null,
    );

    final resp = await client.send(http.Request('GET', url));
    await resp.stream.drain<void>();

    expect(await store.exists(key), isFalse);
  });

  test('steps: caller timeout falls back to the stored copy', () async {
    final cache = HttpCache(
      options.copyWith(
        hitCacheOnNetworkFailure: true,
        policy: CachePolicy.refresh,
      ),
    );
    final inner = _StreamClient(
      (rq) async => _streamed(rq, Stream.value(utf8.encode('stored'))),
    );

    var lookup = await cache.lookup(http.Request('GET', url));
    expect(lookup.response, isNull);
    final saved = await cache.onResponse(
      lookup,
      await inner.send(lookup.request),
    );
    await saved.stream.drain<void>();

    lookup = await cache.lookup(http.Request('GET', url));
    final never = Completer<http.StreamedResponse>().future;
    try {
      await never.timeout(const Duration(milliseconds: 10));
      fail('should time out');
    } on TimeoutException catch (e) {
      final fallback = await cache.onError(lookup, e);
      expect(fallback, isNotNull);
      expect(await fallback!.stream.bytesToString(), 'stored');
    }
  });

  test('steps: aborted request is not served from cache', () async {
    final cache = HttpCache(
      options.copyWith(
        hitCacheOnNetworkFailure: true,
        policy: CachePolicy.refresh,
      ),
    );
    final inner = _StreamClient(
      (rq) async => _streamed(rq, Stream.value(utf8.encode('stored'))),
    );

    var lookup = await cache.lookup(http.Request('GET', url));
    final saved = await cache.onResponse(
      lookup,
      await inner.send(lookup.request),
    );
    await saved.stream.drain<void>();

    lookup = await cache.lookup(http.Request('GET', url));
    final error = http.RequestAbortedException(url);
    expect(await cache.onError(lookup, error), isNull);
  });

  test('steps: cache hit returns a response without sending', () async {
    final cache = HttpCache(options.copyWith(policy: CachePolicy.forceCache));
    final inner = _StreamClient(
      (rq) async => _streamed(rq, Stream.value(utf8.encode('stored'))),
    );

    var lookup = await cache.lookup(http.Request('GET', url));
    final saved = await cache.onResponse(
      lookup,
      await inner.send(lookup.request),
    );
    await saved.stream.drain<void>();

    lookup = await cache.lookup(http.Request('GET', url));
    expect(lookup.response, isNotNull);
    expect(await lookup.response!.stream.bytesToString(), 'stored');
    expect(inner.sent, hasLength(1));
  });

  test('failed save does not fail the streamed body', () async {
    final inner = _StreamClient(
      (rq) async => _streamed(rq, Stream.value(utf8.encode('body'))),
    );
    final client = CacheClient(
      inner,
      options: options.copyWith(store: _FailingSetStore()),
    );

    final resp = await client.send(http.Request('GET', url));
    expect(await resp.stream.bytesToString(), 'body');
  });

  test('unreadable body sends the request without validators', () async {
    var failBody = false;
    final cipherOptions = options.copyWith(
      cipher: CacheCipher(
        encrypt: (bytes) async => bytes,
        // Headers are JSON, the body is not.
        decrypt: (bytes) async => failBody && bytes.first != 0x7b
            ? throw Exception('corrupt')
            : bytes,
      ),
    );
    final inner = _StreamClient(
      (rq) async => rq.headers.containsKey(ifNoneMatchHeader)
          ? _streamed(rq, const Stream.empty(), status: 304)
          : _streamed(rq, Stream.value(utf8.encode('body'))),
    );
    final client = CacheClient(inner, options: cipherOptions);
    await client.get(url);

    failBody = true;
    final resp = await client.get(url);

    expect(resp.statusCode, 200);
    expect(resp.body, 'body');
    expect(inner.sent.last.headers.containsKey(ifNoneMatchHeader), isFalse);
  });

  test('304 merge keeps one header per name whatever its case', () async {
    final inner = _StreamClient(
      (rq) async => rq.headers.containsKey(ifNoneMatchHeader)
          ? _streamed(
              rq,
              const Stream.empty(),
              status: 304,
              headers: {etagHeader: '1234', dateHeader: 'new'},
            )
          : _streamed(
              rq,
              Stream.value(utf8.encode('body')),
              headers: {etagHeader: '1234', 'Date': 'old'},
            ),
    );
    final client = CacheClient(inner, options: options);
    await client.get(url);

    final resp = await client.get(url);
    final dates = resp.headers.entries.where(
      (e) => e.key.toLowerCase() == dateHeader,
    );
    expect(dates.map((e) => e.value), ['new']);
  });

  group('QUERY', () {
    late _StreamClient inner;
    late CacheClient client;

    setUp(() {
      inner = _StreamClient(
        (rq) async => _streamed(
          rq,
          Stream.value(utf8.encode('body')),
          headers: {cacheControlHeader: 'max-age=600'},
        ),
      );
      client = CacheClient(inner, options: options);
    });

    Future<void> send(http.BaseRequest rq) async =>
        (await client.send(rq)).stream.drain<void>();

    Future<void> query(String body) =>
        send(http.Request('QUERY', url)..body = body);

    test('is cached by body', () async {
      await query('a');
      await query('a');
      expect(inner.sent, hasLength(1));

      await query('b');
      expect(inner.sent, hasLength(2));
    });

    test('does not share the GET entry', () async {
      await client.get(url);
      await query('');
      expect(inner.sent, hasLength(2));
    });

    test('binary body is cached', () async {
      for (var i = 0; i < 2; i++) {
        await send(
          http.Request('QUERY', url)
            ..headers[contentTypeHeader] = 'application/cbor'
            ..bodyBytes = [0xa1, 0xff],
        );
      }
      expect(inner.sent, hasLength(1));
    });

    test('streamed body is sent uncached', () async {
      for (var i = 0; i < 2; i++) {
        final rq = http.StreamedRequest('QUERY', url);
        unawaited(rq.sink.close());
        await send(rq);
      }
      expect(inner.sent, hasLength(2));
    });
  });

  test('POST body not decodable is sent uncached', () async {
    final inner = _StreamClient(
      (rq) async => _streamed(rq, Stream.value(utf8.encode('body'))),
    );
    final client = CacheClient(
      inner,
      options: options.copyWith(allowPostMethod: true),
    );

    final resp = await client.post(url, body: [0xff, 0xfe]);
    expect(resp.body, 'body');
    expect(inner.sent, hasLength(1));
  });

  test('get falls back to cache on a body read error', () async {
    var fail = false;
    final inner = _StreamClient(
      (rq) async => _streamed(
        rq,
        fail
            ? Stream.fromFuture(
                Future<List<int>>.error(http.ClientException('reset')),
              )
            : Stream.value(utf8.encode('stored')),
      ),
    );
    final client = CacheClient(
      inner,
      options: options.copyWith(
        policy: CachePolicy.refresh,
        hitCacheOnNetworkFailure: true,
      ),
    );
    await client.get(url);

    fail = true;
    final resp = await client.get(url);
    expect(resp.body, 'stored');
  });

  test('steps: skipped method is not cacheable', () async {
    final lookup = await HttpCache(options).lookup(http.Request('PUT', url));
    expect(lookup.isCacheable, isFalse);
    expect(await HttpCache(options).onError(lookup, Exception()), isNull);
  });
}
