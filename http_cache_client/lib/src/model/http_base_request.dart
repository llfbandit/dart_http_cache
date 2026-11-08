import 'dart:collection';

import 'package:http/http.dart' as http;
import 'package:http_cache_core/http_cache_core.dart';

/// http.BaseRequest adapter for http_cache_core.
///
/// Header changes made by the cache strategy go to a copy, [inner] is never
/// modified.
class HttpBaseRequest extends BaseRequest {
  /// http request implementation
  final http.BaseRequest inner;

  @override
  final Map<String, String> headers;

  HttpBaseRequest(this.inner) : headers = copyHeaders(inner.headers);

  @override
  void setHeader(String header, String? value) {
    if (value == null) {
      headers.remove(header);
    } else {
      headers[header] = value;
    }
  }

  /// Whether the strategy changed the headers of [inner].
  bool get hasHeaderChanges {
    final original = inner.headers;
    if (original.length != headers.length) return true;
    for (final MapEntry(:key, :value) in headers.entries) {
      if (original[key] != value) return true;
    }
    return false;
  }
}

/// Case-insensitive copy of [source], like http.BaseRequest.headers.
Map<String, String> copyHeaders(Map<String, String> source) {
  return LinkedHashMap<String, String>(
    equals: (a, b) => a.toLowerCase() == b.toLowerCase(),
    hashCode: (key) => key.toLowerCase().hashCode,
  )..addAll(source);
}
