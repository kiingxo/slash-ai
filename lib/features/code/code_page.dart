import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../ai/agent/prompts.dart';
import '../../ai/ai_settings.dart';
import '../../app/routes.dart';
import '../../design/design.dart';
import '../../github/github_state.dart';
import '../agent/agent_state.dart';
import '../changes/changes_state.dart';
import '../shell/page_scaffold.dart';
import '../shell/workspace_picker.dart';
import 'ai_edit.dart';
import 'code_dialogs.dart';
import 'code_logic.dart';
import 'code_session.dart';
import 'editor_pane.dart';
import 'editor_widgets.dart';
import 'explorer.dart';
import 'quick_open.dart';

/// Repository explorer + code editor. Edits are staged into the workspace's
/// shared changeset and shipped from the Changes screen.
class CodePage extends ConsumerStatefulWidget {
  const CodePage({super.key, this.initialPath});

  /// File to open on arrival (from `/code?path=…`).
  final String? initialPath;

  @override
  ConsumerState<CodePage> createState() => _CodePageState();
}

class _CodePageState extends ConsumerState<CodePage> {
  late CodeSession _session = _newSession();
  final _explorer = ExplorerState();
  final _focus = FocusNode();
  late final _toolbar = EditorSelectionToolbar(onAskAi: _askAi);
  final Set<String> _diff = {};
  bool? _wrap;
  bool _editorOpen = false;
  double _explorerWidth = 260;
  String? _pending;

  @override
  void initState() {
    super.initState();
    _pending = widget.initialPath;
    _focus.addListener(_onFocus);
  }

  @override
  void didUpdateWidget(CodePage old) {
    super.didUpdateWidget(old);
    if (widget.initialPath != null && widget.initialPath != old.initialPath) {
      _pending = widget.initialPath;
    }
  }

  @override
  void dispose() {
    _session.dispose();
    _explorer.dispose();
    _focus
      ..removeListener(_onFocus)
      ..dispose();
    super.dispose();
  }

  void _onFocus() {
    if (mounted) setState(() {});
  }

  CodeSession _newSession() => CodeSession(
    context: () => ref.read(repoContextProvider),
    onStaged: () => ref.read(changesProvider.notifier).touch(),
  );

  void _resetForWorkspace() {
    final old = _session;
    setState(() {
      _session = _newSession();
      _diff.clear();
      _editorOpen = false;
      _explorer.collapseAll();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
  }

  // ---------------------------------------------------------------- actions

  void _open(String path) {
    if (ref.read(repoContextProvider) == null) {
      _pending = path;
      return;
    }
    _session.open(path);
    ref.read(recentFilesProvider.notifier).add(path);
    _explorer.reveal(path);
    if (context.isCompact && !_editorOpen) setState(() => _editorOpen = true);
  }

  Future<void> _quickOpen() async {
    final path = await showQuickOpen(context);
    if (path != null && mounted) _open(path);
  }

  Future<void> _stage([OpenDoc? doc]) async {
    final d = doc ?? _session.active;
    if (d == null || !d.dirty) return;
    try {
      await _session.stage(d);
    } catch (e) {
      if (mounted) showToast(context, 'Couldn\'t stage: $e', tone: Tone.danger);
      return;
    }
    if (!mounted) return;
    showToast(
      context,
      'Staged ${fileName(d.path)}',
      tone: Tone.success,
      actionLabel: 'Review',
      onAction: () => context.push(Routes.changes),
    );
  }

  Future<void> _close(OpenDoc d) async {
    if (d.dirty) {
      final ok = await confirm(
        context,
        title: 'Discard unstaged edits?',
        message: '${fileName(d.path)} has edits that aren\'t staged yet. Closing it throws them away.',
        confirmLabel: 'Discard',
        destructive: true,
      );
      if (!ok) return;
    }
    _diff.remove(d.path);
    _session.close(d.path);
    if (_session.docs.isEmpty && _editorOpen) setState(() => _editorOpen = false);
  }

  Future<void> _newFile(String dir) async {
    final tree = await ref.read(codeTreeProvider.future);
    if (tree == null || !mounted) return;
    final changeset = ref.read(changesetProvider);
    final deleted = changeset.deletedPaths.toSet();
    final files = {
      ...tree.files.map((f) => f.path).where((p) => !deleted.contains(p)),
      ...changeset.addedPaths,
    };
    final path = await promptNewFile(context, dir: dir, tree: FileTree(files), files: files);
    if (path == null || !mounted) return;
    await _session.create(path);
    ref.read(recentFilesProvider.notifier).add(path);
    _explorer.reveal(path);
    if (mounted && context.isCompact) setState(() => _editorOpen = true);
  }

  Future<void> _delete(String path) async {
    final ok = await confirm(
      context,
      title: 'Delete ${fileName(path)}?',
      message: 'The deletion is staged and ships with your next commit. You can restore the file until then.',
      confirmLabel: 'Delete',
      destructive: true,
    );
    if (!ok || !mounted) return;
    _diff.remove(path);
    await _session.delete(path);
    ref.read(recentFilesProvider.notifier).remove(path);
    if (!mounted) return;
    if (_session.docs.isEmpty && _editorOpen) setState(() => _editorOpen = false);
    showToast(context, 'Deletion staged', actionLabel: 'Undo', onAction: () => _session.revert(path));
  }

  Future<void> _revert(String path) async {
    final status = stageStatuses(ref.read(changesetProvider).changes)[path];
    if (status == null) return;
    final ok = await confirm(
      context,
      title: status == StageStatus.deleted ? 'Restore ${fileName(path)}?' : 'Discard staged changes?',
      message: switch (status) {
        StageStatus.deleted => 'The file comes back as it is on the branch.',
        StageStatus.added => '${fileName(path)} is new; discarding removes it from your changes.',
        StageStatus.modified => 'Staged edits to ${fileName(path)} are dropped and it goes back to the branch version.',
      },
      confirmLabel: status == StageStatus.deleted ? 'Restore' : 'Discard',
      destructive: status != StageStatus.deleted,
    );
    if (ok) await _session.revert(path);
  }

  void _askAi() {
    final doc = _session.active;
    if (doc == null || !doc.editable) return;
    if (ref.read(llmProvider) == null) {
      showToast(
        context,
        'Connect an AI model in Settings to use Ask AI.',
        tone: Tone.warning,
        actionLabel: 'Settings',
        onAction: () => context.push(Routes.settings),
      );
      return;
    }
    showAskAiSheet(context, doc: doc, onOpenAgent: (instruction, range) => _openInAgent(doc, instruction, range));
  }

  Future<void> _openInAgent(OpenDoc doc, String instruction, [LineRange? range]) async {
    if (ref.read(llmProvider) == null) {
      showToast(context, 'Connect an AI model in Settings first.', tone: Tone.warning,
          actionLabel: 'Settings', onAction: () => context.push(Routes.settings));
      return;
    }
    if (doc.dirty) {
      final ok = await confirm(
        context,
        title: 'Stage your edits first?',
        message: 'The agent works from staged changes, so it can only see your edits to ${fileName(doc.path)} once they\'re staged.',
        confirmLabel: 'Stage & continue',
      );
      if (!ok || !mounted) return;
      await _session.stage(doc);
      if (!mounted) return;
    }
    final focus = range == null ? '' : '\n\nFocus on ${range.label}.';
    final title = instruction.length > 48 ? '${instruction.substring(0, 47)}…' : instruction;
    final id = startAgent(
      ref,
      mode: AgentMode.build,
      prompt: 'In ${doc.path}: $instruction$focus',
      title: '${fileName(doc.path)}: $title',
    );
    context.go(Routes.agentSession(id));
  }

  Future<void> _openInAgentPrompt(OpenDoc doc) async {
    final input = TextEditingController();
    final instruction = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Open in agent'),
        content: SizedBox(
          width: 440,
          child: TextField(
            controller: input,
            autofocus: true,
            minLines: 2,
            maxLines: 5,
            decoration: InputDecoration(hintText: 'What should the agent do in ${fileName(doc.path)}?'),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, input.text.trim()), child: const Text('Start')),
        ],
      ),
    );
    input.dispose();
    if (instruction != null && instruction.isNotEmpty && mounted) await _openInAgent(doc, instruction);
  }

  void _toggleDiff(OpenDoc d) => setState(() => _diff.contains(d.path) ? _diff.remove(d.path) : _diff.add(d.path));

  void _find(OpenDoc d, {bool replace = false}) {
    if (_diff.remove(d.path)) setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) {
      replace ? d.find?.replaceMode() : d.find?.findMode();
    });
  }

  // ------------------------------------------------------------------ build

  @override
  Widget build(BuildContext context) {
    ref.listen(workspaceProvider, (prev, next) {
      if (prev?.ref.fullName != next?.ref.fullName || prev?.branch != next?.branch) _resetForWorkspace();
    });
    ref.listen(changesProvider, (_, _) => _session.syncWithChangeset());

    final gh = ref.watch(githubProvider);
    final ws = ref.watch(workspaceProvider);
    if (gh == null) {
      return PageScaffold(
        title: 'Code',
        body: EmptyState(
          icon: Icons.code_off_rounded,
          title: 'Connect GitHub to browse code',
          message: 'Slash edits your repositories through GitHub. Sign in from Settings.',
          action: FilledButton(onPressed: () => context.push(Routes.settings), child: const Text('Open Settings')),
        ),
      );
    }
    if (ws == null) {
      return PageScaffold(
        title: 'Code',
        body: EmptyState(
          icon: Icons.folder_open_rounded,
          title: 'Choose a repository',
          message: 'Pick a repo and branch to explore and edit its code.',
          action: FilledButton(onPressed: () => showWorkspacePicker(context), child: const Text('Choose workspace')),
        ),
      );
    }
    if (_pending != null && ref.watch(repoContextProvider) != null) {
      final path = _pending!;
      _pending = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _open(path);
      });
    }

    final subtitle = '${ws.ref.fullName} · ${ws.branch}';
    final compact = context.isCompact;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyP, meta: true): _quickOpen,
        const SingleActivator(LogicalKeyboardKey.keyP, control: true): _quickOpen,
      },
      child: ListenableBuilder(
        listenable: _session,
        builder: (context, _) => compact ? _compactLayout(subtitle) : _wideLayout(subtitle),
      ),
    );
  }

  ExplorerActions get _actions => ExplorerActions(
    open: _open,
    quickOpen: _quickOpen,
    newFile: _newFile,
    delete: _delete,
    revert: _revert,
  );

  Widget _wideLayout(String subtitle) {
    final p = context.palette;
    final doc = _session.active;
    return PageScaffold(
      title: 'Code',
      subtitle: subtitle,
      actions: const [SizedBox(width: 240, child: WorkspaceChip())],
      body: Container(
        decoration: BoxDecoration(border: Border(top: BorderSide(color: p.border))),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              width: _explorerWidth,
              child: ColoredBox(
                color: p.surface,
                child: Explorer(state: _explorer, actions: _actions, activePath: doc?.path),
              ),
            ),
            PaneResizer(
              onDrag: (dx) => setState(() {
                final max = (MediaQuery.sizeOf(context).width * 0.45).clamp(220.0, 520.0);
                _explorerWidth = (_explorerWidth + dx).clamp(200.0, max);
              }),
            ),
            Expanded(
              child: doc == null
                  ? EditorWelcome(onQuickOpen: _quickOpen, onNewFile: () => _newFile(''))
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        EditorTabs(session: _session, onClose: _close),
                        _wideToolbar(doc),
                        Expanded(child: _body(doc, compact: false)),
                        if (isTouchPlatform && _focus.hasFocus && doc.editable && !_diff.contains(doc.path))
                          KeyboardAccessory(controller: doc.controller!, onAskAi: _askAi, onDone: _focus.unfocus),
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _wideToolbar(OpenDoc doc) {
    final p = context.palette;
    final status = stageStatuses(ref.watch(changesetProvider).changes)[doc.path];
    ref.watch(changesProvider);
    return Container(
      height: 46,
      padding: const EdgeInsets.only(left: Space.md, right: Space.sm),
      decoration: BoxDecoration(
        color: p.canvas,
        border: Border(bottom: BorderSide(color: p.border)),
      ),
      child: Row(
        children: [
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: Breadcrumb(path: doc.path, onFolder: _explorer.expand),
            ),
          ),
          if (status != null) ...[
            Pill(
              switch (status) {
                StageStatus.modified => 'Staged',
                StageStatus.added => 'New · staged',
                StageStatus.deleted => 'Deleted',
              },
              tone: status == StageStatus.deleted ? Tone.danger : Tone.success,
            ),
            const SizedBox(width: Space.sm),
          ],
          if (doc.editable) ...[
            DiffToggle(on: _diff.contains(doc.path), onTap: () => _toggleDiff(doc)),
            IconButton(
              tooltip: 'Find (⌘F)',
              onPressed: () => _find(doc),
              icon: const Icon(Icons.search_rounded, size: 20),
            ),
            if (MediaQuery.sizeOf(context).width < 960)
              IconButton(
                tooltip: 'Ask AI',
                onPressed: _askAi,
                icon: Icon(Icons.auto_awesome_rounded, size: 19, color: p.accent),
              )
            else
              TextButton.icon(
                onPressed: _askAi,
                icon: Icon(Icons.auto_awesome_rounded, size: 17, color: p.accent),
                label: Text('Ask AI', style: TextStyle(color: p.accent)),
              ),
          ],
          _menu(doc),
          const SizedBox(width: Space.xs),
          StageButton(doc: doc, onStage: _stage),
        ],
      ),
    );
  }

  Widget _compactLayout(String subtitle) {
    final doc = _session.active;
    if (!_editorOpen || doc == null) {
      return PageScaffold(
        title: 'Code',
        subtitle: subtitle,
        actions: [
          IconButton(
            tooltip: 'Switch workspace',
            onPressed: () => showWorkspacePicker(context),
            icon: const Icon(Icons.folder_copy_outlined),
          ),
        ],
        floatingActionButton: _session.docs.isEmpty
            ? null
            : FloatingActionButton.extended(
                heroTag: 'code-editor',
                onPressed: () => setState(() => _editorOpen = true),
                icon: const Icon(Icons.edit_note_rounded),
                label: Text(_session.docs.length == 1 ? 'Editor' : 'Editor · ${_session.docs.length}'),
              ),
        body: Explorer(state: _explorer, actions: _actions, activePath: doc?.path, touch: true),
      );
    }
    final dir = dirName(doc.path);
    final typing = _focus.hasFocus && doc.editable && !_diff.contains(doc.path);
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) setState(() => _editorOpen = false);
      },
      child: PageScaffold(
        title: fileName(doc.path),
        subtitle: dir.isEmpty ? subtitle : dir,
        showBack: true,
        actions: [_menu(doc)],
        bottom: _compactBar(doc),
        floatingActionButton: doc.editable && !typing && !_diff.contains(doc.path)
            ? FloatingActionButton.small(
                heroTag: 'code-ask-ai',
                tooltip: 'Ask AI',
                onPressed: _askAi,
                child: const Icon(Icons.auto_awesome_rounded),
              )
            : null,
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(child: _body(doc, compact: true)),
            if (typing && isTouchPlatform)
              KeyboardAccessory(controller: doc.controller!, onAskAi: _askAi, onDone: _focus.unfocus),
          ],
        ),
      ),
    );
  }

  Widget _compactBar(OpenDoc doc) {
    final p = context.palette;
    final c = doc.controller;
    return Container(
      height: 48,
      padding: const EdgeInsets.symmetric(horizontal: Space.sm),
      decoration: BoxDecoration(border: Border(top: BorderSide(color: p.border))),
      child: Row(
        children: [
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: OpenFilesButton(session: _session, onClose: _close),
            ),
          ),
          if (doc.editable && c != null) ...[
            ValueListenableBuilder(
              valueListenable: c,
              builder: (context, _, _) => Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    tooltip: 'Undo',
                    visualDensity: VisualDensity.compact,
                    onPressed: c.canUndo ? c.undo : null,
                    icon: const Icon(Icons.undo_rounded, size: 20),
                  ),
                  IconButton(
                    tooltip: 'Redo',
                    visualDensity: VisualDensity.compact,
                    onPressed: c.canRedo ? c.redo : null,
                    icon: const Icon(Icons.redo_rounded, size: 20),
                  ),
                ],
              ),
            ),
            DiffToggle(on: _diff.contains(doc.path), onTap: () => _toggleDiff(doc)),
            const SizedBox(width: Space.xs),
          ],
          StageButton(doc: doc, onStage: _stage, dense: true),
        ],
      ),
    );
  }

  Widget _body(OpenDoc doc, {required bool compact}) => EditorBody(
    doc: doc,
    focusNode: _focus,
    toolbar: _toolbar,
    showDiff: _diff.contains(doc.path),
    wordWrap: _wrap ?? compact,
    compact: compact,
    onStage: () => _stage(doc),
    onRetry: () => _session.reload(doc),
    onRestore: () => _revert(doc.path),
  );

  Widget _menu(OpenDoc doc) {
    final p = context.palette;
    final status = stageStatuses(ref.read(changesetProvider).changes)[doc.path];
    final wrap = _wrap ?? context.isCompact;
    PopupMenuItem<VoidCallback> item(String label, IconData icon, VoidCallback action, {bool danger = false}) => PopupMenuItem(
      value: action,
      height: 40,
      child: Row(
        children: [
          Icon(icon, size: 18, color: danger ? p.danger : p.textMuted),
          const SizedBox(width: Space.md),
          Text(label, style: TextStyle(color: danger ? p.danger : null)),
        ],
      ),
    );
    return PopupMenuButton<VoidCallback>(
      tooltip: 'File actions',
      icon: const Icon(Icons.more_vert_rounded),
      onSelected: (action) => action(),
      itemBuilder: (context) => [
        if (doc.editable) ...[
          item('Ask AI', Icons.auto_awesome_rounded, _askAi),
          item('Open in agent', Icons.smart_toy_outlined, () => _openInAgentPrompt(doc)),
          const PopupMenuDivider(),
          item('Find', Icons.search_rounded, () => _find(doc)),
          item('Replace', Icons.find_replace_rounded, () => _find(doc, replace: true)),
          item(wrap ? 'Don\'t wrap lines' : 'Wrap lines', Icons.wrap_text_rounded, () => setState(() => _wrap = !wrap)),
          item('Go to file', Icons.manage_search_rounded, _quickOpen),
          const PopupMenuDivider(),
        ],
        item('Copy path', Icons.content_copy_rounded, () => copyToClipboard(context, doc.path, label: 'Path copied')),
        if (doc.dirty) item('Discard unstaged edits', Icons.backspace_outlined, () => _session.discardEdits(doc)),
        if (status != null && status != StageStatus.deleted)
          item('Discard staged changes', Icons.undo_rounded, () => _revert(doc.path)),
        if (status != StageStatus.deleted)
          item('Delete file', Icons.delete_outline_rounded, () => _delete(doc.path), danger: true),
        item('Close', Icons.close_rounded, () => _close(doc)),
      ],
    );
  }
}
