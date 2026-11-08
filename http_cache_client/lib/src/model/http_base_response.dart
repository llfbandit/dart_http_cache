import 'package:http/http.dart' as http;
import 'package:http_cache_core/http_cache_core.dart';

/// http.BaseResponse adapter for http_cache_core.
///
/// Only status and headers are read, so a streamed response body stays
/// untouched.
class HttpBaseResponse extends BaseResponse {
  final http.BaseResponse response;
  final Uri? _requestUri;

  HttpBaseResponse(this.response, {Uri? requestUri}) : _requestUri = requestUri;

  // http builds it on each access: read once.
  @override
  late final Map<String, List<String>> headers = response.headersSplitValues;

  @override
  bool isAttachment() => _isAttachment();

  @override
  Uri get requestUri => _requestUri ?? response.request!.url;

  @override
  int? get statusCode => response.statusCode;

  /// Checks if disposition of the response is attachment.
  bool _isAttachment() {
    final disposition = headers['content-disposition'];

    if (disposition != null) {
      for (final value in disposition) {
        // Only the disposition type counts, not its parameters (e.g. filename).
        if (value.split(';').first.trim().toLowerCase() == 'attachment') {
          return true;
        }
      }
    }

    return false;
  }
}
