import 'package:http_cache_core/http_cache_core.dart';
import 'package:http_cache_isar_store/src/store/cache_collection.dart';
import 'package:isar_community/isar.dart';

/// A store saving responses using hive.
///
class IsarCacheStore extends CacheStore {
  /// Cache name
  final String name;

  /// Isar directory
  final String directory;

  /// Isar instance
  Isar? _isar;

  /// Initialize cache store by giving Isar a home directory.
  /// [directory] can be null only on web platform or if you already use Hive
  /// in your app.
  IsarCacheStore(this.directory, {this.name = 'dio_cache'}) {
    clean(staleOnly: true);
  }

  @override
  Future<void> clean({
    CachePriority priorityOrBelow = CachePriority.high,
    bool staleOnly = false,
  }) async {
    final isar = await _openIsar();

    var query = isar.caches.filter().priorityLessThan(
      priorityOrBelow.index,
      include: true,
    );

    if (staleOnly) {
      // Null sorts lowest in Isar, so lessThan alone would match it.
      query = query.and().maxStaleIsNotNull().and().maxStaleLessThan(
        DateTime.now().toUtc(),
      );
    }

    await isar.writeTxn(() => query.deleteAll());
  }

  @override
  Future<void> close() {
    final checkedIsar = _isar;
    if (checkedIsar != null && checkedIsar.isOpen) {
      _isar = null;
      return checkedIsar.close();
    }

    return Future.value();
  }

  @override
  Future<void> delete(String key, {bool staleOnly = false}) async {
    final isar = await _openIsar();
    var query = isar.caches.filter().cacheKeyEqualTo(key);
    final result = await query.findFirst();
    if (result == null) return Future.value();

    if (staleOnly) {
      query = query.and().maxStaleIsNotNull().and().maxStaleLessThan(
        DateTime.now().toUtc(),
      );
    }

    await isar.writeTxn(() => query.deleteFirst());
  }

  @override
  Future<void> deleteFromPath(
    RegExp pathPattern, {
    Map<String, String?>? queryParams,
  }) async {
    final isar = await _openIsar();

    await isar.writeTxn(() async {
      final matches = await _getFromPath(
        isar,
        pathPattern,
        queryParams: queryParams,
      );
      await isar.caches.deleteAll([for (final r in matches) r.id]);
    });
  }

  @override
  Future<bool> exists(String key) async {
    final isar = await _openIsar();
    final result = await isar.caches.filter().cacheKeyEqualTo(key).count();

    return result != 0;
  }

  @override
  Future<CacheResponse?> get(String key) async {
    final isar = await _openIsar();
    final result = await isar.caches.filter().cacheKeyEqualTo(key).findFirst();
    if (result == null) return null;

    return _mapDataToResponse(result);
  }

  @override
  Future<List<CacheResponse>> getFromPath(
    RegExp pathPattern, {
    Map<String, String?>? queryParams,
  }) async {
    final isar = await _openIsar();

    // Read transaction: concurrent writes can't shift offsets between pages.
    final matches = await isar.txn(
      () => _getFromPath(isar, pathPattern, queryParams: queryParams),
    );
    return matches.map(_mapDataToResponse).toList();
  }

  @override
  Future<void> set(CacheResponse response) async {
    final isar = await _openIsar();

    await isar.writeTxn(
      () async => isar.caches.putByCacheKey(
        Cache()
          ..cacheControl = response.cacheControl.toHeader()
          ..content = response.content
          ..date = response.date
          ..eTag = response.eTag
          ..expires = response.expires
          ..headers = response.headers
          ..cacheKey = response.key
          ..lastModified = response.lastModified
          ..maxStale = response.maxStale
          ..priority = response.priority.index
          ..requestDate = response.requestDate
          ..responseDate = response.responseDate
          ..url = response.url
          ..statusCode = response.statusCode,
      ),
    );
  }

  Future<List<Cache>> _getFromPath(
    Isar isar,
    RegExp pathPattern, {
    Map<String, String?>? queryParams,
  }) async {
    final matches = <Cache>[];
    const limit = 10;
    var offset = 0;
    List<Cache> results;

    do {
      results = await isar.caches.where().offset(offset).limit(limit).findAll();

      matches.addAll(
        results.where(
          (r) => pathExists(r.url, pathPattern, queryParams: queryParams),
        ),
      );

      offset += limit;
    } while (results.isNotEmpty);

    return matches;
  }

  Future<Isar> _openIsar() async {
    if (_isar == null) {
      _isar = await Isar.open([CacheSchema], directory: directory, name: name);

      await clean(staleOnly: true);
    }

    return _isar!;
  }

  CacheResponse _mapDataToResponse(Cache data) {
    return CacheResponse(
      cacheControl: CacheControl.fromString(data.cacheControl),
      content: data.content,
      date: data.date,
      eTag: data.eTag,
      expires: data.expires,
      headers: data.headers,
      key: data.cacheKey,
      lastModified: data.lastModified,
      maxStale: data.maxStale,
      priority: CachePriority.values[data.priority],
      requestDate:
          data.requestDate ??
          data.responseDate.subtract(const Duration(milliseconds: 150)),
      responseDate: data.responseDate,
      url: data.url,
      statusCode: data.statusCode ?? 200,
    );
  }
}
