// BaseRequest/BaseResponse are adapter internals and clash with package:http.
export 'package:http_cache_core/http_cache_core.dart'
    hide BaseRequest, BaseResponse;

export 'src/cache/http_cache.dart' show CacheLookup, HttpCache;
export 'src/client/http_cache_client.dart';
