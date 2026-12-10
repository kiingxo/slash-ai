import '../github/models.dart';

/// Typed route locations, so features link to each other without string
/// typos.
abstract final class Routes {
  static const home = '/';
  static const agent = '/agent';
  static String agentSession(String id) => '/agent/$id';
  static const code = '/code';
  static String codeFile(String path) => '/code?path=${Uri.encodeQueryComponent(path)}';
  static const pulls = '/pulls';
  static String pull(RepoRef repo, int number) => '/pulls/${repo.owner}/${repo.name}/$number';
  static const issues = '/issues';
  static String issue(RepoRef repo, int number) => '/issues/${repo.owner}/${repo.name}/$number';
  static const actions = '/actions';
  static String run(RepoRef repo, int runId) => '/actions/${repo.owner}/${repo.name}/$runId';
  static const ops = '/ops';
  static String server(String id) => '/ops/$id';
  static String terminal(String id) => '/ops/$id/terminal';
  static String logs(String id, {required String kind, required String name}) =>
      '/ops/$id/logs?kind=$kind&name=${Uri.encodeQueryComponent(name)}';
  static const insights = '/insights';
  static const changes = '/changes';
  static const settings = '/settings';
  static const onboarding = '/welcome';
}
