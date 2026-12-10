import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/routes.dart';
import '../../commands/palette.dart';
import '../../design/design.dart';
import '../changes/changes_state.dart';

/// Standard page frame used by every module.
///
/// Compact screens get an app bar with the palette button and staged-changes
/// badge; wide screens get a large header (the sidebar carries the rest).
class PageScaffold extends ConsumerWidget {
  const PageScaffold({
    super.key,
    required this.title,
    required this.body,
    this.subtitle,
    this.actions = const [],
    this.floatingActionButton,
    this.bottom,
    this.showBack = false,
  });

  final String title;
  final String? subtitle;
  final Widget body;
  final List<Widget> actions;
  final Widget? floatingActionButton;

  /// Optional widget pinned under the header (tabs, filters).
  final Widget? bottom;

  /// Show a back button (for detail pages).
  final bool showBack;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final canPop = showBack || context.canPop();
    if (context.isCompact) {
      return Scaffold(
        appBar: AppBar(
          leading: canPop ? const BackButton() : null,
          titleSpacing: canPop ? 0 : Space.lg,
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
              if (subtitle != null)
                Text(
                  subtitle!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: context.palette.textMuted, fontWeight: FontWeight.w400),
                ),
            ],
          ),
          actions: [...actions, const StagedChangesButton(), const PaletteButton(), const SizedBox(width: 4)],
          bottom: bottom == null
              ? null
              : PreferredSize(preferredSize: const Size.fromHeight(48), child: bottom!),
        ),
        floatingActionButton: floatingActionButton,
        body: body,
      );
    }
    return Scaffold(
      floatingActionButton: floatingActionButton,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PageHeader(
            title: title,
            subtitle: subtitle,
            leading: canPop
                ? IconButton(
                    onPressed: () => context.canPop() ? context.pop() : null,
                    icon: const Icon(Icons.arrow_back_rounded),
                  )
                : null,
            actions: [...actions, const StagedChangesButton()],
          ),
          ?bottom,
          Expanded(child: body),
        ],
      ),
    );
  }
}

/// Opens the command palette.
class PaletteButton extends StatelessWidget {
  const PaletteButton({super.key});

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return IconButton(
      tooltip: 'Commands',
      onPressed: () => showCommandPalette(context),
      icon: Container(
        width: 26,
        height: 26,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: p.accentSoft,
          borderRadius: const BorderRadius.all(Radii.sm),
          border: Border.all(color: p.accent.withValues(alpha: 0.4)),
        ),
        child: Text('/', style: TextStyle(color: p.accent, fontWeight: FontWeight.w800, fontSize: 15)),
      ),
    );
  }
}

/// Badge showing how many files are staged; opens the ship screen.
class StagedChangesButton extends ConsumerWidget {
  const StagedChangesButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final count = ref.watch(stagedCountProvider);
    if (count == 0) return const SizedBox.shrink();
    final p = context.palette;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: ActionChip(
        avatar: Icon(Icons.rocket_launch_rounded, size: 16, color: p.accent),
        label: Text('$count staged'),
        side: BorderSide(color: p.accent.withValues(alpha: 0.4)),
        backgroundColor: p.accentSoft,
        onPressed: () => context.push(Routes.changes),
      ),
    );
  }
}
