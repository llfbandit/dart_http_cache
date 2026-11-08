import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http_cache_core/http_cache_core.dart';

import '../model/http_base_request.dart';

extension ResponseExtension on http.BaseResponse {
  /// Builds a plain (not yet ciphered) cache entry from this response
  /// metadata and the given [content].
  CacheResponse toCacheResponse({
    required String key,
    required CacheOptions options,
    required DateTime requestDate,
    required Uri url,
    required List<int> content,
  }) {
    final respDate = getDateHeaderValue(headers[dateHeader]);

    return CacheResponse(
      cacheControl: CacheControl.fromHeader(
        headersSplitValues[cacheControlHeader],
      ),
      content: content,
      date: respDate,
      eTag: headers[etagHeader],
      expires: getExpiresHeaderValue(headers[expiresHeader]),
      headers: utf8.encode(jsonEncode(headers)),
      key: key,
      lastModified: headers[lastModifiedHeader],
      maxStale: (options.maxStale != null)
          ? DateTime.now().toUtc().add(options.maxStale!)
          : null,
      priority: options.priority,
      requestDate: requestDate,
      // Local receive time (RFC 7234 §4.2.3), not the server's Date.
      responseDate: DateTime.now().toUtc(),
      url: url.toString(),
      statusCode: statusCode,
    );
  }
}

/// Returns [cached] headers updated with the values of a 304 [response].
Map<String, String> mergeRevalidationHeaders(
  Map<String, String> cached,
  http.BaseResponse response,
) {
  final result = copyHeaders(cached);
  for (final header in revalidationHeaders) {
    final value = response.headers[header];
    if (value != null) result[header] = value;
  }
  return result;
}
