import 'package:http_cache_core/http_cache_core.dart';
import 'package:http_cache_store_tester/common_store_testing.dart';
import 'package:test/test.dart';

/// Minimal [StreamingCacheStore] checking the contract suite is satisfiable:
/// each stored content gets a new version.
class _ReferenceStore extends MemCacheStore implements StreamingCacheStore {
  final _versions = <String, Object>{};

  @override
  Future<void> set(CacheResponse response) async {
    _versions[response.key] = Object();
    await super.set(response);
  }

  @override
  Future<void> delete(String key, {bool staleOnly = false}) async {
    await super.delete(key, staleOnly: staleOnly);
    if (!await exists(key)) _versions.remove(key);
  }

  @override
  Future<void> clean({
    CachePriority priorityOrBelow = CachePriority.high,
    bool staleOnly = false,
  }) async {
    await super.clean(priorityOrBelow: priorityOrBelow, staleOnly: staleOnly);
    _versions.clear();
  }

  @override
  Future<StreamingEntry?> getHeaders(String key) async {
    final entry = await get(key);
    if (entry == null) return null;
    final headers = CacheResponse(
      cacheControl: entry.cacheControl,
      content: null,
      date: entry.date,
      eTag: entry.eTag,
      expires: entry.expires,
      headers: entry.headers,
      key: entry.key,
      lastModified: entry.lastModified,
      maxStale: entry.maxStale,
      priority: entry.priority,
      requestDate: entry.requestDate,
      responseDate: entry.responseDate,
      url: entry.url,
      statusCode: entry.statusCode,
    );
    return StreamingEntry(headers, _versions[key] as Object);
  }

  @override
  Future<Stream<List<int>>?> readContent(StreamingEntry entry) async {
    final key = entry.response.key;
    final stored = await get(key);
    if (stored == null || _versions[key] != entry.version) return null;
    final content = stored.content ?? const <int>[];
    // Two chunks, the second one after a pause.
    final half = content.length ~/ 2;
    return Stream.fromIterable([
      content.sublist(0, half),
      content.sublist(half),
    ]);
  }

  @override
  Future<bool> setHeaders(StreamingEntry entry, CacheResponse response) async {
    final key = entry.response.key;
    final stored = await get(key);
    if (stored == null || _versions[key] != entry.version) return false;
    await super.set(response.copyWith(content: stored.content));
    return true;
  }

  @override
  Future<CacheContentSink> openWrite(CacheResponse response) async =>
      _Sink(this, response);
}

class _Sink implements CacheContentSink {
  final _ReferenceStore store;
  final CacheResponse response;
  final bytes = <int>[];
  var closed = false;

  _Sink(this.store, this.response);

  @override
  Future<void> add(List<int> chunk) async {
    if (closed) throw StateError('closed');
    bytes.addAll(chunk);
  }

  @override
  Future<void> commit() async {
    closed = true;
    await store.set(response.copyWith(content: bytes));
  }

  @override
  Future<void> abort() async => closed = true;
}

void main() {
  late _ReferenceStore store;

  setUp(() => store = _ReferenceStore());

  streamingStoreTests(() => store);
}
