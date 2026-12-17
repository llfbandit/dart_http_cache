part of 'dio_cache_interceptor.dart';

/// A stored response, with the [StreamingCacheStore] entry it was read from.
typedef _Cached = ({CacheResponse response, StreamingEntry? streamed});

extension _DioCacheInterceptorUtils on DioCacheInterceptor {
  /// Gets cache options from given [request]
  /// or defaults to interceptor options.
  CacheOptions _getCacheOptions(RequestOptions request) {
    return request.getCacheOptions() ?? _options;
  }

  /// Gets cache store from given [options]
  /// or defaults to interceptor store.
  CacheStore _getCacheStore(CacheOptions options) {
    return options.store ?? _store;
  }

  /// Streaming store usable with [options]: ciphers need the whole content.
  StreamingCacheStore? _streaming(CacheOptions options) {
    final store = _getCacheStore(options);
    return store is StreamingCacheStore && options.cipher == null
        ? store
        : null;
  }

  /// Reads the content of [cached]. Returns null if the store deleted it.
  Future<_Cached?> _readContent(_Cached cached, CacheOptions options) async {
    if (cached.streamed case final streamed?) {
      final body = await _streaming(options)!.readContent(streamed);
      if (body == null) return null;

      final builder = BytesBuilder(copy: false);
      await body.forEach(builder.add);
      return (
        response: cached.response.copyWith(content: builder.takeBytes()),
        streamed: streamed,
      );
    }

    final read = await cached.response.readContent(
      options,
      readHeaders: false,
      readBody: true,
    );
    return (response: read, streamed: null);
  }

  /// Loads the cached response without its content.
  Future<_Cached?> _loadCacheResponse(String key, CacheOptions options) async {
    if (_streaming(options) case final streaming?) {
      // Content skipped. No cipher: nothing to decode.
      final entry = await streaming.getHeaders(key);
      return entry == null ? null : (response: entry.response, streamed: entry);
    }

    final cacheStore = _getCacheStore(options);
    final response = await cacheStore.get(key);
    final read = await response?.readContent(
      options,
      readHeaders: true,
      readBody: false,
    );
    return read == null ? null : (response: read, streamed: null);
  }

  /// Writes cached response to cache store if strategy allows it.
  ///
  /// [refreshed]: the entry to update after a 304. Writes the headers only.
  Future<void> _saveResponse(
    Response response,
    CacheOptions cacheOptions,
    String key, {
    int? statusCode,
    StreamingEntry? refreshed,
  }) async {
    final streaming = refreshed != null ? _streaming(cacheOptions) : null;

    final strategy =
        await CacheStrategyFactory(
          request: DioBaseRequest(response.requestOptions),
          response: DioBaseResponse(response),
          cacheOptions: cacheOptions,
        ).compute(
          cacheResponseBuilder: () => response.toCacheResponse(
            key: key,
            options: cacheOptions,
            withContent: streaming == null,
          ),
        );

    final cacheResp = strategy.cacheResponse;
    if (cacheResp != null) {
      // Does nothing if the store deleted or replaced the entry.
      if (streaming != null) {
        await streaming.setHeaders(refreshed!, cacheResp);
      } else {
        await _getCacheStore(cacheOptions).set(cacheResp);
      }

      // Update extra fields with cache info
      response.extra[extraCacheKey] = cacheResp.key;
      response.extra[extraFromNetworkKey] = CacheStrategyFactory
          .allowedStatusCodes
          .contains(statusCode);
    }
  }

  /// Cache key of [request], or null to skip the cache: not cacheable,
  /// cancelled, streamed response or [response] from cache.
  String? _getCacheKey(
    CacheOptions options,
    RequestOptions request, {
    Response? response,
    DioException? error,
  }) {
    if (error?.type == DioExceptionType.cancel ||
        request.responseType == ResponseType.stream ||
        response?.extra[extraCacheKey] != null) {
      return null;
    }

    return requestCacheKey(
      options,
      method: request.method,
      url: request.uri,
      // A fresh case-insensitive map: no copy needed.
      headers: request.getFlattenHeaders,
      body: () => request.data,
    );
  }
}
