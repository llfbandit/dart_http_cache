import 'dart:io';

import 'package:http_cache_isar_store/http_cache_isar_store.dart';
import 'package:http_cache_store_tester/common_store_testing.dart';
import 'package:isar_community/isar.dart';
import 'package:test/test.dart';

void main() {
  late IsarCacheStore store;

  setUpAll(() async {
    await Isar.initializeIsarCore(download: true);
    store = IsarCacheStore('${Directory.current.path}/test');
  });

  setUp(() async {
    await store.clean();
  });

  tearDownAll(() async {
    await store.close();
  });

  commonStoreTests(() => store, persistent: true);
}
