import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/routes.dart';
import '../../core/util/format.dart';
import '../../core/util/fuzzy.dart';
import '../../design/design.dart';
import '../../github/github_state.dart';
import '../../github/models.dart';
import '../changes/changes_state.dart';

/// Compact chip showing the active repo/branch; tap to switch.
class WorkspaceChip extends ConsumerWidget {
  const WorkspaceChip({super.key, this.expanded = false});

  final bool expanded;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ws = ref.watch(workspaceProvider);
    final p = context.palette;
    return Panel(
      padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: 10),
      radius: Radii.md,
      onTap: () => showWorkspacePicker(context),
      child: Row(
        children: [
          Icon(Icons.folder_rounded, size: 18, color: p.accent),
          const SizedBox(width: Space.sm),
          Expanded(
            child: ws == null
                ? Text('Choose a repository', style: TextStyle(color: p.textMuted))
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(ws.repo.ref.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600)),
                      Text(
                        '${ws.repo.ref.owner} · ${ws.branch}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: p.textMuted),
                      ),
                    ],
                  ),
          ),
          Icon(Icons.unfold_more_rounded, size: 18, color: p.textFaint),
        ],
      ),
    );
  }
}

Future<void> showWorkspacePicker(BuildContext context) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  constraints: const BoxConstraints(maxWidth: 640),
  builder: (_) => const _WorkspacePicker(),
);

class _WorkspacePicker extends ConsumerStatefulWidget {
  const _WorkspacePicker();

  @override
  ConsumerState<_WorkspacePicker> createState() => _WorkspacePickerState();
}

class _WorkspacePickerState extends ConsumerState<_WorkspacePicker> {
  String _query = '';
  Repo? _branchesFor;

  Future<void> _select(Repo repo, String branch) async {
    final staged = ref.read(stagedCountProvider);
    final ws = ref.read(workspaceProvider);
    if (staged > 0 && (ws?.ref != repo.ref || ws?.branch != branch)) {
      final ok = await confirm(
        context,
        title: 'Switch workspace?',
        message: 'You have $staged staged file(s) on ${ws!.ref.fullName}@${ws.branch}. They stay saved there and come back when you return.',
        confirmLabel: 'Switch',
      );
      if (!ok) return;
    }
    await ref.read(workspaceProvider.notifier).select(repo, branch: branch);
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final session = ref.watch(githubSessionProvider);
    if (session.value == null) {
      return SizedBox(
        height: 320,
        child: EmptyState(
          icon: Icons.link_rounded,
          title: 'Connect GitHub',
          message: 'Sign in to pick a repository to work on.',
          action: FilledButton(
            onPressed: () {
              Navigator.pop(context);
              context.push(Routes.settings);
            },
            child: const Text('Open settings'),
          ),
        ),
      );
    }

    final target = _branchesFor;
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.8,
      maxChildSize: 0.95,
      builder: (context, scroll) => target != null
          ? _BranchList(repo: target, scroll: scroll, onBack: () => setState(() => _branchesFor = null), onPick: (b) => _select(target, b))
          : Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(Space.lg, 0, Space.lg, Space.sm),
                  child: TextField(
                    autofocus: false,
                    decoration: const InputDecoration(prefixIcon: Icon(Icons.search_rounded), hintText: 'Search repositories'),
                    onChanged: (v) => setState(() => _query = v),
                  ),
                ),
                Expanded(
                  child: AsyncView(
                    value: ref.watch(reposProvider),
                    onRetry: () => ref.invalidate(reposProvider),
                    data: (repos) {
                      final ranked = fuzzyRank(_query, repos, (r) => r.ref.fullName);
                      final active = ref.watch(workspaceProvider)?.ref;
                      return ListView.builder(
                        controller: scroll,
                        padding: const EdgeInsets.symmetric(horizontal: Space.sm),
                        itemCount: ranked.length,
                        itemBuilder: (context, i) {
                          final r = ranked[i];
                          return ListTile(
                            selected: r.ref == active,
                            leading: Icon(r.isPrivate ? Icons.lock_rounded : Icons.folder_open_rounded, size: 20),
                            title: Text(r.ref.fullName),
                            subtitle: Text(
                              [if (r.language != null) r.language!, 'pushed ${timeAgo(r.pushedAt)}'].join(' · '),
                              style: TextStyle(color: context.palette.textMuted),
                            ),
                            trailing: IconButton(
                              tooltip: 'Choose branch',
                              icon: const Icon(Icons.alt_route_rounded, size: 20),
                              onPressed: () => setState(() => _branchesFor = r),
                            ),
                            onTap: () => _select(r, r.defaultBranch),
                          );
                        },
                      );
                    },
                  ),
                ),
              ],
            ),
    );
  }
}

class _BranchList extends ConsumerWidget {
  const _BranchList({required this.repo, required this.scroll, required this.onBack, required this.onPick});

  final Repo repo;
  final ScrollController scroll;
  final VoidCallback onBack;
  final ValueChanged<String> onPick;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Column(
      children: [
        ListTile(
          leading: IconButton(onPressed: onBack, icon: const Icon(Icons.arrow_back_rounded)),
          title: Text(repo.ref.fullName, style: context.text.titleMedium),
          subtitle: const Text('Choose a branch'),
        ),
        Expanded(
          child: AsyncView(
            value: ref.watch(branchesProvider(repo.ref)),
            data: (branches) => ListView(
              controller: scroll,
              children: [
                for (final b in branches)
                  ListTile(
                    leading: const Icon(Icons.alt_route_rounded, size: 18),
                    title: Text(b),
                    trailing: b == repo.defaultBranch ? const Pill('default') : null,
                    onTap: () => onPick(b),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
