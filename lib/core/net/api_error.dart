import 'dart:convert';

/// A failed call to a remote API, carrying a message fit to show users.
class ApiError implements Exception {
  const ApiError(this.message, {this.status, this.service});

  final String message;
  final int? status;
  final String? service;

  bool get isAuth => status == 401 || status == 403;
  bool get isNotFound => status == 404;
  bool get isRateLimited => status == 429;

  /// Builds an error from an HTTP response body, digging out the most useful
  /// message from the common JSON error shapes (GitHub, Anthropic, OpenAI).
  factory ApiError.fromResponse(int status, String body, {String? service}) {
    var message = '';
    try {
      final json = jsonDecode(body);
      if (json is Map<String, dynamic>) {
        final error = json['error'];
        if (error is Map<String, dynamic>) {
          message = '${error['message'] ?? ''}';
        } else if (error is String) {
          message = '${json['error_description'] ?? error}';
        }
        if (message.isEmpty) message = '${json['message'] ?? ''}';
      }
    } on FormatException {
      message = body.length > 200 ? '${body.substring(0, 200)}…' : body;
    }
    if (message.trim().isEmpty) message = _fallback(status);
    return ApiError(message.trim(), status: status, service: service);
  }

  static String _fallback(int status) => switch (status) {
    401 => 'Not authorised — check your credentials.',
    403 => 'Access denied.',
    404 => 'Not found.',
    429 => 'Rate limited — try again shortly.',
    >= 500 => 'The service is having trouble (HTTP $status).',
    _ => 'Request failed (HTTP $status).',
  };

  @override
  String toString() => service == null ? message : '$service: $message';
}
