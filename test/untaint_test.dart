import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../bin/untaint.dart';

void main() {
  test('Rejects non-HTTP(S) URLs', () async {
    final response = await _request('file:///etc/passwd');

    expect(response.statusCode, equals(400));
  });

  test('Rejects URLs with credentials', () async {
    final response =
        await _request('http://user:password@example.com/image.png');

    expect(response.statusCode, equals(400));
  });

  test('Rejects IP-literal hosts', () async {
    for (final url in [
      'http://127.0.0.1/image.png',
      'http://8.8.8.8/image.png',
      'http://10.0.0.1/image.png',
      'http://[::1]/image.png',
    ]) {
      final response = await _request(url);

      expect(response.statusCode, equals(400), reason: url);
    }
  });

  test('Does not fetch hostnames resolving to loopback', () async {
    final response = await _request('http://localhost/image.png');

    expect(response.statusCode, equals(403));
  });
}

Future<Response> _request(String url) {
  final requestUrl = Uri(
    scheme: 'http',
    host: 'localhost',
    path: '/untaint',
    queryParameters: {'url': url},
  );
  return untaint(Request('GET', requestUrl));
}
