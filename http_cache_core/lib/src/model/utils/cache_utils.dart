import '../../store/cache_store.dart';
import '../../store/streaming_cache_store.dart';
import '../cache/cache_options.dart';
import '../cache/cache_response.dart';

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
