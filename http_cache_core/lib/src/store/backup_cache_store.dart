import 'dart:async';

import '../model/cache/cache_priority.dart';
import '../model/cache/cache_response.dart';
import 'store.dart';

/// A store saving responses in a dedicated [primary]
/// store and [secondary] store.
///
/// Cached responses are read from [primary] first, and then
/// from [secondary].
///
/// Mostly useful when you want MemCacheStore before another.
class BackupCacheStore extends CacheStore {
  /// Primary cache store
  final CacheStore primary;

  /// Secondary cache store
  final CacheStore secondary;

  BackupCacheStore({required this.primary, required this.secondary}) {
    // Best-effort: a failing store must not raise an uncaught async error.
    unawaited(clean(staleOnly: true).catchError((_) {}));
  }

  @override
  Future<void> clean({
    CachePriority priorityOrBelow = CachePriority.high,
    bool staleOnly = false,
  }) {
    return _both(
      (s) => s.clean(priorityOrBelow: priorityOrBelow, staleOnly: staleOnly),
    );
  }

  @override
  Future<void> delete(String key, {bool staleOnly = false}) {
    return _both((s) => s.delete(key, staleOnly: staleOnly));
  }

  @override
  Future<void> deleteFromPath(
    RegExp pathPattern, {
    Map<String, String?>? queryParams,
  }) {
    return _both(
      (s) => s.deleteFromPath(pathPattern, queryParams: queryParams),
    );
  }

  @override
  Future<bool> exists(String key) async {
    return await primary.exists(key) || await secondary.exists(key);
  }

  @override
  Future<CacheResponse?> get(String key) async {
    final resp = await primary.get(key);
    if (resp != null) return resp;

    return secondary.get(key);
  }

  @override
  Future<List<CacheResponse>> getFromPath(
    RegExp pathPattern, {
    Map<String, String?>? queryParams,
  }) async {
    final responses = <CacheResponse>[];

    responses.addAll(
      await primary.getFromPath(pathPattern, queryParams: queryParams),
    );
    responses.addAll(
      await secondary.getFromPath(pathPattern, queryParams: queryParams),
    );

    // Deduplicate by key; primary's entry wins (added first).
    final seen = <String>{};
    return responses.where((r) => seen.add(r.key)).toList(growable: false);
  }

  @override
  Future<void> set(CacheResponse response) {
    return _both((s) => s.set(response));
  }

  @override
  Future<void> close() {
    return _both((s) => s.close());
  }

  /// Runs [op] on both stores even if one fails, then rethrows the first error.
  Future<void> _both(Future<void> Function(CacheStore store) op) {
    return Future.wait([
      Future.sync(() => op(primary)),
      Future.sync(() => op(secondary)),
    ]);
  }
}
