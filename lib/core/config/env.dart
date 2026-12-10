/// Build-time configuration.
abstract final class Env {
  /// Client id of the Slash GitHub OAuth App, used for "Sign in with GitHub"
  /// (device flow). It is public by design: device flow needs no secret, so
  /// it ships in the app. A `--dart-define=GITHUB_OAUTH_CLIENT_ID=…` build
  /// flag overrides it.
  static const githubClientId = String.fromEnvironment('GITHUB_OAUTH_CLIENT_ID', defaultValue: _bundledGithubClientId);

  static bool get hasGithubClientId => githubClientId.trim().isNotEmpty;

  static const appName = '/slash';
  static const version = '2.0.0';
}

/// Filled in once the Slash OAuth App is registered on GitHub
/// (Settings → Developer settings → OAuth Apps, with "Enable Device Flow").
const _bundledGithubClientId = '';
