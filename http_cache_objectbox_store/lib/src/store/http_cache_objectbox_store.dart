import 'dart:typed_data';

import 'package:http_cache_core/http_cache_core.dart';
// ignore: unnecessary_import
import 'package:objectbox/objectbox.dart'; // Needed by objectbox_generator to resolve @Entity.
import 'package:http_cache_objectbox_store/src/store/objectbox.g.dart';

/// A store saving responses using ObjectBox.
///
class ObjectBoxCacheStore extends CacheStore {
  /// ObjectBox store file path
  final String storePath;

  /// ObjectBox store
  Store? _store;

  /// ObjectBox box instance for [CacheResponseBox]
  Box<CacheResponseBox>? _box;

  /// ObjectBox box instance for [CacheControlBox]
  Box<CacheControlBox>? _controlBox;

  ObjectBoxCacheStore({required this.storePath}) {
    clean(staleOnly: true);
  }

  Store _openStore() {
    if (_store == null) {
      _store = Store(getObjectBoxModel(), directory: '$storePath/cache-api');
      _box = _store!.box<CacheResponseBox>();
      _controlBox = _store!.box<CacheControlBox>();
    }
    return _store!;
  }

  @override
  Future<void> clean({
    CachePriority priorityOrBelow = CachePriority.high,
    bool staleOnly = false,
  }) async {
    _openStore().runInTransaction(TxMode.write, () {
      var condition = CacheResponseBox_.priority.lessOrEqual(
        priorityOrBelow.index,
      );
      if (staleOnly) {
        // Same as CacheResponse.isStaled(), evaluated in DB.
        condition = condition
            .and(CacheResponseBox_.maxStale.notNull())
            .and(CacheResponseBox_.maxStale.lessThanDate(DateTime.now()));
      }

      final query = _box!.query(condition).build();
      _remove(query.find());
      query.close();

      _removeOrphanControls();
    });
  }

  @override
  Future<void> close() async {
    _store?.close();
    _store = null;
    _box = null;
    _controlBox = null;
  }

  @override
  Future<void> delete(String key, {bool staleOnly = false}) async {
    _openStore().runInTransaction(
      TxMode.write,
      () => _deleteKey(key, staleOnly: staleOnly),
    );
  }

  @override
  Future<void> deleteFromPath(
    RegExp pathPattern, {
    Map<String, String?>? queryParams,
  }) async {
    _openStore().runInTransaction(TxMode.write, () {
      _remove(_getFromPath(pathPattern, queryParams: queryParams));
    });
  }

  @override
  Future<bool> exists(String key) async {
    _openStore();

    final query = _box!.query(CacheResponseBox_.key.equals(key)).build();
    final result = query.count() > 0;
    query.close();

    return result;
  }

  @override
  Future<CacheResponse?> get(String key) async {
    _openStore();

    final query = _box!.query(CacheResponseBox_.key.equals(key)).build();
    final resp = query.findFirst();
    query.close();

    return resp?.toObject();
  }

  @override
  Future<List<CacheResponse>> getFromPath(
    RegExp pathPattern, {
    Map<String, String?>? queryParams,
  }) async {
    _openStore();

    return _getFromPath(
      pathPattern,
      queryParams: queryParams,
    ).map((r) => r.toObject()).toList();
  }

  @override
  Future<void> set(CacheResponse response) async {
    // Synchronous transaction: no interleaving between delete and put.
    _openStore().runInTransaction(TxMode.write, () {
      _deleteKey(response.key);
      _box!.put(CacheResponseBox.fromObject(response));
    });
  }

  void _deleteKey(String key, {bool staleOnly = false}) {
    final query = _box!.query(CacheResponseBox_.key.equals(key)).build();
    final responses = query.find();
    query.close();

    _remove(
      staleOnly
          ? responses.where((r) => r.toObject().isStaled()).toList()
          : responses,
    );
  }

  /// Removes responses along with their [CacheControlBox] (not cascaded).
  void _remove(List<CacheResponseBox> responses) {
    if (responses.isEmpty) return;

    _box!.removeMany([for (final r in responses) r.id!]);
    _controlBox!.removeMany([
      for (final r in responses)
        if (r.cacheControl.targetId != 0) r.cacheControl.targetId,
    ]);
  }

  /// Removes [CacheControlBox] entries left by previous versions.
  void _removeOrphanControls() {
    // Each response owns exactly one control, so equal counts mean no orphans.
    if (_controlBox!.count() <= _box!.count()) return;

    final controlQuery = _controlBox!.query().build();
    final controlIds = controlQuery.findIds();
    controlQuery.close();

    final orphanIds = <int>[];
    for (final id in controlIds) {
      final query = _box!
          .query(CacheResponseBox_.cacheControl.equals(id))
          .build();
      if (query.count() == 0) orphanIds.add(id);
      query.close();
    }

    _controlBox!.removeMany(orphanIds);
  }

  List<CacheResponseBox> _getFromPath(
    RegExp pathPattern, {
    Map<String, String?>? queryParams,
  }) {
    final matches = <CacheResponseBox>[];
    const limit = 10;
    var offset = 0;
    List<CacheResponseBox> results;

    do {
      final query = _box!.query().build()
        ..limit = limit
        ..offset = offset;

      results = query.find();
      query.close();

      matches.addAll(
        results.where(
          (r) => pathExists(r.url, pathPattern, queryParams: queryParams),
        ),
      );

      offset += limit;
    } while (results.isNotEmpty);

    return matches;
  }
}

@Entity()
class CacheResponseBox {
  CacheResponseBox({
    required this.key,
    this.content,
    this.date,
    this.eTag,
    this.expires,
    this.headers,
    this.lastModified,
    this.maxStale,
    required this.requestDate,
    required this.priority,
    required this.responseDate,
    required this.url,
    this.statusCode,
  });

  @Id()
  int? id;
  String key;

  @Property(type: PropertyType.byteVector)
  Uint8List? content;

  @Property(type: PropertyType.date)
  DateTime? date;

  String? eTag;

  @Property(type: PropertyType.date)
  DateTime? expires;

  @Property(type: PropertyType.byteVector)
  Uint8List? headers;

  String? lastModified;

  @Property(type: PropertyType.date)
  DateTime? maxStale;

  @Property(type: PropertyType.date)
  DateTime responseDate;

  @Property(type: PropertyType.date)
  DateTime requestDate;

  String url;

  int priority;

  int? statusCode;

  final cacheControl = ToOne<CacheControlBox>();

  CachePriority get cachePriority {
    switch (priority) {
      case 0:
        return CachePriority.low;
      case 1:
        return CachePriority.normal;
      case 2:
        return CachePriority.high;
      default:
        return CachePriority.low;
    }
  }

  CacheResponse toObject() {
    return CacheResponse(
      cacheControl: cacheControl.target?.toObject() ?? CacheControl(),
      content: content,
      date: date,
      eTag: eTag,
      expires: expires,
      headers: headers,
      key: key,
      lastModified: lastModified,
      maxStale: maxStale,
      priority: cachePriority,
      responseDate: responseDate,
      url: url,
      requestDate: requestDate,
      statusCode: statusCode ?? 200,
    );
  }

  static CacheResponseBox fromObject(CacheResponse response) {
    final content = response.content;
    final headers = response.headers;

    final result = CacheResponseBox(
      key: response.key,
      content: content != null ? Uint8List.fromList(content) : null,
      date: response.date,
      eTag: response.eTag,
      expires: response.expires,
      headers: headers != null ? Uint8List.fromList(headers) : null,
      lastModified: response.lastModified,
      maxStale: response.maxStale,
      responseDate: response.responseDate,
      url: response.url,
      requestDate: response.requestDate,
      priority: response.priority.index,
      statusCode: response.statusCode,
    );

    result.cacheControl.target = CacheControlBox(
      maxAge: response.cacheControl.maxAge,
      privacy: response.cacheControl.privacy,
      noCache: response.cacheControl.noCache,
      noStore: response.cacheControl.noStore,
      other: response.cacheControl.other,
      maxStale: response.cacheControl.maxStale,
      minFresh: response.cacheControl.minFresh,
      mustRevalidate: response.cacheControl.mustRevalidate,
    );

    return result;
  }
}

@Entity()
class CacheControlBox {
  CacheControlBox({
    this.id,
    this.maxAge,
    this.privacy,
    this.noCache,
    this.noStore,
    this.other,
    this.maxStale,
    this.minFresh,
    this.mustRevalidate,
  });

  @Id()
  int? id;
  int? maxAge;
  String? privacy;
  bool? noCache;
  bool? noStore;
  List<String>? other;
  int? maxStale;
  int? minFresh;
  bool? mustRevalidate;

  CacheControl toObject() {
    return CacheControl(
      maxAge: maxAge ?? -1,
      privacy: privacy,
      noCache: noCache ?? false,
      noStore: noStore ?? false,
      other: other ?? [],
      maxStale: maxStale ?? -1,
      minFresh: minFresh ?? -1,
      mustRevalidate: mustRevalidate ?? false,
    );
  }
}
