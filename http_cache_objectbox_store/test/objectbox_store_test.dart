import 'dart:io';

import 'package:http_cache_objectbox_store/http_cache_objectbox_store.dart';
import 'package:http_cache_store_tester/common_store_testing.dart';
import 'package:test/test.dart';

void main() {
  late ObjectBoxCacheStore store;

  setUpAll(() {
    store = ObjectBoxCacheStore(storePath: '${Directory.current.path}/test');
  });

  setUp(() async {
    await store.clean();
  });

  tearDownAll(() async {
    await store.close();
  });

  commonStoreTests(() => store, persistent: true);
}
