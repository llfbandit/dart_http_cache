import 'package:http/http.dart' as http;
import 'package:http_cache_client/src/model/http_base_request.dart';
import 'package:http_cache_core/http_cache_core.dart';
import 'package:test/test.dart';

void main() {
  test('headerValuesAsList returns null when no header value', () {
    final inner = http.Request('GET', Uri.parse('https://ok.org'));

    final request = HttpBaseRequest(inner);

    expect(request.headers[cacheControlHeader], isNull);
  });

  test('headerValuesAsList simple', () {
    final inner = http.Request('GET', Uri.parse('https://ok.org'));
    inner.headers.addAll({cacheControlHeader: 'no-store'});

    final request = HttpBaseRequest(inner);

    final values = request.headers[cacheControlHeader];
    expect(values, equals('no-store'));
  });

  test('headerValuesAsList set-cookie', () {
    final inner = http.Request('GET', Uri.parse('https://ok.org'));
    inner.headers.addAll({
      'set-cookie':
          'id=a3fWa; Max-Age=2592000; Expires=Wed, 21 Oct 2015 07:28:00 GMT',
    });

    final request = HttpBaseRequest(inner);

    final values = request.headers['set-cookie'];
    expect(values, isNotNull);
    expect(
      values,
      equals(
        'id=a3fWa; Max-Age=2592000; Expires=Wed, 21 Oct 2015 07:28:00 GMT',
      ),
    );
    expect(
      values,
      equals(
        'id=a3fWa; Max-Age=2592000; Expires=Wed, 21 Oct 2015 07:28:00 GMT',
      ),
    );
  });

  test('headerValuesAsList set-cookie', () {
    final inner = http.Request('GET', Uri.parse('https://ok.org'));
    inner.headers.addAll({
      cacheControlHeader: 'no-cache, private,max-age=3600',
    });

    final request = HttpBaseRequest(inner);

    final values = request.headers[cacheControlHeader];
    expect(values, equals('no-cache, private,max-age=3600'));
  });

  test('setHeader null value', () {
    final inner = http.Request('GET', Uri.parse('https://ok.org'));
    inner.headers.addAll({
      cacheControlHeader: 'no-cache, private,max-age=3600',
    });

    final request = HttpBaseRequest(inner);

    var values = request.headers[cacheControlHeader];
    expect(values, isNotNull);

    request.setHeader(cacheControlHeader, null);
    values = request.headers[cacheControlHeader];
    expect(values, isNull);
  });

  test('setHeader assign value', () {
    final inner = http.Request('GET', Uri.parse('https://ok.org'));
    inner.headers.addAll({
      cacheControlHeader: 'no-cache, private,max-age=3600',
    });

    final request = HttpBaseRequest(inner);

    var values = request.headers[cacheControlHeader];
    expect(values, equals('no-cache, private,max-age=3600'));

    request.setHeader(cacheControlHeader, 'no-store');
    values = request.headers[cacheControlHeader];
    expect(values, equals('no-store'));
  });
}
