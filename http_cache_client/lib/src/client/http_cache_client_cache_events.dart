part of 'http_cache_client.dart';

const String _getMethod = 'GET';
const String _postMethod = 'POST';

extension _CacheClientEvents on CacheClient {
  Future<http.Response> _onRequest(HttpBaseRequest request) async {
    final options = request.options;
    final method = request.inner.method;

    if (!_shouldSkip(method, options)) {
      // Early ends if policy does not require cache lookup.
      if (options.policy != CachePolicy.request &&
          options.policy != CachePolicy.forceCache) {
        return _sendUnstreamedRequest(request);
      }

      final hadConditions =
          request.headers[ifNoneMatchHeader] != null ||
          request.headers[ifModifiedSinceHeader] != null;

      final CacheStrategy strategy;
      try {
        strategy = await CacheStrategyFactory(
          request: request,
          cacheResponse: await _loadCacheResponse(
            request,
            readHeaders: true,
            readBody: false,
          ),
          cacheOptions: options,
        ).compute();

        if (strategy.cacheResponse case final hit?) {
          // Cache hit

          // Finish reading content from cached response
          var cacheResponse = await hit.readContent(
            options,
            readHeaders: false,
            readBody: true,
          );

          // Update cached response if needed; a failed write keeps the hit.
          try {
            cacheResponse = await _updateCacheResponse(cacheResponse, options);
          } catch (_) {}

          return cacheResponse.toResponse(request);
        }
      } catch (_) {
        // Cache is best-effort: a store failure falls back to the network.
        return _sendUnstreamedRequest(request);
      }

      // Requests with conditional request if available
      // or requests with given options
      if (strategy.request case final HttpBaseRequest conditional) {
        conditional.cacheConditional =
            !hadConditions &&
            (conditional.headers[ifNoneMatchHeader] != null ||
                conditional.headers[ifModifiedSinceHeader] != null);
        return _sendUnstreamedRequest(conditional);
      }
    }

    return _sendUnstreamedRequest(request);
  }

  Future<http.Response> _onResponse(
    http.Response response,
    HttpBaseRequest request,
  ) async {
    if (_shouldSkip(request.inner.method, request.options)) {
      return response;
    }

    final http.Response? result;
    try {
      result = await _cacheResponse(response, request);
    } catch (_) {
      // Cache is best-effort: a store failure must not fail a good response.
      return response;
    }

    // Our own conditional request got a 304 we can't serve: refetch without it.
    return result ?? _sendUnstreamedRequest(request.withoutCacheConditions());
  }

  /// Returns null when a 304 must be refetched without the cache's conditions.
  Future<http.Response?> _cacheResponse(
    http.Response response,
    HttpBaseRequest request,
  ) async {
    if (request.options.policy == CachePolicy.noCache) {
      // Delete previous potential cached response
      await _getCacheStore(request.options).delete(_getCacheKey(request));
    }

    if (response.statusCode == 304) {
      // Refresh the cached entry's headers from the 304. Without a readable
      // entry, refetch if possible, else pass the bodyless 304 through.
      http.Response? cacheResponse;
      try {
        cacheResponse = await _loadResponse(request);
      } catch (_) {}
      if (cacheResponse == null) {
        return request.canRefetchWithoutConditions ? null : response;
      }
      response = cacheResponse..updateCacheHeaders(response);
    } else if (isCacheCheckAllowed(response.statusCode, request.options)) {
      // Serve the cached entry as-is: only a 304 may refresh its headers.
      final cacheResponse = await _loadFallbackResponse(request);
      if (cacheResponse != null) return cacheResponse;
    }

    // A failed write must still return the merged entry on a 304.
    try {
      await _saveResponse(response, request);
    } catch (_) {}

    return response;
  }

  Future<http.Response> _onError(
    Object exception,
    HttpBaseRequest request,
  ) async {
    if (_shouldSkip(request.inner.method, request.options)) {
      throw exception;
    }

    if (isCacheCheckAllowed(null, request.options)) {
      // A store failure must not mask the original transport error.
      final cacheResponse = await _loadFallbackResponse(
        request,
      ).catchError((_) => null);
      if (cacheResponse != null) {
        return cacheResponse;
      }
    }

    throw exception;
  }

  /// Loads the cached response for an error fallback, ignoring entries past
  /// maxStale.
  Future<http.Response?> _loadFallbackResponse(HttpBaseRequest request) async {
    final existing = await _loadCacheResponse(
      request,
      readHeaders: true,
      readBody: true,
    );
    if (existing == null || existing.isStaled()) return null;
    return existing.toResponse(request);
  }
}
