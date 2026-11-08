import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http_cache_core/http_cache_core.dart';

import '../cache/http_cache.dart';
import '../extension/cache_response_extension.dart';

/// Resolves cache options for a request sent through [CacheClient.send].
typedef CacheOptionsResolver = CacheOptions? Function(http.BaseRequest request);

/// [http.Client] caching responses with [HttpCache].
///
/// Responses are streamed: bodies that won't be stored pass through untouched
/// (e.g. server-sent events), storable ones are copied while being read.
class CacheClient extends http.BaseClient {
  final http.Client _inner;
  final HttpCache _cache;
  final CacheOptionsResolver? _optionsFor;

  /// [optionsFor] gives per-request options to any request, including the
  /// ones sent through [send]. Returning null uses [options].
  ///
  /// [maxBodySize]: see [HttpCache.maxBodySize].
  CacheClient(
    this._inner, {
    required CacheOptions options,
    CacheOptionsResolver? optionsFor,
    int? maxBodySize,
  }) : _cache = HttpCache(options, maxBodySize: maxBodySize),
       _optionsFor = optionsFor;

  /// Closes the wrapped client.
  @override
  void close() => _inner.close();

  @override
  Future<http.Response> get(
    Uri url, {
    Map<String, String>? headers,
    CacheOptions? options,
  }) => _sendUnstreamed(_request('GET', url, headers), options);

  @override
  Future<http.Response> post(
    Uri url, {
    Map<String, String>? headers,
    Object? body,
    Encoding? encoding,
    CacheOptions? options,
  }) =>
      _sendUnstreamed(_request('POST', url, headers, body, encoding), options);

  @override
  Future<String> read(
    Uri url, {
    Map<String, String>? headers,
    CacheOptions? options,
  }) async {
    final response = await get(url, headers: headers, options: options);
    _checkResponseSuccess(url, response);
    return response.body;
  }

  @override
  Future<Uint8List> readBytes(
    Uri url, {
    Map<String, String>? headers,
    CacheOptions? options,
  }) async {
    final response = await get(url, headers: headers, options: options);
    _checkResponseSuccess(url, response);
    return response.bodyBytes;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _send(request, null, (response) async => response, buffered: false);

  /// Sends [request] and gives the response to [read]. Errors thrown by
  /// [read] (e.g. while reading the body) may fall back to cache too.
  ///
  /// [buffered]: [read] reads the whole body, the cache then shares it
  /// instead of copying it.
  Future<T> _send<T>(
    http.BaseRequest request,
    CacheOptions? options,
    Future<T> Function(http.StreamedResponse response) read, {
    required bool buffered,
  }) async {
    final lookup = await _cache.lookup(
      request,
      options: options ?? _optionsFor?.call(request),
    );
    if (lookup.response case final cached?) {
      if (!buffered) return read(cached);
      // A hit body lost or broken since lookup: get it from the network.
      try {
        return await read(cached);
      } catch (_) {}
    }

    try {
      Future<http.StreamedResponse> handle(CacheLookup lookup) async {
        final response = await _inner.send(lookup.request);
        return buffered
            ? onResponseBuffered(_cache, lookup, response)
            : _cache.onResponse(lookup, response);
      }

      var result = await handle(lookup);
      // A 304 to our validators without content left to serve: resend as is.
      if (_cache.refetch(lookup, result) case final retry?) {
        await result.stream.drain<void>();
        result = await handle(retry);
      }
      return await read(result);
    } catch (e, st) {
      // Any transport error may fall back to cache when allowed.
      final cached = await _cache.onError(lookup, e);
      if (cached != null) return read(cached);
      Error.throwWithStackTrace(e, st);
    }
  }

  Future<http.Response> _sendUnstreamed(
    http.Request request,
    CacheOptions? options,
  ) => _send(request, options, toResponse, buffered: true);

  http.Request _request(
    String method,
    Uri url,
    Map<String, String>? headers, [
    Object? body,
    Encoding? encoding,
  ]) {
    final request = http.Request(method, url);

    if (headers != null) request.headers.addAll(headers);
    if (encoding != null) request.encoding = encoding;
    if (body != null) {
      if (body is String) {
        request.body = body;
      } else if (body is List) {
        request.bodyBytes = body.cast<int>();
      } else if (body is Map) {
        request.bodyFields = body.cast<String, String>();
      } else {
        throw ArgumentError('Invalid request body "$body".');
      }
    }

    return request;
  }

  /// Throws an error if [response] is not successful.
  void _checkResponseSuccess(Uri url, http.Response response) {
    if (response.statusCode < 400) return;
    var message = 'Request to $url failed with status ${response.statusCode}';
    if (response.reasonPhrase != null) {
      message = '$message: ${response.reasonPhrase}';
    }
    throw http.ClientException('$message.', url);
  }
}
