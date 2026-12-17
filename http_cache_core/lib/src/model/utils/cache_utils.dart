import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../../store/cache_store.dart';
import '../../store/streaming_cache_store.dart';
import '../cache/cache_options.dart';
import '../cache/cache_response.dart';
import 'contants.dart';

/// Checks if we can try to resolve cached response
/// against given [statusCode] and [cacheOptions].
bool isCacheCheckAllowed(int? statusCode, CacheOptions cacheOptions) {
  // Determine if we can return cached response
  if (statusCode == 304) {
    return true;
  } else if (statusCode == null && cacheOptions.hitCacheOnNetworkFailure) {
    // Offline or any other connection error
    return true;
  } else if (cacheOptions.hitCacheOnErrorCodes.contains(statusCode)) {
    // Status code is allowed to try cache look up.
    return true;
  }

  return false;
}

/// Extends the [entry] lifetime by [CacheOptions.maxStale].
///
/// Writes to [store] only when needed.
/// With [streamed], writes the headers only.
Future<CacheResponse> touchMaxStale(
  CacheResponse entry,
  CacheOptions options,
  CacheStore store, {
  StreamingEntry? streamed,
}) async {
  final maxStale = options.maxStale;
  if (maxStale == null) return entry;

  final now = DateTime.now().toUtc();
  final newMaxStale = now.add(maxStale);
  final halfWindow = Duration(microseconds: maxStale.inMicroseconds ~/ 2);
  final existing = entry.maxStale;
  final needsWrite =
      existing == null ||
      existing.isBefore(now.add(halfWindow)) ||
      newMaxStale.isBefore(existing);

  entry = entry.copyWith(maxStale: newMaxStale);

  if (needsWrite) {
    if (streamed != null) {
      await (store as StreamingCacheStore).setHeaders(streamed, entry);
    } else {
      await store.set(await entry.writeContent(options));
    }
  }

  return entry;
}

/// Cache key of a request, or null when it can't be cached.
///
/// GET, QUERY and POST with [CacheOptions.allowPostMethod] are cached.
/// A QUERY (RFC 10008) key hashes [content] ?? [body]: without it, no cache.
/// The keyBuilder gets no QUERY body.
String? requestCacheKey(
  CacheOptions options, {
  required String method,
  required Uri url,
  required Map<String, String> Function() headers,
  required Object? Function() body,
  Object? Function()? content,
}) {
  final rqMethod = method.toUpperCase();
  final isQuery = rqMethod == 'QUERY';
  if (rqMethod != 'GET' &&
      !isQuery &&
      !(rqMethod == 'POST' && options.allowPostMethod)) {
    return null;
  }
  try {
    // The QUERY body is hashed below, not given to the keyBuilder.
    Object? data, hashed;
    if (isQuery) {
      hashed = (content ?? body)();
      if (hashed == null) return null;
    } else {
      data = body();
    }

    // Ignore validators so the key stays stable across revalidations.
    final keyHeaders = headers()
      ..removeWhere(
        (key, _) => conditionalRequestHeaders.contains(key.toLowerCase()),
      );

    final key = options.keyBuilder(url: url, headers: keyHeaders, body: data);
    return hashed == null ? key : _queryKey(key, hashed);
  } on FormatException {
    // Body not decodable with its encoding.
    return null;
  } on JsonUnsupportedObjectError {
    // Body not encodable, like a stream or form data.
    return null;
  }
}

/// [key] mixed with the QUERY [body].
String _queryKey(String key, Object body) {
  late Digest digest;
  final sink = sha256.startChunkedConversion(
    ChunkedConversionSink.withCallback((d) => digest = d.single),
  );
  // The kind keeps a JSON value apart from a String of the same bytes.
  final raw = body is Uint8List || body is String;
  sink.add(utf8.encode('$key\n${raw ? 'raw' : 'json'}\n'));

  // Hashes the body without copy. Like dio, only Uint8List is raw bytes.
  switch (body) {
    case Uint8List():
      sink
        ..add(body)
        ..close();
    case String():
      utf8.encoder.startChunkedConversion(sink)
        ..add(body)
        ..close();
    default:
      JsonUtf8Encoder().startChunkedConversion(sink)
        ..add(body)
        ..close();
  }

  return digest.toString();
}
