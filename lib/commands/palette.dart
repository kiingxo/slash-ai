import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../ai/agent/prompts.dart';
import '../app/routes.dart';
import '../core/storage/prefs.dart';
import '../core/util/format.dart';
import '../core/util/fuzzy.dart';
import '../design/design.dart';
import '../features/agent/agent_state.dart';
import '../github/github_state.dart';
import '../ops/ops_state.dart';
import 'command.dart';
import 'registry.dart';

/// Opens the command palette. [initial] pre-fills the input (e.g. "/").
Future<void> showCommandPalette(BuildContext context, {String initial = ''}) {
  return showGeneralDialog<void>(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'Close',
    barrierColor: Colors.black54,
    transitionDuration: Motion.fast,
    pageBuilder: (_, _, _) => CommandPalette(initial: initial),
    transitionBuilder: (context, anim, _, child) => FadeTransition(
      opacity: anim,
      child: SlideTransition(
        position: Tween(begin: const Offset(0, -0.02), end: Offset.zero).animate(anim),
        child: child,
      ),
    ),
  );
}

/// Runs raw palette / composer input: a `/command args`, or free text sent
/// to a new ops session. Returns false if nothing ran.
Future<bool> runInput(BuildContext context, WidgetRef ref, String input) async {
  final parsed = parseCommand(input);
  if (parsed != null) {
    final command = findCommand(parsed.$1);
    if (command == null) {
      showToast(context, 'Unknown command /${parsed.$1}', tone: Tone.warning);
      return false;
    }
    await _remember(ref, command.name);
    if (!context.mounted) return false;
    await command.run(CommandContext(context, ref, parsed.$2));
    return true;
  }
  if (input.trim().isEmpty) return false;
  await findCommand('ask-ops')!.run(CommandContext(context, ref, input.trim()));
  return true;
}

Future<void> _remember(WidgetRef ref, String name) async {
  final prefs = ref.read(prefsProvider);
  final history = [
    name,
    for (final h in (prefs.json(PrefKeys.commandHistory) as List? ?? const []))
      if (h != name) '$h',
  ].take(6).toList();
  await prefs.setJson(PrefKeys.commandHistory, history);
}

class _Item {
  const _Item({
    required this.icon,
    required this.title,
    required this.run,
    this.subtitle,
    this.trailing,
    this.group = '',
    this.completion,
  });

  /// When set, choosing the item fills the input instead of running.
  final String? completion;
  final IconData icon;
  final String title;
  final String? subtitle;
  final String? trailing;
  final String group;
  final Future<void> Function(BuildContext context, WidgetRef ref) run;
}

class CommandPalette extends ConsumerStatefulWidget {
  const CommandPalette({super.key, this.initial = ''});

  final String initial;

  @override
  ConsumerState<CommandPalette> createState() => _CommandPaletteState();
}

class _CommandPaletteState extends ConsumerState<CommandPalette> {
  late final _input = TextEditingController(text: widget.initial);
  final _focus = FocusNode();
  final _scroll = ScrollController();
  int _selected = 0;

  @override
  void initState() {
    super.initState();
    _input.addListener(() => setState(() => _selected = 0));
  }

  @override
  void dispose() {
    _input.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  List<_Item> _items() {
    final text = _input.text;
    final parsed = parseCommand(text);

    // Typing a command: show matching commands; once a known command has
    // args, offer to run it with them.
    if (text.trimLeft().startsWith('/')) {
      final word = parsed?.$1 ?? '';
      final exact = findCommand(word);
      if (exact != null && (parsed?.$2.isNotEmpty ?? false || text.endsWith(' '))) {
        return [
          _Item(
            icon: exact.icon,
            title: '${exact.trigger} ${parsed!.$2}'.trim(),
            subtitle: exact.title,
            trailing: '↵ run',
            group: 'Run',
            run: (c, r) => runInput(c, r, text),
          ),
        ];
      }
      return [
        for (final c in fuzzyRank(word, builtInCommands, (c) => c.searchText))
          _commandItem(c),
      ];
    }

    final items = <_Item>[];
    final q = text.trim();
    if (q.isNotEmpty) {
      // "dns example.com" without the slash: the command comes first.
      final first = q.split(RegExp(r'\s+')).first.toLowerCase();
      final named = findCommand(first);
      if (named != null) {
        final rest = q.substring(q.indexOf(RegExp(r'\s|$'), 0)).trim();
        items.add(_Item(
          icon: named.icon,
          title: '${named.trigger} $rest'.trim(),
          subtitle: named.title,
          trailing: '↵ run',
          group: 'Run',
          run: (c, r) => runInput(c, r, '/$first $rest'.trim()),
        ));
      }
      items
        ..add(_Item(
          icon: Icons.auto_awesome_rounded,
          title: q,
          subtitle: 'Ask the ops agent',
          trailing: '↵',
          group: 'Agent',
          run: (c, r) => runInput(c, r, q),
        ))
        ..add(_Item(
          icon: Icons.forum_rounded,
          title: q,
          subtitle: 'Ask about the code (read-only)',
          group: 'Agent',
          run: (c, r) => runInput(c, r, '/ask $q'),
        ));
    } else {
      final recent = (ref.read(prefsProvider).json(PrefKeys.commandHistory) as List? ?? const [])
          .map((n) => findCommand('$n'))
          .nonNulls
          .toList();
      items.addAll(recent.map((c) => _commandItem(c, group: 'Recent')));
    }

    // Empty: the operator commands first, minus what Recent already shows. Code commands are a search away.
    items.addAll(q.isEmpty
        ? _suggested
            .map(findCommand)
            .nonNulls
            .where((c) => !items.any((i) => i.group == 'Recent' && i.title == _commandItem(c).title))
            .map(_commandItem)
        : fuzzyRank(q, builtInCommands, (c) => c.searchText, limit: 6).map(_commandItem));

    final sessions = ref.read(agentSessionsProvider);
    items.addAll(fuzzyRank(q, sessions, (s) => s.title, limit: q.isEmpty ? 3 : 4).map(
      (s) => _Item(
        icon: Icons.chat_bubble_outline_rounded,
        title: s.title,
        subtitle: '${s.mode.label} · ${timeAgo(s.updatedAt)}',
        group: 'Sessions',
        run: (c, _) async => c.go(Routes.agentSession(s.id)),
      ),
    ));

    final servers = ref.read(serversProvider);
    items.addAll(fuzzyRank(q, servers, (s) => '${s.name} ${s.host}', limit: 4).map(
      (s) => _Item(
        icon: Icons.dns_rounded,
        title: s.name,
        subtitle: s.endpoint,
        group: 'Servers',
        run: (c, _) async => c.go(Routes.server(s.id)),
      ),
    ));

    if (q.isNotEmpty) {
      final repos = ref.read(reposProvider).value ?? const [];
      items.addAll(fuzzyRank(q, repos, (r) => r.ref.fullName, limit: 5).map(
        (r) => _Item(
          icon: Icons.folder_rounded,
          title: r.ref.fullName,
          subtitle: 'Switch repository',
          group: 'Repositories',
          run: (c, rf) => rf.read(workspaceProvider.notifier).select(r),
        ),
      ));
    }
    return items;
  }

  static const _suggested = ['incident', 'ssh', 'sentinel', 'dns', 'tls', 'http', 'claude', 'kit'];

  _Item _commandItem(SlashCommand c, {String? group}) => _Item(
    icon: c.icon,
    title: c.hint == null ? c.trigger : '${c.trigger} ${c.hint}',
    subtitle: c.title,
    group: group ?? c.group,
    completion: c.hint == null ? null : '${c.trigger} ',
    run: (ctx, ref) => runInput(ctx, ref, c.trigger),
  );

  Future<void> _activate(_Item item) async {
    final typed = _input.text;
    final completion = item.completion;
    // Already completed: run what was typed, with or without arguments.
    if (completion != null && (typed.startsWith(completion) || typed.trim() == completion.trim())) {
      final navigator = Navigator.of(context);
      final rootContext = navigator.context;
      navigator.pop();
      if (rootContext.mounted) await runInput(rootContext, ref, typed.trim());
      return;
    }
    if (completion != null) {
      _input.text = item.completion!;
      _input.selection = TextSelection.collapsed(offset: _input.text.length);
      _focus.requestFocus();
      return;
    }
    final navigator = Navigator.of(context);
    // Commands navigate with the root context, so close the palette first.
    final rootContext = navigator.context;
    navigator.pop();
    if (rootContext.mounted) await item.run(rootContext, ref);
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event, int count) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
      setState(() => _selected = (_selected + 1).clamp(0, count - 1));
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
      setState(() => _selected = (_selected - 1).clamp(0, count - 1));
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.tab && _input.text.startsWith('/')) {
      final items = _items();
      if (items.isNotEmpty) {
        final first = items[_selected.clamp(0, items.length - 1)].title.split(' ').first;
        _input.text = '$first ';
        _input.selection = TextSelection.collapsed(offset: _input.text.length);
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final items = _items();
    final compact = context.isCompact;

    return Align(
      alignment: compact ? Alignment.topCenter : const Alignment(0, -0.55),
      child: SafeArea(
        child: Padding(
          padding: EdgeInsets.all(compact ? Space.sm : Space.xl),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640, maxHeight: 520),
            child: Material(
              color: p.overlay,
              elevation: 24,
              shadowColor: Colors.black,
              shape: RoundedRectangleBorder(
                borderRadius: const BorderRadius.all(Radii.xl),
                side: BorderSide(color: p.borderStrong),
              ),
              clipBehavior: Clip.antiAlias,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Focus(
                    onKeyEvent: (node, e) => _onKey(node, e, items.length),
                    child: TextField(
                      controller: _input,
                      focusNode: _focus,
                      autofocus: true,
                      style: const TextStyle(fontSize: 16),
                      textInputAction: TextInputAction.go,
                      onSubmitted: (_) {
                        if (items.isNotEmpty) _activate(items[_selected.clamp(0, items.length - 1)]);
                      },
                      decoration: InputDecoration(
                        hintText: 'Command, or what to do…',
                        filled: false,
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                        contentPadding: const EdgeInsets.symmetric(horizontal: Space.lg, vertical: 18),
                        prefixIcon: Padding(
                          padding: const EdgeInsets.only(left: Space.lg, right: Space.sm),
                          child: Text(
                            '/',
                            style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700, color: p.accent),
                          ),
                        ),
                        prefixIconConstraints: const BoxConstraints(),
                        suffixIcon: compact
                            ? IconButton(
                                icon: const Icon(Icons.close_rounded),
                                onPressed: () => Navigator.pop(context),
                              )
                            : const Padding(padding: EdgeInsets.all(14), child: Kbd('esc')),
                      ),
                    ),
                  ),
                  Divider(color: p.border),
                  Flexible(
                    child: items.isEmpty
                        ? Padding(
                            padding: const EdgeInsets.all(Space.xl),
                            child: Text('No matches', style: TextStyle(color: p.textMuted)),
                          )
                        : ListView.builder(
                            controller: _scroll,
                            shrinkWrap: true,
                            padding: const EdgeInsets.all(Space.sm),
                            itemCount: items.length,
                            itemBuilder: (context, i) {
                              final item = items[i];
                              final showGroup = item.group.isNotEmpty && (i == 0 || items[i - 1].group != item.group);
                              return Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  if (showGroup)
                                    Padding(
                                      padding: EdgeInsets.fromLTRB(Space.md, i == 0 ? Space.xs : Space.md, Space.md, Space.xs),
                                      child: Text(
                                        item.group.toUpperCase(),
                                        style: TextStyle(fontSize: 10.5, letterSpacing: 1, fontWeight: FontWeight.w700, color: p.textFaint),
                                      ),
                                    ),
                                  _PaletteRow(
                                    item: item,
                                    selected: i == _selected,
                                    onTap: () => _activate(item),
                                    onHover: () => setState(() => _selected = i),
                                  ),
                                ],
                              );
                            },
                          ),
                  ),
                  if (!compact)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: Space.lg, vertical: Space.sm),
                      decoration: BoxDecoration(border: Border(top: BorderSide(color: p.border))),
                      child: Row(
                        children: [
                          const Kbd('↑↓'),
                          const SizedBox(width: 6),
                          Text('navigate', style: TextStyle(fontSize: 11.5, color: p.textFaint)),
                          const SizedBox(width: Space.md),
                          const Kbd('tab'),
                          const SizedBox(width: 6),
                          Text('complete', style: TextStyle(fontSize: 11.5, color: p.textFaint)),
                          const SizedBox(width: Space.md),
                          const Kbd('↵'),
                          const SizedBox(width: 6),
                          Text('run', style: TextStyle(fontSize: 11.5, color: p.textFaint)),
                          const Spacer(),
                          Text('${AgentMode.values.length} agent modes · ${builtInCommands.length} commands',
                              style: TextStyle(fontSize: 11.5, color: p.textFaint)),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PaletteRow extends StatelessWidget {
  const _PaletteRow({required this.item, required this.selected, required this.onTap, required this.onHover});

  final _Item item;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onHover;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return MouseRegion(
      onEnter: (_) => onHover(),
      child: Material(
        color: selected ? p.accentSoft : Colors.transparent,
        borderRadius: const BorderRadius.all(Radii.md),
        child: InkWell(
          borderRadius: const BorderRadius.all(Radii.md),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: 10),
            child: Row(
              children: [
                Icon(item.icon, size: 18, color: selected ? p.accent : p.textMuted),
                const SizedBox(width: Space.md),
                Expanded(
                  child: Text.rich(
                    TextSpan(children: [
                      TextSpan(text: item.title, style: TextStyle(color: p.text, fontWeight: FontWeight.w600)),
                      if (item.subtitle != null)
                        TextSpan(text: '   ${item.subtitle}', style: TextStyle(color: p.textMuted, fontSize: 13)),
                    ]),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (item.trailing != null) Text(item.trailing!, style: TextStyle(color: p.textFaint, fontSize: 12)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
