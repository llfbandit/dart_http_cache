import 'dart:async';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http_cache_core/http_cache_core.dart';

import '../extension/cache_response_extension.dart';
import '../extension/response_extension.dart';
import '../model/http_base_request.dart';
import '../model/http_base_response.dart';

/// Result of [HttpCache.lookup].
///
/// Either [response] is set and must be used as is, or [request] must be sent
/// and its outcome given back to [HttpCache.onResponse] / [HttpCache.onError].
final class CacheLookup {
  /// The request to send. It is a copy when the cache adds validators.
  final http.BaseRequest request;

  /// The cached response, or null. If its body fails, send [request] again.
  final http.StreamedResponse? response;

  /// Options applied to this request.
  final CacheOptions options;

  final http.BaseRequest _original;
  final DateTime _requestDate;
  final String? _key;

  /// Entry the validators were taken from, body read (unless [_streamed]).
  final CacheResponse? _validated;

  /// [_validated] as read from a [StreamingCacheStore].
  final StreamingEntry? _streamed;

  CacheLookup._({
    required this.request,
    required this.options,
    required http.BaseRequest original,
    required DateTime requestDate,
    required String? key,
    CacheResponse? validated,
    StreamingEntry? streamed,
    this.response,
  }) : _original = original,
       _requestDate = requestDate,
       _key = key,
       _validated = validated ?? streamed?.response,
       _streamed = streamed;

  /// Whether the cache handles this request at all (method allowed).
  bool get isCacheable => _key != null;
}

/// HTTP cache exposed as steps around a send.
///
/// Use this when you need to own the send (timeouts, cancellation, retries,
/// progress...) while keeping the cache behaviour:
///
/// ```dart
/// final lookup = await cache.lookup(request);
/// if (lookup.response case final cached?) return cached;
/// try {
///   var response = await cache.onResponse(
///     lookup,
///     await inner.send(lookup.request),
///   );
///   if (cache.refetch(lookup, response) case final retry?) {
///     await response.stream.drain<void>();
///     response = await cache.onResponse(retry, await inner.send(retry.request));
///   }
///   return response;
/// } catch (e) {
///   return await cache.onError(lookup, e) ?? (throw e);
/// }
/// ```
///
/// [CacheClient] is a thin wrapper doing exactly that.
class HttpCache {
  /// Default options, used when none are given to [lookup].
  final CacheOptions options;

  /// Maximum body size in bytes to store, null for no limit.
  final int? maxBodySize;

  HttpCache(this.options, {this.maxBodySize})
    : assert(options.store != null),
      assert(maxBodySize == null || maxBodySize >= 0);

  /// Looks the [request] up in the cache.
  ///
  /// [options] overrides the default options for this request.
  Future<CacheLookup> lookup(
    http.BaseRequest request, {
    CacheOptions? options,
  }) async {
    final opts = options ?? this.options;
    final requestDate = DateTime.now();

    if (_shouldSkip(request.method, opts)) {
      return CacheLookup._(
        request: request,
        options: opts,
        original: request,
        requestDate: requestDate,
        key: null,
      );
    }

    final String key;
    try {
      key = _cacheKey(request, opts);
    } on FormatException {
      // Body not decodable with its encoding: send it uncached.
      return CacheLookup._(
        request: request,
        options: opts,
        original: request,
        requestDate: requestDate,
        key: null,
      );
    }
    CacheLookup send(
      http.BaseRequest toSend, {
      CacheResponse? validated,
      StreamingEntry? streamed,
    }) => CacheLookup._(
      request: toSend,
      options: opts,
      original: request,
      requestDate: requestDate,
      key: key,
      validated: validated,
      streamed: streamed,
    );

    // Early ends if policy does not require cache lookup.
    if (opts.policy != CachePolicy.request &&
        opts.policy != CachePolicy.forceCache) {
      return send(request);
    }

    final streaming = _streaming(opts);
    final baseRequest = HttpBaseRequest(request);
    final StreamingEntry? streamed;
    final CacheResponse? stored;
    http.StreamedResponse? hit;
    try {
      // A streaming store skips the content. No cipher: nothing to decode.
      streamed = await streaming?.getHeaders(key);
      stored = streaming != null
          ? streamed?.response
          : await _loadCacheResponse(key, opts, readBody: false);
      final strategy = await CacheStrategyFactory(
        request: baseRequest,
        cacheResponse: stored,
        cacheOptions: opts,
      ).compute();

      if (strategy.cacheResponse case var cached?) {
        if (streaming != null) {
          final body = await streaming.readContent(streamed!);
          if (body == null) return send(request); // Gone since.

          hit = cached.toStreamedResponse(request, body: body);
        } else {
          cached = await cached.readContent(
            opts,
            readHeaders: false,
            readBody: true,
          );
          hit = cached.toStreamedResponse(request);
        }

        // Push off maxStale if needed; a failed write keeps the hit.
        try {
          await touchMaxStale(cached, opts, _store(opts), streamed: streamed);
        } catch (_) {}
      }
    } catch (_) {
      // Cache is best-effort: a store failure falls back to the network.
      return send(request);
    }

    if (hit != null) {
      return CacheLookup._(
        request: request,
        options: opts,
        original: request,
        requestDate: requestDate,
        key: key,
        response: hit,
      );
    }

    if (baseRequest.hasHeaderChanges) {
      final copy = _copyRequest(request, baseRequest.headers);
      // A 304 needs the body, so read it now.
      if (copy != null) {
        if (streamed != null) return send(copy, streamed: streamed);
        try {
          final validated = await stored?.readContent(
            opts,
            readHeaders: false,
            readBody: true,
          );
          if (validated != null) return send(copy, validated: validated);
        } catch (_) {}
      }
    }
    return send(request);
  }

  /// Returns the response for the caller and saves it to the cache when
  /// allowed. See [refetch] for a 304.
  Future<http.StreamedResponse> onResponse(
    CacheLookup lookup,
    http.StreamedResponse response,
  ) => _onResponse(lookup, response, buffered: false);

  /// [buffered]: the caller reads the whole body anyway. A storable body is
  /// then read once and shared with the store instead of copied.
  Future<http.StreamedResponse> _onResponse(
    CacheLookup lookup,
    http.StreamedResponse response, {
    required bool buffered,
  }) async {
    final key = lookup._key;
    if (key == null) return response;

    final opts = lookup.options;
    final store = _store(opts);

    if (opts.policy == CachePolicy.noCache) {
      // Delete previous potential cached response
      try {
        await store.delete(key);
      } catch (_) {}
    }

    final statusCode = response.statusCode;
    final streaming = _streaming(opts);

    if (statusCode == 304) {
      return await _revalidate(lookup, key, response) ??
          _passThrough(lookup, response);
    }

    if (isCacheCheckAllowed(statusCode, opts)) {
      // Configured error code: serve the stored copy as is when available.
      final cached = await _fallback(lookup, key);
      if (cached != null) {
        await response.stream.drain<void>();
        return cached;
      }
    }

    // Event streams never end: never buffer them.
    if (_isEventStream(response)) return _passThrough(lookup, response);

    final maxBodySize = this.maxBodySize;
    if (maxBodySize != null && (response.contentLength ?? 0) > maxBodySize) {
      return _passThrough(lookup, response);
    }

    final entry = await _storableEntry(lookup, response, const []);
    if (entry == null) return _passThrough(lookup, response);

    Future<void> save(Uint8List bytes) async {
      final full = entry.copyWith(content: bytes);
      await store.set(await full.writeContent(opts));
    }

    if (!buffered) {
      return _copyResponse(
        lookup,
        response,
        streaming != null
            ? () async => _SinkWriter(await streaming.openWrite(entry))
            : () async => _MemoryWriter(save),
      );
    }

    final bytes = await _readAll(response.stream);
    if (maxBodySize == null || bytes.length <= maxBodySize) {
      // Cache is best-effort: a failed save must not fail the response.
      try {
        await save(bytes);
      } catch (_) {}
    }

    return BytesStreamedResponse(
      bytes,
      response.statusCode,
      request: lookup._original,
      headers: response.headers,
      isRedirect: response.isRedirect,
      persistentConnection: response.persistentConnection,
      reasonPhrase: response.reasonPhrase,
    );
  }

  /// Collects [stream] without copying chunks.
  static Future<Uint8List> _readAll(Stream<List<int>> stream) async {
    final builder = BytesBuilder(copy: false);
    await stream.forEach(builder.add);
    return builder.takeBytes();
  }

  /// Returns a new lookup when a 304 has no cached entry anymore, null
  /// otherwise. Drain [response], then send the new lookup request.
  CacheLookup? refetch(CacheLookup lookup, http.BaseResponse response) {
    if (response.statusCode != 304 || lookup._validated == null) return null;

    return CacheLookup._(
      request: lookup._original,
      options: lookup.options,
      original: lookup._original,
      requestDate: DateTime.now(),
      key: lookup._key,
    );
  }

  /// Returns the cached response for [error], or null to rethrow it.
  Future<http.StreamedResponse?> onError(
    CacheLookup lookup,
    Object error,
  ) async {
    // Aborted by the caller: not a network failure.
    if (error is http.RequestAbortedException) return null;

    final key = lookup._key;
    if (key == null) return null;

    if (!isCacheCheckAllowed(null, lookup.options)) return null;

    return _fallback(lookup, key);
  }

  /// Streaming store usable with [options]: ciphers need the whole content.
  StreamingCacheStore? _streaming(CacheOptions options) {
    final store = _store(options);
    return store is StreamingCacheStore && options.cipher == null
        ? store
        : null;
  }

  /// Stored response for an error fallback, ignoring entries past maxStale.
  Future<http.StreamedResponse?> _fallback(
    CacheLookup lookup,
    String key,
  ) async {
    final opts = lookup.options;
    final streaming = _streaming(opts);
    try {
      if (streaming == null) {
        final cached = await _loadCacheResponse(key, opts, readBody: true);
        if (cached == null || cached.isStaled()) return null;
        return cached.toStreamedResponse(lookup._original);
      }

      final entry = await streaming.getHeaders(key);
      if (entry == null || entry.response.isStaled()) return null;

      final body = await streaming.readContent(entry);
      if (body == null) return null;

      return entry.response.toStreamedResponse(lookup._original, body: body);
    } catch (_) {
      return null;
    }
  }

  /// Updates the cached entry with the 304 headers and returns it, or null.
  Future<http.StreamedResponse?> _revalidate(
    CacheLookup lookup,
    String key,
    http.StreamedResponse notModified,
  ) async {
    final opts = lookup.options;
    final streaming = _streaming(opts);

    final StreamingEntry? streamed;
    final CacheResponse? cached;
    try {
      // Caller's own validators: merged into the stored entry.
      streamed = streaming == null
          ? null
          : lookup._streamed ?? await streaming.getHeaders(key);
      cached = streaming != null
          ? streamed?.response
          : lookup._validated ??
                await _loadCacheResponse(key, opts, readBody: true);
    } catch (_) {
      return null;
    }
    if (cached == null) return null;

    // Only status and headers are read.
    final merged = http.Response.bytes(
      const [],
      cached.statusCode,
      headers: mergeRevalidationHeaders(cached.getHeaders(), notModified),
      request: lookup._original,
    );

    final entry = await _storableEntry(
      lookup,
      merged,
      streaming != null ? const [] : cached.content ?? const [],
    );

    if (streaming == null) {
      if (entry != null) {
        // A failed write must still return the merged entry.
        try {
          await _store(opts).set(await entry.writeContent(opts));
        } catch (_) {}
      }

      await notModified.stream.drain<void>();
      return cached.toStreamedResponse(
        lookup._original,
        headers: merged.headers,
      );
    }

    // Both refused if the validated content left the store meanwhile: never
    // merged into, nor served with, another response.
    if (entry != null) {
      try {
        if (!await streaming.setHeaders(streamed!, entry)) return null;
      } catch (_) {
        // A failed write must still return the merged entry.
      }
    }
    final Stream<List<int>>? body;
    try {
      body = await streaming.readContent(streamed!);
    } catch (_) {
      return null;
    }
    if (body == null) return null;

    // Drained last: a null result passes the 304 through.
    await notModified.stream.drain<void>();
    return cached.toStreamedResponse(
      lookup._original,
      headers: merged.headers,
      body: body,
    );
  }

  /// Returns a cache entry if the cache can store [response].
  Future<CacheResponse?> _storableEntry(
    CacheLookup lookup,
    http.BaseResponse response,
    List<int> content,
  ) async {
    final url = lookup._original.url;
    final strategy =
        await CacheStrategyFactory(
          request: HttpBaseRequest(lookup.request),
          response: HttpBaseResponse(response, requestUri: url),
          cacheOptions: lookup.options,
        ).compute(
          cacheResponseBuilder: () async => response.toCacheResponse(
            key: lookup._key!,
            options: lookup.options,
            requestDate: lookup._requestDate,
            url: url,
            content: content,
          ),
        );

    return strategy.cacheResponse;
  }

  /// Copies the body to the cache while the caller reads it.
  http.StreamedResponse _copyResponse(
    CacheLookup lookup,
    http.StreamedResponse response,
    Future<_BodyWriter> Function() open,
  ) {
    _BodyWriter? writer;
    var cancelled = false;
    var size = 0;
    late final StreamSubscription<List<int>> subscription;
    final controller = StreamController<List<int>>(sync: true);

    // Cache is best-effort: writer failures never fail the body.
    void drop() {
      final current = writer;
      writer = null;
      if (current != null) unawaited(_quietly(current.abort));
    }

    controller
      ..onListen = () {
        subscription = response.stream.listen(
          (chunk) {
            controller.add(chunk);

            final current = writer;
            if (current == null) return;

            size += chunk.length;
            if (maxBodySize case final max? when size > max) {
              drop(); // Too large: stop copying.
              return;
            }

            final pending = current.add(chunk);
            if (pending is Future<void>) {
              subscription.pause();
              pending
                  .then((_) {}, onError: (_) => drop())
                  .whenComplete(subscription.resume);
            }
          },
          onError: (Object e, StackTrace st) {
            drop();
            controller.addError(e, st);
            controller.close();
          },
          onDone: () async {
            final current = writer;
            writer = null;
            if (current != null) await _quietly(current.commit);
            await controller.close();
          },
          cancelOnError: true,
        );

        subscription.pause();
        open()
            .then<void>((opened) {
              // Cancelled while opening: nobody will commit it.
              if (cancelled) {
                unawaited(_quietly(opened.abort));
              } else {
                writer = opened;
              }
            }, onError: (_) {})
            .whenComplete(subscription.resume);
      }
      ..onPause = (() => subscription.pause())
      ..onResume = (() => subscription.resume())
      ..onCancel = () {
        cancelled = true;
        drop();
        return subscription.cancel();
      };

    return _withBody(lookup, response, controller.stream);
  }

  static Future<void> _quietly(Future<void> Function() action) async {
    try {
      await action();
    } catch (_) {}
  }

  /// [response] as is, or pointing to the caller's request when a copy was
  /// sent, like every other response returned by the cache.
  http.StreamedResponse _passThrough(
    CacheLookup lookup,
    http.StreamedResponse response,
  ) {
    if (identical(lookup.request, lookup._original)) return response;
    return _withBody(lookup, response, response.stream);
  }

  http.StreamedResponse _withBody(
    CacheLookup lookup,
    http.StreamedResponse response,
    Stream<List<int>> body,
  ) {
    return http.StreamedResponse(
      body,
      response.statusCode,
      contentLength: response.contentLength,
      request: lookup._original,
      headers: response.headers,
      isRedirect: response.isRedirect,
      persistentConnection: response.persistentConnection,
      reasonPhrase: response.reasonPhrase,
    );
  }

  bool _isEventStream(http.BaseResponse response) {
    final type = response.headers[contentTypeHeader];
    return type != null &&
        type.split(';').first.trim().toLowerCase() == 'text/event-stream';
  }

  bool _shouldSkip(String method, CacheOptions options) {
    final rqMethod = method.toUpperCase();
    if (rqMethod == 'GET') return false;
    if (options.allowPostMethod && rqMethod == 'POST') return false;
    return !(options.allowQueryMethod && rqMethod == 'QUERY');
  }

  CacheStore _store(CacheOptions options) =>
      options.store ?? this.options.store!;

  String _cacheKey(http.BaseRequest request, CacheOptions options) {
    // Ignore caller validators so the key stays stable across revalidations.
    final headers = copyHeaders(request.headers)
      ..removeWhere(
        (key, _) => conditionalRequestHeaders.contains(key.toLowerCase()),
      );

    return options.keyBuilder(
      url: request.url,
      headers: headers,
      body: request is http.Request ? request.body : null,
    );
  }

  Future<CacheResponse?> _loadCacheResponse(
    String key,
    CacheOptions options, {
    required bool readBody,
  }) async {
    final response = await _store(options).get(key);

    return response?.readContent(
      options,
      readHeaders: true,
      readBody: readBody,
    );
  }

  /// Copies [request] with [headers], or null when its body can't be copied.
  http.BaseRequest? _copyRequest(
    http.BaseRequest request,
    Map<String, String> headers,
  ) {
    if (request is! http.Request) return null;

    final copy = request is http.Abortable
        ? http.AbortableRequest(
            request.method,
            request.url,
            abortTrigger: (request as http.Abortable).abortTrigger,
          )
        : http.Request(request.method, request.url);

    copy
      ..encoding = request.encoding
      ..bodyBytes = request.bodyBytes
      ..headers.addAll(headers)
      ..followRedirects = request.followRedirects
      ..maxRedirects = request.maxRedirects
      ..persistentConnection = request.persistentConnection;

    return copy;
  }
}

/// [HttpCache.onResponse] for callers reading the whole body anyway: a
/// storable body is read once and shared with the store. Not exported.
Future<http.StreamedResponse> onResponseBuffered(
  HttpCache cache,
  CacheLookup lookup,
  http.StreamedResponse response,
) => cache._onResponse(lookup, response, buffered: true);

/// Where a copied body goes.
abstract interface class _BodyWriter {
  /// May complete synchronously (returns null) when nothing needs awaiting.
  FutureOr<void> add(List<int> chunk);

  Future<void> commit();

  Future<void> abort();
}

/// Copies the body in memory, saved on commit.
class _MemoryWriter implements _BodyWriter {
  final Future<void> Function(Uint8List bytes) _save;
  final _bytes = BytesBuilder(copy: false);

  _MemoryWriter(this._save);

  @override
  void add(List<int> chunk) => _bytes.add(chunk);

  @override
  Future<void> commit() => _save(_bytes.takeBytes());

  @override
  Future<void> abort() async => _bytes.clear();
}

/// Streams the body to a [StreamingCacheStore].
class _SinkWriter implements _BodyWriter {
  final CacheContentSink _sink;

  _SinkWriter(this._sink);

  @override
  Future<void> add(List<int> chunk) => _sink.add(chunk);

  @override
  Future<void> commit() => _sink.commit();

  @override
  Future<void> abort() => _sink.abort();
}
