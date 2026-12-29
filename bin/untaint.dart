import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:shelf/shelf.dart';

const _maxFileSize = 2 * 1000 * 1000; // 2 MB
const _maxRedirects = 5;
const _requestTimeout = Duration(seconds: 10);

/// Uses the "url" query parameter from the request to fetch an external
/// image from another website.
Future<Response> untaint(Request req) async {
  final url = req.url.queryParameters['url'];

  if (url == null) {
    return Response.badRequest(body: 'The "url" parameter is required.');
  }

  final uri = Uri.tryParse(url);
  if (uri == null || !uri.isHttpUrl) {
    return Response.badRequest(
        body: 'Only public HTTP(S) image URLs are allowed.');
  }

  try {
    final fetched = await _fetchWithRedirects(uri);
    if (fetched.response.contentLength > _maxFileSize) {
      fetched.client.close(force: true);
      return Response(413, body: 'Image is too large.');
    }

    return await _buildResponseFromByteStream(fetched.response, fetched.client);
  } on _BlockedTarget {
    return Response.forbidden('Only public HTTP(S) image URLs are allowed.');
  } on FormatException {
    return Response.badRequest(body: 'Invalid image redirect URL.');
  } on SocketException {
    return Response(502, body: 'Unable to resolve or fetch image host.');
  } catch (_) {
    return Response(502, body: 'Unable to fetch image.');
  }
}

Future<_FetchedResponse> _fetchWithRedirects(Uri uri) async {
  for (var redirects = 0;; redirects++) {
    final address = await _resolvePublicAddress(uri);
    final client = _createPinnedClient(uri, address);
    final response = await _sendRequest(client, uri);
    final location = response.headers.value(HttpHeaders.locationHeader);

    if (!response.statusCode.isRedirect || location == null) {
      return _FetchedResponse(response, client);
    }

    client.close(force: true);
    if (redirects >= _maxRedirects) throw const _TooManyRedirects();

    uri = uri.resolve(location);
    if (!uri.isHttpUrl) throw const _BlockedTarget();
  }
}

Future<InternetAddress> _resolvePublicAddress(Uri uri) async {
  final addresses = await InternetAddress.lookup(uri.host);

  if (addresses.isEmpty || addresses.any((address) => !address.isPublic)) {
    throw const _BlockedTarget();
  }
  return addresses.first;
}

Future<HttpClientResponse> _sendRequest(HttpClient client, Uri uri) async {
  var keepClientOpen = false;
  try {
    final request = await client.getUrl(uri);
    request.followRedirects = false;
    final response = await request.close();
    keepClientOpen = true;
    return response;
  } finally {
    if (!keepClientOpen) client.close(force: true);
  }
}

/// Returns a client whose connections are pinned to the validated address to
/// prevent DNS rebinding.
HttpClient _createPinnedClient(Uri uri, InternetAddress address) {
  final client = HttpClient()
    ..connectionTimeout = _requestTimeout
    ..findProxy = (_) => 'DIRECT';

  client.connectionFactory = (requestUri, proxyHost, proxyPort) async {
    if (proxyHost != null ||
        proxyPort != null ||
        requestUri.scheme != uri.scheme ||
        requestUri.host.toLowerCase() != uri.host.toLowerCase() ||
        requestUri.port != uri.port) {
      throw const HttpException('Unexpected outbound connection target.');
    }

    final connection = await Socket.startConnect(address, uri.port);
    final socket = connection.socket.then<Socket>((socket) {
      if (uri.scheme == 'https') {
        return SecureSocket.secure(socket, host: uri.host);
      }
      return socket;
    });
    return ConnectionTask.fromSocket<Socket>(socket, connection.cancel);
  };

  return client;
}

Future<Response> _buildResponseFromByteStream(
    HttpClientResponse response, HttpClient client) async {
  final image = BytesBuilder(copy: false);
  var size = 0;
  var isTooLarge = false;
  var isComplete = false;

  try {
    await for (final chunk in response) {
      size += chunk.length;
      if (size > _maxFileSize) {
        isTooLarge = true;
        break;
      }
      image.add(chunk);
    }
    isComplete = !isTooLarge;
  } finally {
    client.close(force: !isComplete);
  }

  if (isTooLarge) return Response(413, body: 'Image is too large.');

  return Response.ok(image.takeBytes(), headers: {
    'Content-Type': '${response.headers.contentType}',
  });
}

extension on Uri {
  bool get isHttpUrl =>
      (scheme == 'http' || scheme == 'https') &&
      host.isNotEmpty &&
      userInfo.isEmpty &&
      !host.contains('%') &&
      InternetAddress.tryParse(host) == null &&
      port > 0 &&
      port <= 65535;
}

extension on int {
  bool get isRedirect =>
      this == HttpStatus.movedPermanently ||
      this == HttpStatus.found ||
      this == HttpStatus.seeOther ||
      this == HttpStatus.temporaryRedirect ||
      this == HttpStatus.permanentRedirect;
}

extension on InternetAddress {
  bool get isPublic {
    if (isLoopback || isLinkLocal || isMulticast) {
      return false;
    }

    if (type == InternetAddressType.IPv4) {
      return !isPrivateIpv4;
    }

    return (rawAddress[0] & 0xe0) == 0x20;
  }

  bool get isPrivateIpv4 {
    final bytes = rawAddress;
    final first = bytes[0];
    final second = bytes[1];

    return first == 0 ||
        first == 10 ||
        first >= 224 ||
        (first == 100 && second >= 64 && second <= 127) ||
        (first == 172 && second >= 16 && second <= 31) ||
        (first == 192 && second == 168);
  }
}

class _FetchedResponse {
  const _FetchedResponse(this.response, this.client);

  final HttpClientResponse response;
  final HttpClient client;
}

class _BlockedTarget implements Exception {
  const _BlockedTarget();
}

class _TooManyRedirects implements Exception {
  const _TooManyRedirects();
}
