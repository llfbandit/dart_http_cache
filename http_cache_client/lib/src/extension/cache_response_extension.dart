import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http_cache_core/http_cache_core.dart';

extension CacheResponseExtension on CacheResponse {
  /// [body] streams the content instead of [content].
  http.StreamedResponse toStreamedResponse(
    http.BaseRequest request, {
    Map<String, String>? headers,
    Stream<List<int>>? body,
  }) {
    if (body != null) {
      return http.StreamedResponse(
        body,
        statusCode,
        headers: headers ?? getHeaders(),
        request: request,
      );
    }

    final bytes = content ?? const <int>[];

    return BytesStreamedResponse(
      bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
      statusCode,
      headers: headers ?? getHeaders(),
      request: request,
    );
  }
}

/// Streamed response whose body is already in memory.
///
/// [toResponse] reads it without copying.
class BytesStreamedResponse extends http.StreamedResponse {
  final Uint8List bytes;

  BytesStreamedResponse(
    this.bytes,
    int statusCode, {
    super.request,
    super.headers,
    super.isRedirect,
    super.persistentConnection,
    super.reasonPhrase,
  }) : super(Stream.value(bytes), statusCode, contentLength: bytes.length);
}

/// Reads [response] into an [http.Response], sharing the bytes of a
/// [BytesStreamedResponse] instead of copying them.
Future<http.Response> toResponse(http.StreamedResponse response) async {
  if (response is! BytesStreamedResponse) {
    return http.Response.fromStream(response);
  }

  return http.Response.bytes(
    response.bytes,
    response.statusCode,
    request: response.request,
    headers: response.headers,
    isRedirect: response.isRedirect,
    persistentConnection: response.persistentConnection,
    reasonPhrase: response.reasonPhrase,
  );
}
