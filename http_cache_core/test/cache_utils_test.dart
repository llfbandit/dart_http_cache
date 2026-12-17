import 'dart:convert';
import 'dart:typed_data';

import 'package:http_cache_core/http_cache_core.dart';
import 'package:test/test.dart';

void main() {
  test('isCacheCheckAllowed returns true on NOT_MODIFIED', () {
    expect(isCacheCheckAllowed(304, CacheOptions(store: null)), isTrue);
  });

  test('isCacheCheckAllowed returns true on network failure with option', () {
    expect(
      isCacheCheckAllowed(
        null,
        CacheOptions(store: null, hitCacheOnNetworkFailure: true),
      ),
      isTrue,
    );
  });

  test('isCacheCheckAllowed returns false on network failure', () {
    expect(isCacheCheckAllowed(null, CacheOptions(store: null)), isFalse);
  });

  test('isCacheCheckAllowed returns false on hitCacheOnErrorCodes', () {
    expect(isCacheCheckAllowed(500, CacheOptions(store: null)), isFalse);
  });

  test('isCacheCheckAllowed returns true on hitCacheOnErrorCodes', () {
    expect(
      isCacheCheckAllowed(
        500,
        CacheOptions(store: null, hitCacheOnErrorCodes: [500]),
      ),
      isTrue,
    );
  });

  group('requestCacheKey', () {
    final url = Uri.parse('https://ok.org/q');
    final options = CacheOptions(store: null);
    final bytes = Uint8List.fromList([0xff]);
    Object? undecodable() => throw const FormatException();

    String? key(
      String method, {
      Object? body,
      Object? Function()? read,
      Object? Function()? content,
      CacheOptions? opts,
      Map<String, String>? headers,
    }) => requestCacheKey(
      opts ?? options,
      method: method,
      url: url,
      headers: () => {...?headers},
      body: read ?? () => body,
      content: content,
    );

    /// Options whose keyBuilder records the body and headers it gets.
    CacheOptions recording(void Function(Object?, Map<String, String>?) seen) =>
        options.copyWith(
          keyBuilder: ({required url, headers, body}) {
            seen(body, headers);
            return 'k';
          },
        );

    test('GET is the keyBuilder key', () {
      expect(key('get'), options.keyBuilder(url: url));
    });

    test('POST needs allowPostMethod', () {
      expect(key('POST'), isNull);
      final opts = options.copyWith(allowPostMethod: true);
      expect(key('POST', opts: opts), options.keyBuilder(url: url));
    });

    test('other methods are not cached and read nothing', () {
      Never fail() => throw StateError('read');
      expect(
        requestCacheKey(
          options,
          method: 'PUT',
          url: url,
          headers: fail,
          body: fail,
        ),
        isNull,
      );
      expect(key('DELETE'), isNull);
    });

    test('validators are not given to the keyBuilder', () {
      Map<String, String>? seen;
      key(
        'GET',
        opts: recording((_, headers) => seen = headers),
        headers: {ifNoneMatchHeader: '1', 'Accept': 'a'},
      );
      expect(seen?.keys, ['Accept']);
    });

    test('QUERY includes the body', () {
      final a = key('QUERY', body: '{"a":1}');
      expect(a, isNotNull);
      expect(a, isNot(options.keyBuilder(url: url)));
      expect(key('QUERY', body: '{"a":1}'), a);
      expect(key('QUERY', body: '{"a":2}'), isNot(a));
    });

    test('QUERY ignores the content type', () {
      final type = {contentTypeHeader: 'application/json'};
      expect(key('QUERY', body: 'a', headers: type), key('QUERY', body: 'a'));
    });

    test('QUERY with string or bytes of same bytes share a key', () {
      expect(
        key('QUERY', body: utf8.encode('{"a":1}')),
        key('QUERY', body: '{"a":1}'),
      );
      expect(key('QUERY', body: Uint8List(0)), key('QUERY', body: ''));
    });

    test('QUERY with a JSON value never shares a string key', () {
      expect(
        key('QUERY', body: {'a': 1}),
        isNot(key('QUERY', body: '{"a":1}')),
      );
      expect(key('QUERY', body: [1, 2]), isNot(key('QUERY', body: '[1,2]')));
      expect(key('QUERY', body: [123, 125]), isNot(key('QUERY', body: '{}')));
      expect(
        key('QUERY', body: [1, 2, 3]),
        isNot(key('QUERY', body: [1, 2, 259])),
      );
    });

    test('QUERY content is hashed in place of the body', () {
      expect(
        key('QUERY', read: undecodable, content: () => bytes),
        key('QUERY', body: bytes),
      );

      // POST still needs a readable body.
      final post = options.copyWith(allowPostMethod: true);
      expect(
        key('POST', opts: post, read: undecodable, content: () => bytes),
        isNull,
      );
    });

    test('QUERY body is not given to the keyBuilder', () {
      var reads = 0;
      Object? read() => ++reads;

      Object? seen = 'none';
      final opts = recording((body, _) => seen = body);
      expect(
        key('QUERY', opts: opts, read: read, content: () => bytes),
        isNotNull,
      );
      expect(reads, 0);
      expect(seen, isNull);

      seen = 'none';
      expect(key('QUERY', opts: opts, body: 'a'), isNotNull);
      expect(seen, isNull);
    });

    test('QUERY without a body reads no headers', () {
      Never fail() => throw StateError('read');
      expect(
        requestCacheKey(
          options,
          method: 'QUERY',
          url: url,
          headers: fail,
          body: () => null,
        ),
        isNull,
      );
    });

    test('QUERY without a readable body is not cached', () {
      expect(key('QUERY'), isNull);
      expect(key('QUERY', body: Object()), isNull);
      expect(key('QUERY', read: undecodable), isNull);
    });
  });
}
