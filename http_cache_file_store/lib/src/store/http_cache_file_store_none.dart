import 'package:http_cache_core/http_cache_core.dart';

class FileCacheStore extends CacheStore implements StreamingCacheStore {
  FileCacheStore(
    String directory, {
    Duration? cleanInterval = const Duration(days: 1),
  });

  @override
  Future<StreamingEntry?> getHeaders(String key) => Future.value();

  @override
  Future<Stream<List<int>>?> readContent(StreamingEntry entry) =>
      Future.value();

  @override
  Future<bool> setHeaders(StreamingEntry entry, CacheResponse response) =>
      Future.value(false);

  @override
  Future<CacheContentSink> openWrite(CacheResponse response) =>
      Future.value(_NoopSink());

  @override
  Future<void> clean({
    CachePriority priorityOrBelow = CachePriority.high,
    bool staleOnly = false,
  }) {
    return Future.value();
  }

  @override
  Future<void> close() {
    return Future.value();
  }

  @override
  Future<void> delete(String key, {bool staleOnly = false}) {
    return Future.value();
  }

  @override
  Future<bool> exists(String key) {
    return Future.value(false);
  }

  @override
  Future<CacheResponse?> get(String key) {
    return Future.value();
  }

  @override
  Future<void> set(CacheResponse response) {
    return Future.value();
  }

  @override
  Future<void> deleteFromPath(
    RegExp pathPattern, {
    Map<String, String?>? queryParams,
  }) {
    return Future.value();
  }

  @override
  Future<List<CacheResponse>> getFromPath(
    RegExp pathPattern, {
    Map<String, String?>? queryParams,
  }) {
    return Future.value([]);
  }
}

class _NoopSink implements CacheContentSink {
  @override
  Future<void> add(List<int> chunk) => Future.value();

  @override
  Future<void> commit() => Future.value();

  @override
  Future<void> abort() => Future.value();
}
