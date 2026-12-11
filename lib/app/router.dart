import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../core/storage/prefs.dart';
import '../features/kit/kit_page.dart';
import '../features/kit/kit_tool_page.dart';
import '../features/ops/audit_page.dart';
import '../features/ops/handoff_page.dart';
import '../features/ops/sentinel_page.dart';
import '../features/ops/uptime_page.dart';
import '../features/agent/delegate_page.dart';
import '../features/ops/fleet_run_page.dart';
import '../features/workspace/workspace_page.dart';
import '../features/actions/actions_page.dart';
import '../features/agent/agent_page.dart';
import '../features/changes/changes_page.dart';
import '../features/code/code_page.dart';
import '../features/home/home_page.dart';
import '../features/insights/insights_page.dart';
import '../features/issues/issues_page.dart';
import '../features/onboarding/onboarding_page.dart';
import '../features/ops/ops_page.dart';
import '../features/pulls/pulls_page.dart';
import '../features/settings/settings_page.dart';
import '../features/shell/app_shell.dart';
import '../github/models.dart';
import 'routes.dart';

final _rootKey = GlobalKey<NavigatorState>(debugLabel: 'root');

RepoRef _repo(GoRouterState s) => RepoRef(s.pathParameters['owner']!, s.pathParameters['repo']!);

int _int(GoRouterState s, String key) => int.tryParse(s.pathParameters[key] ?? '') ?? 0;

StatefulShellBranch _branch(String path, Widget Function(GoRouterState) page, [List<RouteBase> routes = const []]) =>
    StatefulShellBranch(
      routes: [
        GoRoute(
          path: path,
          pageBuilder: (context, state) => NoTransitionPage(child: page(state)),
          routes: routes,
        ),
      ],
    );

final routerProvider = Provider<GoRouter>((ref) {
  final prefs = ref.read(prefsProvider);
  return GoRouter(
    navigatorKey: _rootKey,
    initialLocation: (prefs.flag(PrefKeys.onboarded) ?? false) ? Routes.home : Routes.onboarding,
    routes: [
      GoRoute(path: Routes.onboarding, builder: (_, _) => const OnboardingPage()),
      GoRoute(
        path: Routes.settings,
        parentNavigatorKey: _rootKey,
        builder: (_, _) => const SettingsPage(),
      ),
      GoRoute(
        path: Routes.changes,
        parentNavigatorKey: _rootKey,
        builder: (_, _) => const ChangesPage(),
      ),
      GoRoute(
        path: Routes.workspace,
        parentNavigatorKey: _rootKey,
        builder: (_, _) => const WorkspacePage(),
      ),
      StatefulShellRoute.indexedStack(
        builder: (context, state, shell) => AppShell(shell: shell),
        branches: [
          _branch(Routes.home, (_) => const HomePage()),
          _branch(Routes.agent, (_) => const AgentHubPage(), [
            GoRoute(
              path: 'delegate',
              builder: (_, s) => DelegatePage(serverId: s.uri.queryParameters['server'], agent: s.uri.queryParameters['agent']),
              routes: [GoRoute(path: ':run', builder: (_, s) => DelegatePage(runId: s.pathParameters['run']))],
            ),
            GoRoute(path: ':id', builder: (_, s) => AgentChatPage(sessionId: s.pathParameters['id']!)),
          ]),
          _branch(Routes.code, (s) => CodePage(initialPath: s.uri.queryParameters['path'])),
          _branch(Routes.pulls, (_) => const PullsPage(), [
            GoRoute(
              path: ':owner/:repo/:number',
              builder: (_, s) => PullDetailPage(
                repo: _repo(s),
                number: _int(s, 'number'),
                autoReview: s.uri.queryParameters['review'] == '1',
              ),
            ),
          ]),
          _branch(Routes.issues, (_) => const IssuesPage(), [
            GoRoute(
              path: ':owner/:repo/:number',
              builder: (_, s) => IssueDetailPage(repo: _repo(s), number: _int(s, 'number')),
            ),
          ]),
          _branch(Routes.actions, (_) => const ActionsPage(), [
            GoRoute(
              path: ':owner/:repo/:runId',
              builder: (_, s) => RunDetailPage(
                repo: _repo(s),
                runId: _int(s, 'runId'),
                autoDiagnose: s.uri.queryParameters['diagnose'] == '1',
              ),
            ),
          ]),
          _branch(Routes.ops, (_) => const OpsPage(), [
            GoRoute(path: 'alerts', builder: (_, s) => AlertsPage(serverId: s.uri.queryParameters['server'])),
            GoRoute(path: 'run', builder: (_, _) => const FleetRunPage()),
            GoRoute(path: 'uptime', builder: (_, _) => const UptimePage()),
            GoRoute(path: 'sentinel/:id', builder: (_, s) => SentinelPage(serverId: s.pathParameters['id']!)),
            GoRoute(path: 'handoff', builder: (_, _) => const HandoffPage()),
            GoRoute(path: 'audit', builder: (_, s) => AuditPage(serverId: s.uri.queryParameters['server'])),
            GoRoute(
              path: ':serverId',
              builder: (_, s) => ServerPage(serverId: s.pathParameters['serverId']!),
              routes: [
                GoRoute(
                  path: 'terminal',
                  parentNavigatorKey: _rootKey,
                  builder: (_, s) => TerminalPage(serverId: s.pathParameters['serverId']!),
                ),
                GoRoute(
                  path: 'logs',
                  builder: (_, s) => LogsPage(
                    serverId: s.pathParameters['serverId']!,
                    kind: s.uri.queryParameters['kind'] ?? 'container',
                    name: s.uri.queryParameters['name'] ?? '',
                  ),
                ),
              ],
            ),
          ]),
          _branch(Routes.insights, (_) => const InsightsPage()),
          _branch(Routes.kit, (_) => const KitPage(), [
            GoRoute(path: ':tool', builder: (_, s) => KitToolPage(toolId: s.pathParameters['tool']!, input: s.uri.queryParameters['q'])),
          ]),
        ],
      ),
    ],
  );
});

/// Destinations in the order of the shell branches above.
const shellDestinations = <({String label, IconData icon, IconData selected, String path})>[
  (label: 'Today', icon: Icons.space_dashboard_outlined, selected: Icons.space_dashboard_rounded, path: Routes.home),
  (label: 'Agent', icon: Icons.auto_awesome_outlined, selected: Icons.auto_awesome_rounded, path: Routes.agent),
  (label: 'Code', icon: Icons.code_rounded, selected: Icons.code_rounded, path: Routes.code),
  (label: 'Pull requests', icon: Icons.merge_type_rounded, selected: Icons.merge_type_rounded, path: Routes.pulls),
  (label: 'Issues', icon: Icons.adjust_rounded, selected: Icons.adjust_rounded, path: Routes.issues),
  (label: 'CI', icon: Icons.play_circle_outline_rounded, selected: Icons.play_circle_rounded, path: Routes.actions),
  (label: 'Servers', icon: Icons.dns_outlined, selected: Icons.dns_rounded, path: Routes.ops),
  (label: 'Insights', icon: Icons.insights_outlined, selected: Icons.insights_rounded, path: Routes.insights),
  (label: 'Kit', icon: Icons.handyman_outlined, selected: Icons.handyman_rounded, path: Routes.kit),
];

/// Branch indexes in the order menus show them: servers first, the agent last.
const shellNavOrder = [0, 6, 8, 2, 3, 4, 5, 7, 1];
