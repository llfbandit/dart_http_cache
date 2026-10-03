import 'package:dio/dio.dart';
import 'package:dio_cache_interceptor/src/extension/response_extension.dart';
import 'package:test/test.dart';

void main() {
  Response resp(String disposition) => Response(
    requestOptions: RequestOptions(path: 'https://foo.com'),
    headers: Headers.fromMap({
      'content-disposition': [disposition],
    }),
  );

  test('isAttachment ignores "attachment" in disposition parameters', () {
    expect(
      resp('inline; filename="attachment-guide.pdf"').isAttachment(),
      isFalse,
    );
    expect(resp('Attachment; filename="guide.pdf"').isAttachment(), isTrue);
  });
}
