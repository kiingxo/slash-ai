import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../theme.dart';
import '../tokens.dart';

/// Themed, selectable markdown for AI output, PR bodies and issues.
class MarkdownView extends StatelessWidget {
  const MarkdownView(this.data, {super.key, this.compact = false});

  final String data;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final base = TextStyle(
      color: p.text,
      fontSize: compact ? 13.5 : 14.5,
      height: 1.55,
    );
    return MarkdownBody(
      data: data,
      selectable: true,
      onTapLink: (text, href, title) {
        final uri = href == null ? null : Uri.tryParse(href);
        if (uri != null) launchUrl(uri, mode: LaunchMode.externalApplication);
      },
      styleSheet: MarkdownStyleSheet(
        p: base,
        a: base.copyWith(color: p.accent),
        strong: base.copyWith(fontWeight: FontWeight.w700),
        em: base.copyWith(fontStyle: FontStyle.italic),
        h1: base.copyWith(fontSize: 20, fontWeight: FontWeight.w700),
        h2: base.copyWith(fontSize: 17, fontWeight: FontWeight.w700),
        h3: base.copyWith(fontSize: 15.5, fontWeight: FontWeight.w600),
        listBullet: base.copyWith(color: p.textMuted),
        blockquote: base.copyWith(color: p.textMuted),
        blockquoteDecoration: BoxDecoration(
          border: Border(left: BorderSide(color: p.accent, width: 3)),
        ),
        blockquotePadding: const EdgeInsets.only(left: 12),
        code: SlashTheme.mono(size: 12.5, color: p.accent).copyWith(
          backgroundColor: p.raised,
        ),
        codeblockPadding: const EdgeInsets.all(Space.md),
        codeblockDecoration: BoxDecoration(
          color: p.canvas,
          borderRadius: const BorderRadius.all(Radii.md),
          border: Border.all(color: p.border),
        ),
        tableBorder: TableBorder.all(color: p.border),
        tableHead: base.copyWith(fontWeight: FontWeight.w600),
        tableBody: base,
        horizontalRuleDecoration: BoxDecoration(
          border: Border(top: BorderSide(color: p.border)),
        ),
      ),
    );
  }
}
