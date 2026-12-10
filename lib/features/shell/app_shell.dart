import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:re_editor/re_editor.dart';
import 'package:go_router/go_router.dart';

import '../agent/autopilot.dart';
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
      message:
          'First connection to this server. Its host key fingerprint is:\n\n$fingerprint\n\n'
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
    // Investigates new incidents in the background while the app is open.
    ref.watch(incidentAutopilotProvider);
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
          bottomNavigationBar: wide ? null : _BottomBar(current: widget.shell.currentIndex, onSelect: _go),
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
        color: selected ? p.raised : Colors.transparent,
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
                  if (i < 9) Text('⌘${i + 1}', style: SlashTheme.mono(size: 10.5, color: p.textFaint)),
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
      color: p.canvas,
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
                    const SlashMark(size: 26),
                    if (!narrow) ...[
                      const SizedBox(width: Space.sm),
                      Text(
                        'slash',
                        style: context.text.titleMedium?.copyWith(fontWeight: FontWeight.w700, letterSpacing: -0.4),
                      ),
                      const SizedBox(width: 6),
                      const Pill('2.0'),
                    ],
                  ],
                ),
              ),
              if (!narrow) ...[
                _SearchBox(),
                const SizedBox(height: Space.md),
                const WorkspaceChip(expanded: true),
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
                          icon: Badge(
                            label: Text('$staged'),
                            child: Icon(Icons.rocket_launch_rounded, color: p.accent),
                          ),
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
              Text(
                '/',
                style: TextStyle(color: p.accent, fontWeight: FontWeight.w800),
              ),
              const SizedBox(width: Space.sm),
              Expanded(
                child: Text('Run a command…', style: TextStyle(color: p.textFaint)),
              ),
              const Kbd('⌘K'),
            ],
          ),
        ),
      ),
    );
  }
}

/// Phone tab bar: four destinations around a raised command key.
class _BottomBar extends ConsumerWidget {
  const _BottomBar({required this.current, required this.onSelect});

  final int current;
  final ValueChanged<int> onSelect;

  /// Branch indexes shown as tabs: Today, Fleet | Agent, Kit. Code and the
  /// GitHub screens stay reachable from the palette and the sidebar.
  static const _left = [0, 6];
  static const _right = [1, 8];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.palette;
    Widget tab(int i) {
      final d = shellDestinations[i];
      final on = i == current;
      final label = switch (d.label) {
        'Pull requests' => 'PRs',
        'Servers' => 'Fleet',
        final l => l,
      };
      return Expanded(
        child: Semantics(
          selected: on,
          button: true,
          label: d.label,
          child: InkResponse(
            onTap: () => onSelect(i),
            radius: 32,
            child: SizedBox(
              height: 56,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(on ? d.selected : d.icon, size: 21, color: on ? p.text : p.textFaint),
                  const SizedBox(height: 4),
                  Text(label.toUpperCase(), style: SlashTheme.label(p, size: 9.5, color: on ? p.text : p.textFaint)),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return DecoratedBox(
      decoration: BoxDecoration(
        color: p.canvas,
        border: Border(top: BorderSide(color: p.border)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(Space.xs, 4, Space.xs, 2),
          child: SizedBox(
            height: 58,
            child: Row(
              children: [
                ..._left.map(tab),
                Expanded(
                  child: Center(
                    child: Tooltip(
                      message: 'Commands',
                      child: Material(
                        color: p.accent,
                        borderRadius: const BorderRadius.all(Radii.lg),
                        child: InkWell(
                          borderRadius: const BorderRadius.all(Radii.lg),
                          onTap: () => showCommandPalette(context),
                          onLongPress: () => _showMore(context),
                          child: SizedBox(
                            width: 54,
                            height: 44,
                            child: Center(
                              child: Text(
                                '/',
                                style: TextStyle(
                                  color: p.onAccent,
                                  fontWeight: FontWeight.w800,
                                  fontSize: 22,
                                  height: 1,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                ..._right.map(tab),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _showMore(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      useRootNavigator: true,
      builder: (sheet) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(Space.lg, 0, Space.lg, Space.lg),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SectionHeader('Jump to', padding: EdgeInsets.only(bottom: Space.sm)),
              GridView.count(
                shrinkWrap: true,
                crossAxisCount: 4,
                mainAxisSpacing: Space.sm,
                crossAxisSpacing: Space.sm,
                physics: const NeverScrollableScrollPhysics(),
                children: [
                  for (var i = 0; i < shellDestinations.length; i++)
                    _JumpTile(
                      icon: shellDestinations[i].icon,
                      label: shellDestinations[i].label == 'Pull requests' ? 'PRs' : shellDestinations[i].label,
                      selected: i == current,
                      onTap: () {
                        Navigator.pop(sheet);
                        onSelect(i);
                      },
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _JumpTile extends StatelessWidget {
  const _JumpTile({required this.icon, required this.label, required this.selected, required this.onTap});

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Material(
      color: selected ? p.raised : p.canvas,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.all(Radii.md),
        side: BorderSide(color: selected ? p.borderStrong : p.border),
      ),
      child: InkWell(
        borderRadius: const BorderRadius.all(Radii.md),
        onTap: onTap,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 20, color: selected ? p.accent : p.textMuted),
            const SizedBox(height: 6),
            Text(label.toUpperCase(), style: SlashTheme.label(p, size: 9.5, color: selected ? p.text : p.textMuted)),
          ],
        ),
      ),
    );
  }
}
