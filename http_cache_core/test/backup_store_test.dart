import 'package:http_cache_core/http_cache_core.dart';
import 'package:http_cache_store_tester/common_store_testing.dart';
import 'package:test/test.dart';

CacheResponse _makeResponse(String key, String url, {DateTime? responseDate}) {
  return CacheResponse(
    cacheControl: CacheControl(),
    content: null,
    date: null,
    eTag: null,
    expires: null,
    headers: null,
    key: key,
    lastModified: null,
    maxStale: null,
    priority: CachePriority.normal,
    requestDate: DateTime.now(),
    responseDate: responseDate ?? DateTime.now(),
    url: url,
    statusCode: 200,
  );
}

void main() {
  late BackupCacheStore store;

  setUp(() async {
    store = BackupCacheStore(
      primary: MemCacheStore(),
      secondary: MemCacheStore(),
    );
    await store.clean();
  });

  tearDown(() async => await store.close());

  commonStoreTests(() => store, persistent: false);

  test('delete reaches secondary when primary fails', () async {
    final secondary = MemCacheStore();
    await secondary.set(_makeResponse('key1', 'https://example.com'));
    final testStore = BackupCacheStore(
      primary: _FailingStore(),
      secondary: secondary,
    );

    await expectLater(testStore.delete('key1'), throwsStateError);
    await expectLater(
      testStore.deleteFromPath(RegExp('example')),
      throwsStateError,
    );
    expect(await secondary.exists('key1'), isFalse);
  });

  test(
    'getFromPath deduplicates by key when primary and secondary both match',
    () async {
      final primary = MemCacheStore();
      final secondary = MemCacheStore();
      final url = 'https://example.com/resource';
      final primaryResponse = _makeResponse(
        'key1',
        url,
        responseDate: DateTime.now(),
      );
      final secondaryResponse = _makeResponse(
        'key1',
        url,
        responseDate: DateTime.now().subtract(const Duration(hours: 1)),
      );

      await primary.set(primaryResponse);
      await secondary.set(secondaryResponse);

      final testStore = BackupCacheStore(
        primary: primary,
        secondary: secondary,
      );
      final results = await testStore.getFromPath(RegExp(r'example\.com'));

      expect(results, hasLength(1));
      expect(results.first.responseDate, equals(primaryResponse.responseDate));
    },
  );
}

class _FailingStore extends MemCacheStore {
  @override
  Future<void> clean({
    CachePriority priorityOrBelow = CachePriority.high,
    bool staleOnly = false,
  }) async {}

  @override
  Future<void> delete(String key, {bool staleOnly = false}) =>
      throw StateError('fail');

  @override
  Future<void> deleteFromPath(
    RegExp pathPattern, {
    Map<String, String?>? queryParams,
  }) => throw StateError('fail');
}
