/// Build-time configuration, supplied with `--dart-define`.
abstract final class Env {
  /// OAuth App client id used for GitHub device-flow sign-in.
  static const githubClientId = String.fromEnvironment('GITHUB_OAUTH_CLIENT_ID');

  static bool get hasGithubClientId => githubClientId.trim().isNotEmpty;

  static const appName = '/slash';
  static const version = '2.0.0';
}
