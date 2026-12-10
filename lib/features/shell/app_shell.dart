import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:re_editor/re_editor.dart';
import 'package:go_router/go_router.dart';

import '../../app/router.dart';
import '../../app/routes.dart';
import '../../commands/palette.dart';
import '../../design/design.dart';
import '../../github/github_state.dart';
import '../../ops/models.dart';
import '../../ops/ops_state.dart';
import '../changes/changes_state.dart';
import 'workspace_picker.dart';

/// Adaptive frame around every module: sidebar on wide screens, bottom bar
/// on phones, global shortcuts everywhere.
class AppShell extends ConsumerStatefulWidget {
  const AppShell({super.key, required this.shell});

  final StatefulNavigationShell shell;

  @override
  ConsumerState<AppShell> createState() => _AppShellState();
}

class _AppShellState extends ConsumerState<AppShell> {
  /// Bottom-bar slots on phones; the rest live under "More".
  static const _primary = [0, 1, 2, 6];

  @override
  void initState() {
    super.initState();
    ref.read(hostKeyPromptProvider).handler = _confirmHostKey;
  }

  Future<bool> _confirmHostKey(ServerProfile server, String fingerprint) async {
    if (!mounted) return false;
    return confirm(
      context,
      title: 'Trust ${server.host}?',
      message: 'First connection to this server. Its host key fingerprint is:\n\n$fingerprint\n\n'
          'If it matches what your provider shows, trust it. Slash will refuse to connect if it ever changes.',
      confirmLabel: 'Trust & connect',
    );
  }

  void _go(int index) => widget.shell.goBranch(index, initialLocation: index == widget.shell.currentIndex);

  bool _typing() {
    final focus = FocusManager.instance.primaryFocus;
    final ctx = focus?.context;
    if (ctx == null) return false;
    return ctx.widget is EditableText ||
        ctx.findAncestorWidgetOfExactType<EditableText>() != null ||
        ctx.findAncestorWidgetOfExactType<CodeEditor>() != null;
  }

  @override
  Widget build(BuildContext context) {
    final wide = !context.isCompact;
    final body = wide
        ? Row(
            children: [
              _Sidebar(current: widget.shell.currentIndex, onSelect: _go),
              VerticalDivider(width: 1, color: context.palette.border),
              Expanded(child: widget.shell),
            ],
          )
        : widget.shell;

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyK, meta: true): () => showCommandPalette(context),
        const SingleActivator(LogicalKeyboardKey.keyK, control: true): () => showCommandPalette(context),
        const CharacterActivator('/'): () {
          if (!_typing()) showCommandPalette(context, initial: '/');
        },
        for (var i = 0; i < shellDestinations.length && i < 9; i++)
          SingleActivator(LogicalKeyboardKey(LogicalKeyboardKey.digit1.keyId + i), meta: true): () => _go(i),
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
          body: body,
          bottomNavigationBar: wide ? null : _BottomBar(current: widget.shell.currentIndex, primary: _primary, onSelect: _go),
        ),
      ),
    );
  }
}

class _Sidebar extends ConsumerWidget {
  const _Sidebar({required this.current, required this.onSelect});

  final int current;
  final ValueChanged<int> onSelect;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    final staged = ref.watch(stagedCountProvider);
    final user = ref.watch(githubSessionProvider).value?.user;
    final narrow = !context.isExpanded;

    Widget item(int i) {
      final d = shellDestinations[i];
      final selected = i == current;
      final tile = Material(
        color: selected ? p.accentSoft : Colors.transparent,
        borderRadius: const BorderRadius.all(Radii.md),
        child: InkWell(
          borderRadius: const BorderRadius.all(Radii.md),
          onTap: () => onSelect(i),
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: narrow ? 0 : Space.md, vertical: 9),
            child: Row(
              mainAxisAlignment: narrow ? MainAxisAlignment.center : MainAxisAlignment.start,
              children: [
                Icon(selected ? d.selected : d.icon, size: 19, color: selected ? p.accent : p.textMuted),
                if (!narrow) ...[
                  const SizedBox(width: Space.md),
                  Expanded(
                    child: Text(
                      d.label,
                      style: TextStyle(
                        color: selected ? p.text : p.textMuted,
                        fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                      ),
                    ),
                  ),
                  if (i < 9) Text('⌘${i + 1}', style: TextStyle(fontSize: 11, color: p.textFaint)),
                ],
              ],
            ),
          ),
        ),
      );
      return Padding(
        padding: const EdgeInsets.only(bottom: 2),
        child: narrow ? Tooltip(message: d.label, child: tile) : tile,
      );
    }

    return Container(
      width: narrow ? 72 : 248,
      color: p.surface,
      child: SafeArea(
        right: false,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: narrow ? Space.sm : Space.md, vertical: Space.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(Space.xs, Space.xs, Space.xs, Space.lg),
                child: Row(
                  mainAxisAlignment: narrow ? MainAxisAlignment.center : MainAxisAlignment.start,
                  children: [
                    ClipRRect(
                      borderRadius: const BorderRadius.all(Radii.sm),
                      child: Image.asset('assets/slash.png', width: 28, height: 28),
                    ),
                    if (!narrow) ...[
                      const SizedBox(width: Space.sm),
                      Text('slash', style: context.text.titleMedium?.copyWith(fontWeight: FontWeight.w700, letterSpacing: -0.4)),
                      const SizedBox(width: 6),
                      const Pill('2.0', tone: Tone.accent),
                    ],
                  ],
                ),
              ),
              if (!narrow) ...[
                _SearchBox(),
                const SizedBox(height: Space.md),
                const WorkspaceChip(),
                const SizedBox(height: Space.lg),
              ] else ...[
                IconButton(
                  tooltip: 'Commands (⌘K)',
                  onPressed: () => showCommandPalette(context),
                  icon: Icon(Icons.search_rounded, color: p.textMuted),
                ),
                const SizedBox(height: Space.sm),
              ],
              for (var i = 0; i < shellDestinations.length; i++) item(i),
              const Spacer(),
              if (staged > 0)
                Padding(
                  padding: const EdgeInsets.only(bottom: Space.sm),
                  child: narrow
                      ? IconButton(
                          tooltip: '$staged staged',
                          onPressed: () => context.push(Routes.changes),
                          icon: Badge(label: Text('$staged'), child: Icon(Icons.rocket_launch_rounded, color: p.accent)),
                        )
                      : FilledButton.icon(
                          onPressed: () => context.push(Routes.changes),
                          icon: const Icon(Icons.rocket_launch_rounded, size: 18),
                          label: Text('Ship $staged change${staged == 1 ? '' : 's'}'),
                        ),
                ),
              Material(
                color: Colors.transparent,
                child: ListTile(
                  contentPadding: EdgeInsets.symmetric(horizontal: narrow ? 0 : Space.sm),
                  onTap: () => context.push(Routes.settings),
                  leading: narrow ? null : Avatar(url: user?.avatarUrl, name: user?.login ?? '?', size: 26),
                  title: narrow
                      ? Icon(Icons.tune_rounded, color: p.textMuted)
                      : Text(user?.login ?? 'Settings', maxLines: 1, overflow: TextOverflow.ellipsis),
                  trailing: narrow ? null : Icon(Icons.tune_rounded, size: 18, color: p.textFaint),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SearchBox extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Material(
      color: p.canvas,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.all(Radii.md),
        side: BorderSide(color: p.border),
      ),
      child: InkWell(
        borderRadius: const BorderRadius.all(Radii.md),
        onTap: () => showCommandPalette(context),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: 10),
          child: Row(
            children: [
              Text('/', style: TextStyle(color: p.accent, fontWeight: FontWeight.w800)),
              const SizedBox(width: Space.sm),
              Expanded(child: Text('Run a command…', style: TextStyle(color: p.textFaint))),
              const Kbd('⌘K'),
            ],
          ),
        ),
      ),
    );
  }
}

class _BottomBar extends ConsumerWidget {
  const _BottomBar({required this.current, required this.primary, required this.onSelect});

  final int current;
  final List<int> primary;
  final ValueChanged<int> onSelect;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final inMore = !primary.contains(current);
    final selectedIndex = inMore ? primary.length : primary.indexOf(current);
    return NavigationBar(
      selectedIndex: selectedIndex,
      labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
      onDestinationSelected: (i) {
        if (i < primary.length) {
          onSelect(primary[i]);
        } else {
          _showMore(context);
        }
      },
      destinations: [
        for (final i in primary)
          NavigationDestination(
            icon: Icon(shellDestinations[i].icon),
            selectedIcon: Icon(shellDestinations[i].selected),
            label: shellDestinations[i].label == 'Pull requests' ? 'PRs' : shellDestinations[i].label,
          ),
        const NavigationDestination(icon: Icon(Icons.grid_view_rounded), label: 'More'),
      ],
    );
  }

  void _showMore(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      builder: (sheet) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(Space.md, 0, Space.md, Space.md),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const WorkspaceChip(),
              const SizedBox(height: Space.sm),
              for (var i = 0; i < shellDestinations.length; i++)
                if (!primary.contains(i))
                  ListTile(
                    leading: Icon(shellDestinations[i].icon),
                    title: Text(shellDestinations[i].label),
                    selected: i == current,
                    onTap: () {
                      Navigator.pop(sheet);
                      onSelect(i);
                    },
                  ),
              ListTile(
                leading: const Icon(Icons.tune_rounded),
                title: const Text('Settings'),
                onTap: () {
                  Navigator.pop(sheet);
                  context.push(Routes.settings);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}
