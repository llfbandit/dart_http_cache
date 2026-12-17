import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio_cache_interceptor/src/model/dio_base_response.dart';
import 'package:dio_cache_interceptor/src/extension/cache_response_extension.dart';
import 'package:dio_cache_interceptor/src/extension/request_extension.dart';
import 'package:http_cache_core/http_cache_core.dart';

import 'model/dio_base_request.dart';
import 'extension/response_extension.dart';

part 'dio_cache_interceptor_cache_utils.dart';

/// Cache interceptor
class DioCacheInterceptor extends Interceptor {
  final CacheOptions _options;
  final CacheStore _store;
  final bool _callResponseInterceptorsOnCacheHit;

  /// [callResponseInterceptorsOnCacheHit]: when false, Dio skips all response
  /// interceptors on a cache hit, even the ones added before this one.
  DioCacheInterceptor({
    required CacheOptions options,
    bool callResponseInterceptorsOnCacheHit = true,
  }) : assert(options.store != null),
       _options = options,
       _store = options.store!,
       _callResponseInterceptorsOnCacheHit = callResponseInterceptorsOnCacheHit;

  @override
  void onRequest(
    RequestOptions options,
    RequestInterceptorHandler handler,
  ) async {
    // Add time when the request has been sent
    // for further expiry calculation.
    options.extra[extraRequestSentDateKey] = DateTime.now();

    try {
      final cacheOptions = _getCacheOptions(options);

      // Early ends if not cacheable or policy does not require cache lookup.
      final policy = cacheOptions.policy;
      final key =
          policy == CachePolicy.request || policy == CachePolicy.forceCache
          ? _getCacheKey(cacheOptions, options)
          : null;
      if (key == null) {
        handler.next(options);
        return;
      }

      final cached = await _loadCacheResponse(key, cacheOptions);
      final strategy = await CacheStrategyFactory(
        request: DioBaseRequest(options),
        cacheResponse: cached?.response,
        cacheOptions: cacheOptions,
      ).compute();

      if (strategy.cacheResponse != null) {
        // Cache hit

        // Finish reading content from cached response
        final read = await _readContent(cached!, cacheOptions);
        if (read == null) {
          // The store deleted the content: use the network.
          handler.next(options);
          return;
        }
        var cacheResponse = read.response;

        // Update cached response if needed; a failed write keeps the hit.
        try {
          cacheResponse = await touchMaxStale(
            cacheResponse,
            cacheOptions,
            _getCacheStore(cacheOptions),
            streamed: read.streamed,
          );
        } catch (_) {}

        handler.resolve(
          cacheResponse.toResponse(options, fromNetwork: false),
          _callResponseInterceptorsOnCacheHit,
        );
      } else {
        // Forward with any conditional headers.
        handler.next((strategy.request as DioBaseRequest).request);
      }
    } catch (_) {
      // Cache is best-effort: a store failure falls back to the network.
      handler.next(options);
    }
  }

  @override
  void onResponse(Response response, ResponseInterceptorHandler handler) async {
    try {
      final cacheOptions = _getCacheOptions(response.requestOptions);

      final key = _getCacheKey(
        cacheOptions,
        response.requestOptions,
        response: response,
      );
      if (key == null) {
        handler.next(response);
        return;
      }

      if (cacheOptions.policy == CachePolicy.noCache) {
        // Delete previous potential cached response
        await _getCacheStore(cacheOptions).delete(key);
      }

      // Is status 304 being set as valid status?
      StreamingEntry? refreshed;
      if (response.statusCode == 304) {
        // Update cache response with response header values
        final request = response.requestOptions;
        final cached = await _loadCacheResponse(key, cacheOptions);
        final read = cached == null
            ? null
            : await _readContent(cached, cacheOptions);
        if (read != null) {
          refreshed = read.streamed;
          response = read.response.toResponse(request)
            ..updateCacheHeaders(response);
        } else {
          // No cached entry to update (evicted or never stored) — a 304 with
          // no body cannot be turned into a usable entry; pass it through.
          handler.next(response);
          return;
        }
      }

      await _saveResponse(
        response,
        cacheOptions,
        key,
        statusCode: response.statusCode,
        refreshed: refreshed,
      );

      handler.next(response);
    } catch (_) {
      // Cache is best-effort: a store failure must not fail a good response.
      handler.next(response);
    }
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) async {
    try {
      final cacheOptions = _getCacheOptions(err.requestOptions);

      final statusCode = err.response?.statusCode;
      final key = isCacheCheckAllowed(statusCode, cacheOptions)
          ? _getCacheKey(cacheOptions, err.requestOptions, error: err)
          : null;
      if (key == null) {
        handler.next(err);
        return;
      }

      final cached = await _loadCacheResponse(key, cacheOptions);

      // Do not use an entry after maxStale, except after a 304.
      if (cached != null &&
          (statusCode == 304 || !cached.response.isStaled())) {
        final read = await _readContent(cached, cacheOptions);

        if (read != null) {
          final response = read.response.toResponse(err.requestOptions);

          // Only a 304 may refresh the cached headers (RFC 7232 4.1).
          if (statusCode == 304) {
            response.updateCacheHeaders(err.response!);
            try {
              await _saveResponse(
                response,
                cacheOptions,
                key,
                statusCode: 304,
                refreshed: read.streamed,
              );
            } catch (_) {}
          }

          handler.resolve(response);
          return;
        }
      }

      handler.next(err);
    } catch (_) {
      handler.next(err);
    }
  }
}
