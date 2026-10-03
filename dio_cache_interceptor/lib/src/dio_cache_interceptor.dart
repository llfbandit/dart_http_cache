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

  DioCacheInterceptor({required CacheOptions options})
    : assert(options.store != null),
      _options = options,
      _store = options.store!;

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

      if (_shouldSkip(options, options: cacheOptions)) {
        handler.next(options);
        return;
      }

      // Early ends if policy does not require cache lookup.
      final policy = cacheOptions.policy;
      if (policy != CachePolicy.request && policy != CachePolicy.forceCache) {
        handler.next(options);
        return;
      }

      final strategy = await CacheStrategyFactory(
        request: DioBaseRequest(options),
        cacheResponse: await _loadCacheResponse(
          options,
          readHeaders: true,
          readBody: false,
        ),
        cacheOptions: cacheOptions,
      ).compute();

      if (strategy.cacheResponse case final hit?) {
        // Cache hit

        // Finish reading content from cached response
        var cacheResponse = await hit.readContent(
          cacheOptions,
          readHeaders: false,
          readBody: true,
        );

        // Update cached response if needed; a failed write keeps the hit.
        try {
          cacheResponse = await _updateCacheResponse(
            cacheResponse,
            cacheOptions,
          );
        } catch (_) {}

        handler.resolve(
          cacheResponse.toResponse(options, fromNetwork: false),
          true,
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

      if (_shouldSkip(
        response.requestOptions,
        response: response,
        options: cacheOptions,
      )) {
        handler.next(response);
        return;
      }

      if (cacheOptions.policy == CachePolicy.noCache) {
        // Delete previous potential cached response
        await _getCacheStore(
          cacheOptions,
        ).delete(_getCacheKey(cacheOptions, response.requestOptions));
      }

      // Is status 304 being set as valid status?
      if (response.statusCode == 304) {
        // Update cache response with response header values
        final cacheResponse = await _loadResponse(response.requestOptions);
        if (cacheResponse != null) {
          response = cacheResponse..updateCacheHeaders(response);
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
        statusCode: response.statusCode,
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

      if (_shouldSkip(err.requestOptions, options: cacheOptions, error: err)) {
        handler.next(err);
        return;
      }

      final statusCode = err.response?.statusCode;
      if (isCacheCheckAllowed(statusCode, cacheOptions)) {
        // Retrieve response from cache
        final cacheResponse = await _loadCacheResponse(
          err.requestOptions,
          readHeaders: true,
          readBody: true,
        );

        if (cacheResponse != null) {
          final response = cacheResponse.toResponse(err.requestOptions);

          // Only a 304 may refresh the cached headers (RFC 7232 4.1).
          // It also revalidates the entry, so maxStale doesn't apply.
          if (statusCode == 304) {
            response.updateCacheHeaders(err.response!);
            try {
              await _saveResponse(response, cacheOptions, statusCode: 304);
            } catch (_) {}
            handler.resolve(response);
            return;
          }

          // Entries past maxStale are dead, even as a fallback.
          if (!cacheResponse.isStaled()) {
            handler.resolve(response);
            return;
          }
        }
      }

      handler.next(err);
    } catch (_) {
      handler.next(err);
    }
  }
}
