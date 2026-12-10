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
          toolbarHeight: 60,
          leading: canPop
              ? IconButton(
                  tooltip: 'Back',
                  onPressed: () => context.canPop() ? context.pop() : context.go(Routes.home),
                  icon: const Icon(Icons.chevron_left_rounded, size: 28),
                )
              : null,
          titleSpacing: canPop ? 0 : Space.lg,
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: context.text.titleMedium),
              if (subtitle != null) ...[
                const SizedBox(height: 2),
                Text(
                  subtitle!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: SlashTheme.mono(size: 11, color: context.palette.textFaint, height: 1.2),
                ),
              ],
            ],
          ),
          actions: [...actions, const StagedChangesButton(), const SizedBox(width: 4)],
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
      icon: Text('/', style: SlashTheme.mono(size: 18, color: p.accent, weight: FontWeight.w600, height: 1)),
    );
  }
}

/// Mono "▤ 3" key showing how many files are staged; opens the ship screen.
class StagedChangesButton extends ConsumerWidget {
  const StagedChangesButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final count = ref.watch(stagedCountProvider);
    if (count == 0) return const SizedBox.shrink();
    final p = context.palette;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Tooltip(
        message: '$count staged · review & ship',
        child: Material(
          color: p.accentSoft,
          shape: RoundedRectangleBorder(
            borderRadius: const BorderRadius.all(Radii.md),
            side: BorderSide(color: p.accent.withValues(alpha: 0.6)),
          ),
          child: InkWell(
            borderRadius: const BorderRadius.all(Radii.md),
            onTap: () => context.push(Routes.changes),
            child: SizedBox(
              height: 36,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: Center(child: Text('▤ $count', style: SlashTheme.mono(size: 12.5, color: p.accent, weight: FontWeight.w600, height: 1))),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
