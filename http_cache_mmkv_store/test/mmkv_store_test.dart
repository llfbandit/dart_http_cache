import 'package:http_cache_mmkv_store/http_cache_mmkv_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http_cache_store_tester/common_store_testing.dart';

import 'fake/mmkv_fake.dart';

void main() async {
  late MMKVCacheStore store;

  setUpAll(() async {
    store = MMKVCacheStore.fromMMKV(MMKVFake());
  });

  setUp(() async {
    await store.clean();
  });

  tearDownAll(() async {
    await store.close();
  });

  commonStoreTests(() => store, persistent: false);
}
