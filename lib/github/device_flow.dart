import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../core/net/api_error.dart';

class DeviceCode {
  const DeviceCode({
    required this.deviceCode,
    required this.userCode,
    required this.verificationUri,
    required this.expiresIn,
    required this.interval,
  });

  final String deviceCode;
  final String userCode;
  final Uri verificationUri;
  final Duration expiresIn;
  final Duration interval;
}

/// GitHub OAuth device flow: show a code, the user approves on github.com.
class GitHubDeviceFlow {
  GitHubDeviceFlow(this.clientId, {http.Client? httpClient})
    : _http = httpClient ?? http.Client();

  final String clientId;
  final http.Client _http;

  static const scopes = 'repo read:user workflow notifications';

  Future<DeviceCode> start() async {
    final data = await _post('https://github.com/login/device/code', {
      'client_id': clientId,
      'scope': scopes,
    });
    final uri = '${data['verification_uri'] ?? ''}';
    if (uri.isEmpty || data['device_code'] == null) {
      throw const ApiError('GitHub returned an incomplete sign-in response.');
    }
    return DeviceCode(
      deviceCode: '${data['device_code']}',
      userCode: '${data['user_code']}',
      verificationUri: Uri.parse(uri),
      expiresIn: Duration(seconds: (data['expires_in'] as num?)?.toInt() ?? 900),
      interval: Duration(seconds: (data['interval'] as num?)?.toInt() ?? 5),
    );
  }

  /// Polls until the user approves; returns the access token.
  Future<String> poll(DeviceCode code, {bool Function()? cancelled}) async {
    final deadline = DateTime.now().add(code.expiresIn);
    var wait = code.interval;
    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(wait);
      if (cancelled?.call() ?? false) throw const ApiError('Sign-in cancelled.');
      final data = await _post('https://github.com/login/oauth/access_token', {
        'client_id': clientId,
        'device_code': code.deviceCode,
        'grant_type': 'urn:ietf:params:oauth:grant-type:device_code',
      });
      final token = '${data['access_token'] ?? ''}';
      if (token.isNotEmpty) return token;
      switch ('${data['error'] ?? ''}') {
        case 'authorization_pending':
          continue;
        case 'slow_down':
          wait += const Duration(seconds: 5);
        case 'access_denied':
          throw const ApiError('Sign-in was declined on GitHub.');
        case 'expired_token':
          throw const ApiError('The code expired — start again.');
        default:
          throw ApiError('${data['error_description'] ?? data['error'] ?? 'Sign-in failed.'}');
      }
    }
    throw const ApiError('Sign-in timed out.');
  }

  Future<Map<String, Object?>> _post(String url, Map<String, String> body) async {
    final res = await _http.post(
      Uri.parse(url),
      headers: const {'Accept': 'application/json'},
      body: body,
    );
    if (res.statusCode != 200) {
      throw ApiError.fromResponse(res.statusCode, res.body, service: 'GitHub');
    }
    final json = jsonDecode(res.body);
    return json is Map ? json.cast<String, Object?>() : const {};
  }
}
