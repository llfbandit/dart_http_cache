import 'dart:io';

import 'package:http_cache_sembast_store/http_cache_sembast_store.dart';
import 'package:http_cache_store_tester/common_store_testing.dart';
import 'package:test/test.dart';

void main() {
  late SembastCacheStore store;

  setUpAll(() async {
    store = SembastCacheStore(storePath: '${Directory.current.path}/test/data');
  });

  setUp(() async {
    await store.clean();
  });

  tearDownAll(() async {
    await store.close();
  });

  commonStoreTests(() => store, persistent: true);
}
