import 'dart:async';
import 'dart:convert';
import 'dart:io';

class InstagramHttpResponse {
  const InstagramHttpResponse(this.status, this.data, this.retryAfter);
  final int status;
  final Map<String, dynamic> data;
  final String? retryAfter;

  bool get ok => status >= 200 && status < 300 && !data.containsKey('error');
  int? get graphCode => switch (data['error']) {
    {'code': final int code} => code,
    _ => null,
  };
  bool get needsAuthorization =>
      status == 401 ||
      status == 403 ||
      const {10, 102, 190, 200, 294}.contains(graphCode);
  bool get transient =>
      status == 429 ||
      status >= 500 ||
      const {4, 17, 32, 613}.contains(graphCode);
}

Future<InstagramHttpResponse> instagramRequest(
  HttpClient client,
  String method,
  Uri uri,
  Duration timeout, {
  String? authorization,
  Map<String, Object>? json,
  File? file,
  int? size,
}) async {
  final request = await client.openUrl(method, uri).timeout(timeout);
  request.followRedirects = false;
  if (authorization != null) {
    request.headers.set(HttpHeaders.authorizationHeader, authorization);
  }
  if (json != null) {
    final body = utf8.encode(jsonEncode(json));
    request.headers.contentType = ContentType.json;
    request.contentLength = body.length;
    request.add(body);
  }
  if (file != null) {
    request.headers.contentType = ContentType.binary;
    request.headers.set('offset', '0');
    request.headers.set('file_size', size!);
    request.contentLength = size;
    // Bound stalled writes separately from the short Graph request deadline.
    await request
        .addStream(file.openRead())
        .timeout(const Duration(minutes: 15));
  }
  final response = await request.close().timeout(timeout);
  var length = 0;
  final body = StringBuffer();
  await for (final chunk
      in response
          .map((bytes) {
            length += bytes.length;
            if (length > 128 * 1024) {
              throw const FormatException('Response too large');
            }
            return bytes;
          })
          .transform(utf8.decoder)
          .timeout(timeout)) {
    body.write(chunk);
  }
  Map<String, dynamic> data = const {};
  try {
    final decoded = jsonDecode(body.toString());
    if (decoded is Map<String, dynamic>) data = decoded;
  } on FormatException {
    // HTTP errors may have no JSON body. Preserve the status and Retry-After.
  }
  return InstagramHttpResponse(
    response.statusCode,
    data,
    response.headers.value(HttpHeaders.retryAfterHeader),
  );
}
