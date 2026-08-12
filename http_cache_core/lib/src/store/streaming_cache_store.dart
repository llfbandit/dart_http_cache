import '../model/cache/cache_response.dart';
import 'cache_store.dart';

/// A store that reads and writes content as a stream.
///
/// Adapters use it when no cipher is set. Each read or header write targets
/// one [StreamingEntry], so it never mixes two stored responses.
abstract interface class StreamingCacheStore implements CacheStore {
  /// Returns the entry of [key] without its content, or null.
  Future<StreamingEntry?> getHeaders(String key);

  /// Returns the content of [entry], or null if the store no longer has it.
  ///
  /// The stream may fail before its first chunk if the store deletes [entry].
  Future<Stream<List<int>>?> readContent(StreamingEntry entry);

  /// Writes the headers of [response] and keeps the content of [entry].
  ///
  /// Returns false if the store deleted or replaced [entry].
  Future<bool> setHeaders(StreamingEntry entry, CacheResponse response);

  /// Starts writing [response]. Write its content to the returned sink.
  ///
  /// The store ignores [CacheResponse.content] and publishes the entry on
  /// [CacheContentSink.commit].
  Future<CacheContentSink> openWrite(CacheResponse response);
}

/// An entry of a [StreamingCacheStore] at the time it was read.
final class StreamingEntry {
  /// Stored fields, without content.
  final CacheResponse response;

  /// Identifies the stored content, opaque to callers.
  final Object version;

  const StreamingEntry(this.response, this.version);
}

/// Content of an entry being written by [StreamingCacheStore.openWrite].
///
/// Await each call before the next one. Call [commit] or [abort] once.
abstract interface class CacheContentSink {
  /// Appends [chunk] to the content.
  Future<void> add(List<int> chunk);

  /// Publishes the entry, atomically when the store allows it.
  Future<void> commit();

  /// Drops the entry being written.
  Future<void> abort();
}
