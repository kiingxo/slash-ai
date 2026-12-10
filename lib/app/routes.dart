import '../github/models.dart';

/// Typed route locations, so features link to each other without string
/// typos.
abstract final class Routes {
  static const home = '/';
  static const agent = '/agent';
  static String agentSession(String id) => '/agent/$id';
  static String delegate({String? server, String? agent}) => Uri(
    path: '/agent/delegate',
    queryParameters: {'server': ?server, 'agent': ?agent},
  ).toString();
  static String delegateRun(String id) => '/agent/delegate/$id';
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
  static const alerts = '/ops/alerts';
  static const fleetRun = '/ops/run';
  static const uptime = '/ops/uptime';
  static String sentinel(String serverId) => '/ops/sentinel/$serverId';
  static const handoff = '/ops/handoff';
  static String audit({String? server}) => server == null ? '/ops/audit' : '/ops/audit?server=${Uri.encodeQueryComponent(server)}';
  static String serverAlerts(String id) => '/ops/alerts?server=${Uri.encodeQueryComponent(id)}';
  static String terminal(String id) => '/ops/$id/terminal';
  static String logs(String id, {required String kind, required String name}) =>
      '/ops/$id/logs?kind=$kind&name=${Uri.encodeQueryComponent(name)}';
  static const insights = '/insights';
  static const kit = '/kit';
  static String kitTool(String id, {String? input}) => input == null ? '/kit/$id' : '/kit/$id?q=${Uri.encodeQueryComponent(input)}';
  static const changes = '/changes';
  static const workspace = '/workspace';
  static const settings = '/settings';
  static const onboarding = '/welcome';
}
