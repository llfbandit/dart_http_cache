import 'dart:convert';

import 'package:http_cache_core/http_cache_core.dart';
import 'package:sembast/sembast.dart';

import '../factory/sembast_factory.dart';

/// A store saving responses using Sembast.
class SembastCacheStore extends CacheStore {
  /// Sembast store file path
  final String storePath;

  /// Cache box name
  final String cacheStore;

  /// Sembast database
  Database? _database;
  Future<Database>? _opening;

  /// Sembast ref instance for [CacheResponseBox]
  final StoreRef<String, Map<String, dynamic>> _store;

  SembastCacheStore({required this.storePath, this.cacheStore = 'cacheStore'})
    : _store = stringMapStoreFactory.store(cacheStore) {
    clean(staleOnly: true);
  }

  @override
  Future<void> clean({
    CachePriority priorityOrBelow = CachePriority.high,
    bool staleOnly = false,
  }) async {
    final database = await _openDatabase();

    // Transaction: sembast serializes it against every other op, so a
    // concurrent set() can't land between the staleness check and delete.
    await database.transaction((txn) async {
      final query = Finder(
        filter: Filter.custom((snapshot) {
          var value = snapshot['priority'] as String;
          return CachePriority.values.byName(value).index <=
              priorityOrBelow.index;
        }),
      );

      final results = await _store.find(txn, finder: query);

      for (final result in results) {
        final value = CacheResponseExt.fromJson(result.value);
        if ((staleOnly && value.isStaled()) || !staleOnly) {
          await _store.record(result.key).delete(txn);
        }
      }
    });
  }

  @override
  Future<void> close() async {
    // Don't wait for a pending open: callers already awaiting it would get a closed database.
    final database = _database;
    _database = null;
    await database?.close();
  }

  @override
  Future<void> delete(String key, {bool staleOnly = false}) async {
    final database = await _openDatabase();

    await database.transaction((txn) async {
      if (staleOnly) {
        final resp = await _get(txn, key);
        if (resp == null || !resp.isStaled()) return;
      }

      await _store.record(key).delete(txn);
    });
  }

  @override
  Future<void> deleteFromPath(
    RegExp pathPattern, {
    Map<String, String?>? queryParams,
  }) async {
    final database = await _openDatabase();

    await database.transaction((txn) async {
      final matches = await _getFromPath(
        txn,
        pathPattern,
        queryParams: queryParams,
      );
      await _store.records([for (final r in matches) r.key]).delete(txn);
    });
  }

  @override
  Future<bool> exists(String key) async {
    // put async/await requests in inner future (because delete also has inner futures)
    // it ensures to call futures in right order
    return await Future.delayed(Duration.zero, () async {
      final database = await _openDatabase();
      final resp = await _store.record(key).getSnapshot(database);
      return resp?.value != null;
    });
  }

  @override
  Future<CacheResponse?> get(String key) async {
    final database = await _openDatabase();
    return _get(database, key);
  }

  @override
  Future<List<CacheResponse>> getFromPath(
    RegExp pathPattern, {
    Map<String, String?>? queryParams,
  }) async {
    final database = await _openDatabase();

    // Transaction: concurrent writes can't shift offsets between pages.
    return database.transaction(
      (txn) => _getFromPath(txn, pathPattern, queryParams: queryParams),
    );
  }

  @override
  Future<void> set(CacheResponse response) async {
    final database = await _openDatabase();
    await _store.record(response.key).delete(database);
    await _store.record(response.key).put(database, response.toJson());
  }

  Future<CacheResponse?> _get(DatabaseClient client, String key) async {
    final resp = await _store.record(key).getSnapshot(client);
    return resp?.value != null ? CacheResponseExt.fromJson(resp!.value) : null;
  }

  Future<List<CacheResponse>> _getFromPath(
    DatabaseClient client,
    RegExp pathPattern, {
    Map<String, String?>? queryParams,
  }) async {
    final matches = <CacheResponse>[];
    const limit = 10;
    var offset = 0;
    List<RecordSnapshot<String, Map<String, dynamic>>> results;

    do {
      results = await _store.find(
        client,
        finder: Finder(limit: limit, offset: offset),
      );

      for (final result in results) {
        final value = CacheResponseExt.fromJson(result.value);

        if (pathExists(value.url, pathPattern, queryParams: queryParams)) {
          matches.add(value);
        }
      }

      offset += limit;
    } while (results.isNotEmpty);

    return matches;
  }

  /// Memoized so concurrent callers share one [DatabaseFactory.openDatabase] call.
  Future<Database> _openDatabase() async {
    final database = _database;
    if (database != null) return database;

    // Reset on failure too, so a later call can retry the open.
    return _opening ??= dbFactory
        .openDatabase('$storePath/$cacheStore')
        .then((db) => _database = db)
        .whenComplete(() => _opening = null);
  }
}

extension CacheResponseExt on CacheResponse {
  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'key': key,
      'content': content != null ? utf8.decode(content!) : null,
      'date': date?.toIso8601String(),
      'eTag': eTag,
      'expires': expires?.toIso8601String(),
      'headers': headers != null ? utf8.decode(headers!) : null,
      'lastModified': lastModified,
      'maxStale': maxStale?.toIso8601String(),
      'responseDate': responseDate.toIso8601String(),
      'url': url,
      'requestDate': requestDate.toIso8601String(),
      'priority': priority.name,
      'cacheControl': cacheControl.toJson(),
      'statusCode': statusCode,
    };
  }

  static CacheResponse fromJson(Map<String, dynamic> instance) {
    return CacheResponse(
      key: instance['key'],
      content: instance['content'] != null
          ? utf8.encode(instance['content'])
          : null,
      date: instance['date'] != null ? DateTime.parse(instance['date']) : null,
      eTag: instance['eTag'],
      expires: instance['expires'] != null
          ? DateTime.parse(instance['expires'])
          : null,
      headers: instance['headers'] != null
          ? utf8.encode(instance['headers'])
          : null,
      lastModified: instance['lastModified'],
      maxStale: instance['maxStale'] != null
          ? DateTime.parse(instance['maxStale'])
          : null,
      responseDate: DateTime.parse(instance['responseDate']),
      url: instance['url'],
      requestDate: DateTime.parse(instance['requestDate']),
      priority: CachePriority.values.byName(instance['priority']),
      cacheControl: CacheControlExt.fromJson(instance['cacheControl']),
      statusCode: instance['statusCode'] ?? 200,
    );
  }
}

extension CacheControlExt on CacheControl {
  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'maxAge': maxAge,
      'privacy': privacy,
      'noCache': noCache,
      'noStore': noStore,
      'other': json.encode(other),
      'maxStale': maxStale,
      'minFresh': minFresh,
      'mustRevalidate': mustRevalidate,
    };
  }

  static CacheControl fromJson(Map<String, dynamic> instance) {
    return CacheControl(
      maxAge: instance['maxAge'] ?? -1,
      privacy: instance['privacy'],
      noCache: instance['noCache'] ?? false,
      noStore: instance['noStore'] ?? false,
      other: instance['other'] != null
          ? (json.decode(instance['other']) as List)
                .map<String>((e) => e)
                .toList()
          : <String>[],
      maxStale: instance['maxStale'] ?? -1,
      minFresh: instance['minFresh'] ?? -1,
      mustRevalidate: instance['mustRevalidate'] ?? false,
    );
  }
}
