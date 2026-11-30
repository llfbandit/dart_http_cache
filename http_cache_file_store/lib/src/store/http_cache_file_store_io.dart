import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:http_cache_core/http_cache_core.dart';
import 'package:path/path.dart' as path;
import 'package:synchronized/synchronized.dart';

// File layout, little endian:
// - header: magic, entry id, content size (int64, -1 when no content),
// - content, written once,
// - records, appended: [payload size u32][checksum u32][payload].
//   Payload: [type u8][entry id], then for a fields record: 11 int32 field
//   sizes and the fields. The last valid record of the entry id wins.
//
// A file is never rewritten in place: replaced by rename, or appended to.
// An open handle is then a consistent snapshot of one entry.

const _magic = [0x48, 0x43, 0x46, 0x32]; // HCF2
const _idSize = 16;
const _idOffset = 4;
const _sizeOffset = _idOffset + _idSize;
const _headerSize = 32;

const _recordFrame = 8;
const _recordFields = 1;
const _recordTombstone = 2;
const _fieldCount = 11;
const _payloadHeader = 1 + _idSize;

/// Records size compacted on the next header write.
const _maxRecordsSize = 64 * 1024;

/// Chunk size when streaming content from a file: 64 KB reads were 2x slower.
const _chunkSize = 256 * 1024;

/// Stores each response in its own file, under [directory].
///
/// On Windows, it cannot replace or delete a file while another call reads it.
class FileCacheStore extends CacheStore implements StreamingCacheStore {
  final Map<CachePriority, Directory> _directories;
  final Directory _tempDir;
  final File _marker;
  final Duration? _cleanInterval;
  final Map<String, Lock> _locks = {};

  /// Automatic clean starts on the first call after this time.
  /// No timer: it would keep a Dart program running.
  DateTime? _cleanDueAt;
  Future<void>? _autoClean;
  var _closed = false;

  /// Temp file names of open sinks: never cleared.
  final Set<String> _openTemps = {};

  static final _random = Random.secure();

  /// Wait before an automatic clean: leaves the app start alone.
  static const _cleanDelay = Duration(seconds: 5);

  /// Creates a store in [directory].
  ///
  /// It removes stale, hidden and corrupted entries at most once per
  /// [cleanInterval]. The clean starts on a call, the first one at least a few
  /// seconds after creation.
  /// Set it to null to disable this, then call [clean] yourself.
  ///
  /// [close] stops a running automatic clean.
  FileCacheStore(
    String directory, {
    Duration? cleanInterval = const Duration(days: 1),
  }) : assert(cleanInterval == null || cleanInterval > Duration.zero),
       _directories = _genDirectories(directory),
       _tempDir = Directory(path.join(directory, '.tmp')),
       _marker = File(path.join(directory, '.cleaned')),
       _cleanInterval = cleanInterval {
    if (cleanInterval != null) unawaited(_scheduleClean());
  }

  /// Also deletes temp files older than one hour, left by interrupted writes.
  @override
  Future<void> clean({
    CachePriority priorityOrBelow = CachePriority.high,
    bool staleOnly = false,
  }) {
    return _clean(priorityOrBelow, staleOnly, stopOnClose: false);
  }

  Future<void> _clean(
    CachePriority priorityOrBelow,
    bool staleOnly, {
    required bool stopOnClose,
  }) async {
    final full = priorityOrBelow == CachePriority.high;
    final dueAt = _cleanDueAt;
    if (full) _cleanDueAt = null;
    var stopped = false;

    try {
      // Listed before deleting: macOS may skip entries deleted while listing.
      final files = await _files(priorityOrBelow).toList();
      for (final file in files) {
        if (stopOnClose && _closed) {
          stopped = true;
          return;
        }

        await _synchronized(path.basename(file.path), () async {
          await _deleteFile(file, staleOnly: staleOnly);
        });
      }

      await _clearTemp();
      if (full) await _touchMarker();
    } finally {
      // Next clean for long-running apps, also after a failure.
      final interval = _cleanInterval;
      if (full && interval != null) {
        if (stopped) {
          // Stopped by close(), no other full clean done: still due.
          _cleanDueAt ??= dueAt;
        } else {
          _cleanDueAt = DateTime.now().add(interval);
        }
      }
    }
  }

  /// Entry files of [priorityOrBelow] and lower priorities, listed lazily.
  Stream<File> _files(CachePriority priorityOrBelow) async* {
    for (var index = 0; index <= priorityOrBelow.index; ++index) {
      final directory = _directories[CachePriority.values[index]]!;
      if (!await directory.exists()) continue;

      await for (final fse in directory.list(followLinks: false)) {
        if (fse is File) yield fse;
      }
    }
  }

  /// Plans the automatic clean one interval after the last one,
  /// a few seconds after creation at the earliest.
  Future<void> _scheduleClean() async {
    final earliest = DateTime.now().add(_cleanDelay);
    _cleanDueAt = earliest;

    var last = DateTime.fromMillisecondsSinceEpoch(0); // Never cleaned.
    try {
      last = await _marker.lastModified();
    } catch (_) {
      // Missing marker.
    }

    // A date in the future means the clock moved back: keep the earliest.
    if (!last.isBefore(DateTime.now())) return;
    final next = last.add(_cleanInterval!);
    // Not changed meanwhile by a full clean.
    if (next.isAfter(earliest) && _cleanDueAt == earliest) _cleanDueAt = next;
  }

  /// Starts the automatic clean when due. Does not wait for it.
  /// Call it first in each public method that reads or writes entries.
  void _startDueClean() {
    final dueAt = _cleanDueAt;
    if (dueAt == null || DateTime.now().isBefore(dueAt)) return;
    // One at a time: close() waits for this one only.
    if (_autoClean != null) return;

    _autoClean = _clean(
      CachePriority.high,
      true,
      stopOnClose: true,
    ).catchError((_) {}).whenComplete(() => _autoClean = null);
  }

  /// Saves the clean date as the marker modification time.
  /// Fails without a store folder: nothing to clean then.
  Future<void> _touchMarker() async {
    try {
      await _marker.writeAsBytes(const []);
      // Rewriting an empty file may keep its date on some file systems.
      await _marker.setLastModified(DateTime.now());
    } catch (_) {}
  }

  @override
  Future<void> delete(String key, {bool staleOnly = false}) async {
    _startDueClean();

    return _synchronized(
      key,
      () async => _deleteFile(await _findFile(key), staleOnly: staleOnly),
    );
  }

  @override
  Future<void> deleteFromPath(
    RegExp pathPattern, {
    Map<String, String?>? queryParams,
  }) async {
    _startDueClean();

    final responses = await _collect(
      pathPattern,
      queryParams,
      withContent: false,
    );

    for (final response in responses) {
      await delete(response.key);
    }
  }

  @override
  Future<bool> exists(String key) async {
    _startDueClean();

    return _synchronized(key, () async {
      return await _read(await _findFile(key), withContent: false) != null;
    });
  }

  @override
  Future<CacheResponse?> get(String key) async {
    _startDueClean();

    return _synchronized(key, () async {
      return (await _read(await _findFile(key), withContent: true))?.response;
    });
  }

  @override
  Future<StreamingEntry?> getHeaders(String key) async {
    _startDueClean();

    return _synchronized(key, () async {
      final file = await _findFile(key);
      final stored = await _read(file, withContent: false);
      if (stored == null) return null;
      return StreamingEntry(stored.response!, _Version(stored.id, file!));
    });
  }

  @override
  Future<List<CacheResponse>> getFromPath(
    RegExp pathPattern, {
    Map<String, String?>? queryParams,
  }) {
    _startDueClean();

    return _collect(pathPattern, queryParams, withContent: true);
  }

  @override
  Future<Stream<List<int>>?> readContent(StreamingEntry entry) async {
    _startDueClean();

    final version = _versionOf(entry);
    final id = version.id;
    final key = entry.response.key;
    // Checks the header only, not the tombstone.
    final file = await _synchronized(key, () async {
      if (await _holds(version.file, id)) return version.file;

      // The priority changed, so look for the file again.
      final found = await _findFile(key);
      return found != null && await _holds(found, id) ? found : null;
    });
    return file == null ? null : _contentStream(file, id);
  }

  @override
  Future<void> set(CacheResponse response) async {
    _startDueClean();

    // Writes a temp file, then renames it: readers never see a partial file.
    final (temp, raf) = await _openTemp(response.key);
    try {
      final id = _newId();
      final content = response.content;
      await raf.writeFrom(_header(id, content?.length ?? -1));
      if (content != null) await raf.writeFrom(content);
      await raf.writeFrom(_fieldsRecord(id, response));
      await raf.flush();
      await raf.close();

      await _publish(response, temp);
    } catch (_) {
      await _closeAndDelete(raf, temp);
      rethrow;
    }
  }

  @override
  Future<bool> setHeaders(StreamingEntry entry, CacheResponse response) {
    _startDueClean();

    final id = _idOf(entry);
    final key = entry.response.key;
    assert(response.key == key, 'setHeaders: key mismatch');

    return _synchronized(key, () async {
      var file = await _findFile(key);
      if (file == null) return false;

      final record = _fieldsRecord(id, response);
      final RandomAccessFile raf;
      try {
        raf = await file.open(mode: FileMode.append);
      } on FileSystemException {
        return false;
      }

      _Stored? stored;
      File? compacted;
      var appended = false;
      try {
        stored = await _readTail(raf);
        if (_sameId(stored.id, id) && stored.payload != null) {
          if (stored.clean &&
              stored.recordsSize + record.length <= _maxRecordsSize) {
            await _append(raf, record);
            appended = true;
          } else {
            // Too many records, or a torn one: rewritten with the last only.
            compacted = await _compacted(raf, stored, record, key);
          }
        }
      } on FormatException {
        stored = null;
      } finally {
        await raf.close();
      }

      if (stored == null) {
        // The file is corrupted: delete it.
        try {
          await file.delete();
        } catch (_) {}
        return false;
      }
      if (!appended && compacted == null) return false; // Left the store.

      if (compacted != null) {
        // Another store (isolate) may have replaced the entry meanwhile.
        if (!await _holds(file, id)) {
          try {
            await compacted.delete();
          } catch (_) {}
          return false;
        }
        try {
          await compacted.rename(file.path);
        } on FileSystemException {
          // Windows refuses the rename while someone reads the file.
          // Append to it instead.
          try {
            await compacted.delete();
          } catch (_) {}
          if (!stored.clean) return false;

          final raf = await file.open(mode: FileMode.append);
          try {
            await _append(raf, record);
          } finally {
            await raf.close();
          }
        }
      }

      final target = _fileFor(response);
      if (file.path != target.path) {
        // Priority change. Refused while read on Windows: kept as is.
        try {
          await target.parent.create(recursive: true);
          file = await file.rename(target.path);
        } on FileSystemException {
          // Best-effort.
        }
      }
      return true;
    });
  }

  @override
  Future<CacheContentSink> openWrite(CacheResponse response) async {
    _startDueClean();

    // Written aside, then moved in place on commit.
    final (temp, raf) = await _openTemp(response.key);
    _openTemps.add(path.basename(temp.path));
    final id = _newId();
    try {
      // Content size filled on commit.
      await raf.writeFrom(_header(id, -1));
    } catch (_) {
      _openTemps.remove(path.basename(temp.path));
      await _closeAndDelete(raf, temp);
      rethrow;
    }

    return _FileContentSink(this, response, id, temp, raf);
  }

  /// Stops a pending or running automatic clean.
  @override
  Future<void> close() async {
    _closed = true;
    await _autoClean;
    // The store can be used again.
    _closed = false;
  }

  Future<T> _synchronized<T>(
    String key,
    FutureOr<T> Function() computation,
  ) async {
    final lock = _locks.putIfAbsent(key, () => Lock());

    try {
      return await lock.synchronized(() => computation());
    } finally {
      // Remove unused locks so the map does not grow.
      if (!lock.locked) {
        _locks.remove(key);
      }
    }
  }

  /// New temp file for [key], opened for writing.
  Future<(File, RandomAccessFile)> _openTemp(String key) async {
    // Random name: other stores (isolates) may write the same key.
    final suffix = _newId()
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    final temp = File(path.join(_tempDir.path, '$key.$suffix'));

    try {
      return (temp, await temp.open(mode: FileMode.write));
    } on FileSystemException {
      // Temp directory missing: created on demand, not on every write.
      await _tempDir.create(recursive: true);
      return (temp, await temp.open(mode: FileMode.write));
    }
  }

  /// Moves a fully written [temp] file in place of the [response] entry.
  Future<void> _publish(CacheResponse response, File temp) {
    return _synchronized(response.key, () async {
      // If the delete fails, drop the write.
      final existing = await _findFile(response.key);
      try {
        await existing?.delete();
      } on FileSystemException {
        if (await existing!.exists()) {
          try {
            await temp.delete();
          } catch (_) {}
          rethrow;
        }
      }

      final target = _fileFor(response);
      await target.parent.create(recursive: true);
      await temp.rename(target.path);
    });
  }

  /// Copies the content and [record] to a new temp file.
  Future<File> _compacted(
    RandomAccessFile raf,
    _Stored stored,
    Uint8List record,
    String key,
  ) async {
    final (temp, out) = await _openTemp(key);
    try {
      await out.writeFrom(_header(stored.id, stored.contentSize));
      await raf.setPosition(_headerSize);
      var remaining = max<int>(stored.contentSize, 0);
      while (remaining > 0) {
        final chunk = await raf.read(min<int>(remaining, _chunkSize));
        if (chunk.isEmpty) throw const FormatException('Truncated content');
        remaining -= chunk.length;
        await out.writeFrom(chunk);
      }
      await out.writeFrom(record);
      await out.flush();
      await out.close();
      return temp;
    } catch (_) {
      await _closeAndDelete(out, temp);
      rethrow;
    }
  }

  /// Appends [bytes]. Flushes only when [flush] is true.
  static Future<void> _append(
    RandomAccessFile raf,
    Uint8List bytes, {
    bool flush = false,
  }) async {
    await raf.setPosition(await raf.length());
    await raf.writeFrom(bytes);
    if (flush) await raf.flush();
  }

  Future<List<CacheResponse>> _collect(
    RegExp pathPattern,
    Map<String, String?>? queryParams, {
    required bool withContent,
  }) async {
    final responses = <CacheResponse>[];

    // Listed before reading: _read and auto-clean may delete files.
    final files = await _files(CachePriority.high).toList();
    for (final file in files) {
      await _synchronized(path.basename(file.path), () async {
        final resp = (await _read(file, withContent: withContent))?.response;
        if (resp != null &&
            pathExists(resp.url, pathPattern, queryParams: queryParams)) {
          responses.add(resp);
        }
      });
    }

    return responses;
  }

  /// Streams the content of entry [id] from [file], opened on listen.
  ///
  /// Fails before the first chunk if [file] holds another entry by then.
  Stream<List<int>> _contentStream(File file, Uint8List id) async* {
    final raf = await file.open();
    try {
      final header = await raf.read(_headerSize);
      if (!_isHeader(header) || !_sameId(_headerId(header), id)) {
        throw FileSystemException('Cache entry replaced', file.path);
      }

      var remaining = max<int>(_headerContentSize(header), 0);
      while (remaining > 0) {
        final chunk = await raf.read(min<int>(remaining, _chunkSize));
        if (chunk.isEmpty) {
          throw FileSystemException('Truncated cache file', file.path);
        }

        remaining -= chunk.length;
        yield chunk;
      }
    } finally {
      await raf.close();
    }
  }

  /// Entry stored in [file], null when missing, deleted or corrupted.
  ///
  /// A corrupted or hidden (deleted while read) file is deleted.
  Future<_Stored?> _read(File? file, {required bool withContent}) async {
    if (file == null) return null;

    _Stored? stored;
    try {
      if (withContent) {
        stored = _parse(file, await file.readAsBytes(), withContent: true);
      } else {
        final raf = await file.open();
        try {
          stored = await _readTail(raf);
        } finally {
          await raf.close();
        }
        stored = stored.withFile(file, this);
      }
    } on FileSystemException {
      // Missing since, or unreadable for now.
      return null;
    } catch (_) {
      stored = null;
    }

    if (stored?.response == null) {
      // Corrupted, older format or hidden: we can't recover it.
      try {
        await file.delete();
      } catch (_) {}
      return null;
    }

    return stored;
  }

  /// Reads the header and the records, and skips the content.
  Future<_Stored> _readTail(RandomAccessFile raf) async {
    await raf.setPosition(0);
    final header = await raf.read(_headerSize);
    if (!_isHeader(header)) throw const FormatException('Not a cache file');

    final contentSize = _headerContentSize(header);
    final length = await raf.length();
    final recordsStart = _headerSize + max<int>(contentSize, 0);
    // Sizes in a corrupted header can't be trusted.
    if (recordsStart > length) throw const FormatException('Truncated file');

    await raf.setPosition(recordsStart);
    final records = await raf.read(length - recordsStart);
    return _Stored.fromRecords(_headerId(header), contentSize, records);
  }

  _Stored _parse(File file, Uint8List data, {required bool withContent}) {
    if (!_isHeader(data)) throw const FormatException('Not a cache file');

    final contentSize = _headerContentSize(data);
    final recordsStart = _headerSize + max<int>(contentSize, 0);
    if (recordsStart > data.length) {
      throw const FormatException('Truncated file');
    }

    final stored = _Stored.fromRecords(
      _headerId(data),
      contentSize,
      Uint8List.sublistView(data, recordsStart),
    );
    final content = withContent && contentSize >= 0
        ? Uint8List.sublistView(data, _headerSize, recordsStart)
        : null;
    return stored.withFile(file, this, content: content);
  }

  CacheResponse _decode(File file, Uint8List payload, Uint8List? content) {
    final sizes = ByteData.sublistView(payload, _payloadHeader);
    var field = 0;
    var offset = _payloadHeader + _fieldCount * 4;

    Uint8List? bytes() {
      final size = sizes.getInt32(4 * field++, Endian.little);
      if (size == 0) return null;

      final value = Uint8List.sublistView(payload, offset, offset + size);
      offset += size;
      return value;
    }

    String? text() {
      final value = bytes();
      return value != null ? utf8.decode(value) : null;
    }

    final etag = text();
    final headers = bytes();
    final lastModified = text();
    final maxStale = text();
    final url = text() ?? '';
    final cacheControl = text();
    final date = text();
    final expires = text();
    final responseDate = text();
    final requestDate = text();
    final statusCode = text();

    return CacheResponse(
      cacheControl: CacheControl.fromString(cacheControl),
      content: content,
      date: date != null ? DateTime.tryParse(date) : null,
      eTag: etag,
      expires: expires != null ? DateTime.tryParse(expires) : null,
      headers: headers,
      key: path.basename(file.path),
      lastModified: lastModified,
      maxStale: maxStale != null
          ? DateTime.fromMillisecondsSinceEpoch(
              int.parse(maxStale),
              isUtc: true,
            )
          : null,
      priority: _getPriority(file),
      requestDate: DateTime.parse(requestDate!),
      responseDate: DateTime.parse(responseDate!),
      url: url,
      statusCode: statusCode != null ? int.tryParse(statusCode) ?? 200 : 200,
    );
  }

  /// Deletes [file]. While read on Windows, hides it with a tombstone record
  /// instead: deleted by a later [clean].
  Future<void> _deleteFile(File? file, {bool staleOnly = false}) async {
    if (file == null) return;

    if (staleOnly) {
      final stored = await _read(file, withContent: false);
      // _read already deletes a missing or corrupted file.
      if (stored == null || !stored.response!.isStaled()) return;
    }

    try {
      await file.delete();
    } on PathNotFoundException {
      return; // Already gone: opening it would create an empty file.
    } on FileSystemException {
      var created = false;
      try {
        final raf = await file.open(mode: FileMode.append);
        try {
          await raf.setPosition(0);
          final header = await raf.read(_headerSize);
          created = header.isEmpty;
          if (_isHeader(header)) {
            // Flushed: a lost tombstone would bring the entry back.
            await _append(
              raf,
              _record(_recordTombstone, _headerId(header), const []),
              flush: true,
            );
          }
        } finally {
          await raf.close();
        }
      } catch (_) {}

      // Removed after our open: drop the empty file it created.
      if (created) {
        try {
          await file.delete();
        } catch (_) {}
      }
    }
  }

  /// Deletes temp files left by interrupted writes.
  Future<void> _clearTemp() async {
    try {
      if (!await _tempDir.exists()) return;

      // Leave recent ones: they may be written by another store instance.
      final limit = DateTime.now().subtract(const Duration(hours: 1));
      // Listed before deleting, as in _clean.
      final entries = await _tempDir.list(followLinks: false).toList();
      for (final fse in entries) {
        if (fse is File &&
            !_openTemps.contains(path.basename(fse.path)) &&
            (await fse.lastModified()).isBefore(limit)) {
          try {
            await fse.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  CachePriority _getPriority(File file) {
    final priority = path.basename(file.parent.path);

    if (priority == CachePriority.low.name) {
      return CachePriority.low;
    } else if (priority == CachePriority.high.name) {
      return CachePriority.high;
    }

    return CachePriority.normal;
  }

  File _fileFor(CacheResponse response) {
    return File(path.join(_directories[response.priority]!.path, response.key));
  }

  Future<File?> _findFile(String key) async {
    for (final entry in _directories.entries) {
      final file = File(path.join(entry.value.path, key));
      if (await file.exists()) {
        return file;
      }
    }

    return null;
  }

  static Map<CachePriority, Directory> _genDirectories(String directory) {
    return Map.fromEntries(
      Iterable.generate(CachePriority.values.length, (i) {
        final priority = CachePriority.values[i];
        final subDir = Directory(path.join(directory, priority.name));

        return MapEntry(priority, subDir);
      }),
    );
  }

  static Uint8List _newId() {
    final id = Uint8List(_idSize);
    for (var i = 0; i < _idSize; i++) {
      id[i] = _random.nextInt(256);
    }
    return id;
  }

  static Uint8List _idOf(StreamingEntry entry) => _versionOf(entry).id;

  static _Version _versionOf(StreamingEntry entry) {
    final version = entry.version;
    if (version is! _Version) {
      throw ArgumentError.value(entry, 'entry', 'Not from this store');
    }
    return version;
  }

  /// Whether [file] holds entry [id], from its header only.
  static Future<bool> _holds(File file, Uint8List id) async {
    try {
      final raf = await file.open();
      try {
        final header = await raf.read(_headerSize);
        return _isHeader(header) && _sameId(_headerId(header), id);
      } finally {
        await raf.close();
      }
    } on FileSystemException {
      return false;
    }
  }

  static bool _sameId(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static Uint8List _header(Uint8List id, int contentSize) {
    final header = Uint8List(_headerSize)
      ..setAll(0, _magic)
      ..setAll(_idOffset, id);
    ByteData.sublistView(
      header,
    ).setInt64(_sizeOffset, contentSize, Endian.little);
    return header;
  }

  static bool _isHeader(Uint8List bytes) {
    if (bytes.length < _headerSize) return false;
    for (var i = 0; i < _magic.length; i++) {
      if (bytes[i] != _magic[i]) return false;
    }
    return true;
  }

  static Uint8List _headerId(Uint8List header) =>
      header.sublist(_idOffset, _idOffset + _idSize);

  static int _headerContentSize(Uint8List header) =>
      ByteData.sublistView(header).getInt64(_sizeOffset, Endian.little);

  /// Fields of [response] but its content, as a record of entry [id].
  static Uint8List _fieldsRecord(Uint8List id, CacheResponse response) {
    final fields = [
      utf8.encode(response.eTag ?? ''),
      response.headers ?? const <int>[],
      utf8.encode(response.lastModified ?? ''),
      utf8.encode(response.maxStale?.millisecondsSinceEpoch.toString() ?? ''),
      utf8.encode(response.url),
      utf8.encode(response.cacheControl.toHeader()),
      utf8.encode(response.date?.toIso8601String() ?? ''),
      utf8.encode(response.expires?.toIso8601String() ?? ''),
      utf8.encode(response.responseDate.toIso8601String()),
      utf8.encode(response.requestDate.toIso8601String()),
      utf8.encode('${response.statusCode}'),
    ];
    final sizes = Uint8List(_fieldCount * 4);
    final view = ByteData.sublistView(sizes);
    for (var i = 0; i < _fieldCount; i++) {
      view.setInt32(i * 4, fields[i].length, Endian.little);
    }
    return _record(_recordFields, id, [sizes, ...fields]);
  }

  /// Framed record: [size][checksum][type][id][parts].
  static Uint8List _record(int type, Uint8List id, List<List<int>> parts) {
    var size = _payloadHeader;
    for (final part in parts) {
      size += part.length;
    }

    final bytes = Uint8List(_recordFrame + size);
    bytes[_recordFrame] = type;
    bytes.setAll(_recordFrame + 1, id);
    var offset = _recordFrame + _payloadHeader;
    for (final part in parts) {
      bytes.setAll(offset, part);
      offset += part.length;
    }

    final payload = Uint8List.sublistView(bytes, _recordFrame);
    ByteData.sublistView(bytes)
      ..setUint32(0, size, Endian.little)
      ..setUint32(4, _checksum(payload), Endian.little);
    return bytes;
  }

  /// FNV-1a, 32 bits: detects torn records.
  static int _checksum(Uint8List bytes) {
    var hash = 0x811c9dc5;
    for (final byte in bytes) {
      hash = ((hash ^ byte) * 0x01000193) & 0xFFFFFFFF;
    }
    return hash;
  }

  static Future<void> _closeAndDelete(RandomAccessFile raf, File file) async {
    try {
      await raf.close();
    } catch (_) {}
    try {
      await file.delete();
    } catch (_) {}
  }
}

/// [StreamingEntry.version] of a [FileCacheStore]: the entry id, and the
/// file it was read from.
final class _Version {
  final Uint8List id;
  final File file;

  const _Version(this.id, this.file);
}

/// An entry as stored: id, content size and last fields record.
final class _Stored {
  final Uint8List id;
  final int contentSize;

  /// Size of all records.
  final int recordsSize;

  /// Last fields record payload of [id], null when hidden or none.
  final Uint8List? payload;

  /// Records are all valid: appending keeps them readable.
  final bool clean;

  /// Decoded [payload], set by [withFile].
  final CacheResponse? response;

  const _Stored._(
    this.id,
    this.contentSize,
    this.recordsSize,
    this.payload,
    this.clean, [
    this.response,
  ]);

  factory _Stored.fromRecords(
    Uint8List id,
    int contentSize,
    Uint8List records,
  ) {
    final view = ByteData.sublistView(records);
    var offset = 0;
    Uint8List? last;

    while (offset + _recordFrame <= records.length) {
      final size = view.getUint32(offset, Endian.little);
      if (size < _payloadHeader ||
          size > records.length - offset - _recordFrame) {
        break;
      }

      final payload = Uint8List.sublistView(
        records,
        offset + _recordFrame,
        offset + _recordFrame + size,
      );
      if (FileCacheStore._checksum(payload) !=
          view.getUint32(offset + 4, Endian.little)) {
        break;
      }
      offset += _recordFrame + size;

      // Appended to this file while it held another entry: ignored.
      final recordId = Uint8List.sublistView(payload, 1, _payloadHeader);
      if (!FileCacheStore._sameId(recordId, id)) continue;

      switch (payload[0]) {
        case _recordFields:
          last = payload;
        case _recordTombstone:
          last = null;
      }
    }

    return _Stored._(
      id,
      contentSize,
      records.length,
      last,
      offset == records.length,
    );
  }

  /// With [response] decoded from [payload] for [file].
  _Stored withFile(File file, FileCacheStore store, {Uint8List? content}) {
    final payload = this.payload;
    return _Stored._(
      id,
      contentSize,
      recordsSize,
      payload,
      clean,
      payload == null ? null : store._decode(file, payload, content),
    );
  }
}

class _FileContentSink implements CacheContentSink {
  final FileCacheStore _store;
  final CacheResponse _response;
  final Uint8List _id;
  final File _temp;
  final RandomAccessFile _raf;
  var _length = 0;
  var _done = false;
  Future<void>? _pending;

  _FileContentSink(
    this._store,
    this._response,
    this._id,
    this._temp,
    this._raf,
  );

  @override
  Future<void> add(List<int> chunk) async {
    _checkOpen();
    await (_pending = _raf.writeFrom(chunk));
    _length += chunk.length;
  }

  @override
  Future<void> commit() async {
    _checkOpen();
    _done = true;

    try {
      await _raf.writeFrom(FileCacheStore._fieldsRecord(_id, _response));
      await _raf.setPosition(0);
      await _raf.writeFrom(FileCacheStore._header(_id, _length));
      await _raf.flush();
      await _raf.close();

      await _store._publish(_response, _temp);
    } catch (_) {
      await FileCacheStore._closeAndDelete(_raf, _temp);
      rethrow;
    } finally {
      _store._openTemps.remove(path.basename(_temp.path));
    }
  }

  @override
  Future<void> abort() async {
    if (_done) return;
    _done = true;
    // close() throws while a write is pending.
    try {
      await _pending;
    } catch (_) {}
    await FileCacheStore._closeAndDelete(_raf, _temp);
    _store._openTemps.remove(path.basename(_temp.path));
  }

  void _checkOpen() {
    if (_done) throw StateError('Content sink already committed or aborted.');
  }
}
