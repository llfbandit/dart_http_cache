import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http_cache_client/http_cache_client.dart';
import 'package:test/test.dart';

/// In-memory [StreamingCacheStore] counting calls.
class _StreamingStore extends MemCacheStore implements StreamingCacheStore {
  final calls = <String, int>{};
  final commits = <String, List<int>>{};
  Completer<void>? addGate;

  /// Runs before [setHeaders] reads the entry.
  Future<void> Function()? onSetHeaders;

  /// Content version per key: changed by content writes only.
  final _versions = <String, Object>{};

  /// Stores [response] as a new content, uncounted.
  Future<void> rawSet(CacheResponse response) {
    _versions[response.key] = Object();
    return super.set(response);
  }

  void _count(String name) => calls[name] = (calls[name] ?? 0) + 1;

  int count(String name) => calls[name] ?? 0;

  @override
  Future<CacheResponse?> get(String key) {
    _count('get');
    return super.get(key);
  }

  @override
  Future<void> set(CacheResponse response) {
    _count('set');
    return rawSet(response);
  }

  @override
  Future<StreamingEntry?> getHeaders(String key) async {
    _count('getHeaders');
    final entry = await super.get(key);
    if (entry == null) return null;
    return StreamingEntry(_withoutContent(entry), _versions[key]!);
  }

  @override
  Future<Stream<List<int>>?> readContent(StreamingEntry stored) async {
    _count('readContent');
    final key = stored.response.key;
    final entry = await super.get(key);
    if (entry == null || _versions[key] != stored.version) return null;
    final content = entry.content ?? const <int>[];
    // Two chunks to check streaming.
    final half = content.length ~/ 2;
    return Stream.fromIterable([
      content.sublist(0, half),
      content.sublist(half),
    ]);
  }

  @override
  Future<bool> setHeaders(StreamingEntry stored, CacheResponse response) async {
    _count('setHeaders');
    await onSetHeaders?.call();
    final key = stored.response.key;
    final entry = await super.get(key);
    if (entry == null || _versions[key] != stored.version) return false;
    await super.set(response.copyWith(content: entry.content));
    return true;
  }

  @override
  Future<CacheContentSink> openWrite(CacheResponse response) async {
    _count('openWrite');
    return _Sink(this, response);
  }

  static CacheResponse _withoutContent(CacheResponse e) => CacheResponse(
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
}

class _Sink implements CacheContentSink {
  final _StreamingStore store;
  final CacheResponse response;
  final bytes = <int>[];

  _Sink(this.store, this.response);

  @override
  Future<void> add(List<int> chunk) async {
    store._count('add');
    await store.addGate?.future;
    bytes.addAll(chunk);
  }

  @override
  Future<void> commit() async {
    store._count('commit');
    store.commits[response.key] = bytes;
    await store.rawSet(response.copyWith(content: bytes));
  }

  @override
  Future<void> abort() async => store._count('abort');
}

class _Client extends http.BaseClient {
  final Future<http.StreamedResponse> Function(http.BaseRequest) handler;
  final sent = <http.BaseRequest>[];

  _Client(this.handler);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    sent.add(request);
    return handler(request);
  }
}

http.StreamedResponse _resp(
  http.BaseRequest request,
  Stream<List<int>> body, {
  int status = 200,
  Map<String, String> headers = const {etagHeader: '1234'},
}) => http.StreamedResponse(body, status, headers: headers, request: request);

void main() {
  final url = Uri.http('ok.org', '/ok');
  late _StreamingStore store;
  late CacheOptions options;
  late String key;

  setUp(() {
    store = _StreamingStore();
    options = CacheOptions(store: store);
    key = options.keyBuilder(url: url);
  });

  /// Stores 'body' (stale: etag only) through the client, then resets counts.
  Future<void> prime(CacheClient client) async {
    final resp = await client.send(http.Request('GET', url));
    await resp.stream.drain<void>();
    store.calls.clear();
  }

  test('network body is streamed to the store', () async {
    final body = StreamController<List<int>>();
    final client = CacheClient(
      _Client((rq) async => _resp(rq, body.stream)),
      options: options,
    );

    final resp = await client.send(http.Request('GET', url));
    final chunks = <String>[];
    final done = resp.stream
        .listen((c) => chunks.add(utf8.decode(c)))
        .asFuture<void>();

    body.add(utf8.encode('a'));
    body.add(utf8.encode('b'));
    await body.close();
    await done;

    expect(chunks, ['a', 'b']);
    expect(utf8.decode(store.commits[key]!), 'ab');
    expect(store.count('add'), 2);
    expect(store.count('set'), 0);
  });

  test('slow store writes slow the body down', () async {
    final client = CacheClient(
      _Client(
        (rq) async => _resp(
          rq,
          Stream.fromIterable([utf8.encode('a'), utf8.encode('b')]),
        ),
      ),
      options: options,
    );
    store.addGate = Completer<void>();

    final resp = await client.send(http.Request('GET', url));
    final chunks = <String>[];
    final done = resp.stream
        .listen((c) => chunks.add(utf8.decode(c)))
        .asFuture<void>();

    await pumpEventQueue();
    expect(chunks, ['a']); // 'b' waits for the first write.

    store.addGate!.complete();
    await done;
    expect(chunks, ['a', 'b']);
    expect(utf8.decode(store.commits[key]!), 'ab');
  });

  test('unread body opens no store writer', () async {
    final client = CacheClient(
      _Client((rq) async => _resp(rq, Stream.value(utf8.encode('body')))),
      options: options,
    );

    await client.send(http.Request('GET', url));
    expect(store.count('openWrite'), 0);
  });

  test('cancelled body and body over maxBodySize are aborted', () async {
    final body = StreamController<List<int>>();
    var client = CacheClient(
      _Client((rq) async => _resp(rq, body.stream)),
      options: options,
    );
    final sub = (await client.send(
      http.Request('GET', url),
    )).stream.listen(null);
    body.add([1]);
    await pumpEventQueue();
    await sub.cancel();
    expect(store.count('abort'), 1);

    client = CacheClient(
      _Client((rq) async => _resp(rq, Stream.value(utf8.encode('abcdef')))),
      options: options,
      maxBodySize: 4,
    );
    final resp = await client.send(http.Request('GET', url));
    expect(await resp.stream.bytesToString(), 'abcdef');
    expect(store.count('abort'), 2);
    expect(store.commits, isEmpty);
  });

  test('hit is streamed from the store, content not loaded', () async {
    final client = CacheClient(
      _Client(
        (rq) async => _resp(
          rq,
          Stream.value(utf8.encode('body')),
          headers: {cacheControlHeader: 'max-age=60'},
        ),
      ),
      options: options.copyWith(maxStale: const Duration(days: 1)),
    );
    await prime(client);

    final resp = await client.send(http.Request('GET', url));
    expect(await resp.stream.bytesToString(), 'body');
    expect(store.count('get'), 0);
    expect(store.count('readContent'), 1);
  });

  test('stale entry answered by 200 never loads the content', () async {
    var calls = 0;
    final client = CacheClient(
      _Client(
        (rq) async => _resp(rq, Stream.value(utf8.encode('v${calls++}'))),
      ),
      options: options,
    );
    await prime(client);

    final resp = await client.get(url);
    expect(resp.body, 'v1');
    expect(store.count('get'), 0);
    expect(store.count('readContent'), 0);
  });

  test('304 streams the content and updates headers only', () async {
    final client = CacheClient(
      _Client(
        (rq) async => rq.headers.containsKey(ifNoneMatchHeader)
            ? _resp(
                rq,
                const Stream.empty(),
                status: 304,
                headers: {etagHeader: '1234', cacheControlHeader: 'max-age=5'},
              )
            : _resp(rq, Stream.value(utf8.encode('body'))),
      ),
      options: options,
    );
    await prime(client);

    final resp = await client.send(http.Request('GET', url));
    expect(resp.statusCode, 200);
    expect(resp.headers[cacheControlHeader], 'max-age=5');
    expect(await resp.stream.bytesToString(), 'body');
    expect(store.count('setHeaders'), 1);
    expect(store.count('set'), 0);
    expect(store.count('get'), 0);
    expect((await store.getHeaders(key))!.response.cacheControl.maxAge, 5);
  });

  test('304 with content gone meanwhile resends the request', () async {
    final client = CacheClient(
      _Client((rq) async {
        if (rq.headers.containsKey(ifNoneMatchHeader)) {
          await store.delete(key); // Evicted while the request flies.
          return _resp(rq, const Stream.empty(), status: 304);
        }
        return _resp(rq, Stream.value(utf8.encode('fresh')));
      }),
      options: options,
    );
    await prime(client);

    final resp = await client.get(url);
    expect(resp.statusCode, 200);
    expect(resp.body, 'fresh');
    expect(resp.request!.headers.containsKey(ifNoneMatchHeader), isFalse);
  });

  test('304 with content replaced meanwhile resends the request', () async {
    final client = CacheClient(
      _Client((rq) async {
        if (rq.headers.containsKey(ifNoneMatchHeader)) {
          // Newer 200 stored by another request while this one flies.
          final stored = (await store.get(key))!;
          await store.rawSet(
            stored.copyWith(eTag: '5678', content: utf8.encode('newer')),
          );
          return _resp(rq, const Stream.empty(), status: 304);
        }
        return _resp(rq, Stream.value(utf8.encode('fresh')));
      }),
      options: options,
    );
    await prime(client);

    final resp = await client.get(url);
    expect(resp.statusCode, 200);
    expect(resp.body, 'fresh');
    expect(resp.request!.headers.containsKey(ifNoneMatchHeader), isFalse);
    expect(store.count('setHeaders'), 1); // Refused: another content.
  });

  test('304 with content replaced under the same ETag resends', () async {
    final client = CacheClient(
      _Client((rq) async {
        if (rq.headers.containsKey(ifNoneMatchHeader)) {
          // Same ETag: only the content version tells them apart.
          final stored = (await store.get(key))!;
          await store.rawSet(stored.copyWith(content: utf8.encode('newer')));
          return _resp(rq, const Stream.empty(), status: 304);
        }
        return _resp(rq, Stream.value(utf8.encode('fresh')));
      }),
      options: options,
    );
    await prime(client);

    final resp = await client.get(url);
    expect(resp.body, 'fresh');
    expect(resp.request!.headers.containsKey(ifNoneMatchHeader), isFalse);
  });

  test('hit maxStale refresh skipped when entry replaced since read', () async {
    final network = _Client(
      (rq) async => _resp(
        rq,
        Stream.value(utf8.encode('body')),
        headers: {cacheControlHeader: 'max-age=60'},
      ),
    );
    await prime(CacheClient(network, options: options));

    store.onSetHeaders = () async {
      final stored = (await store.get(key))!;
      await store.rawSet(
        stored.copyWith(eTag: '5678', content: utf8.encode('newer')),
      );
    };

    final client = CacheClient(
      network,
      options: options.copyWith(maxStale: const Duration(days: 1)),
    );
    final resp = await client.send(http.Request('GET', url));
    expect(await resp.stream.bytesToString(), 'body');

    expect(store.count('setHeaders'), 1);
    final stored = (await store.get(key))!;
    expect(stored.eTag, '5678');
    expect(stored.maxStale, isNull);
    expect(utf8.decode(stored.content!), 'newer');
  });

  test('network failure falls back to the streamed content', () async {
    var fail = false;
    final client = CacheClient(
      _Client(
        (rq) async => fail
            ? throw http.ClientException('offline')
            : _resp(rq, Stream.value(utf8.encode('body'))),
      ),
      options: options.copyWith(
        policy: CachePolicy.refresh,
        hitCacheOnNetworkFailure: true,
      ),
    );
    await prime(client);

    fail = true;
    expect((await client.get(url)).body, 'body');
    expect(store.count('get'), 0);
    expect(store.count('readContent'), 1);
  });

  test('cipher disables streaming', () async {
    final client = CacheClient(
      _Client((rq) async => _resp(rq, Stream.value(utf8.encode('body')))),
      options: options.copyWith(
        cipher: CacheCipher(
          encrypt: (bytes) async => bytes,
          decrypt: (bytes) async => bytes,
        ),
      ),
    );

    final resp = await client.send(http.Request('GET', url));
    await resp.stream.drain<void>();
    expect(store.count('set'), 1);
    expect(store.count('openWrite'), 0);
  });
}
