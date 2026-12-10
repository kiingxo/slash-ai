import 'package:flutter/material.dart';
import 'package:re_editor/re_editor.dart';
import 'package:re_highlight/languages/bash.dart';
import 'package:re_highlight/languages/c.dart';
import 'package:re_highlight/languages/cpp.dart';
import 'package:re_highlight/languages/csharp.dart';
import 'package:re_highlight/languages/css.dart';
import 'package:re_highlight/languages/dart.dart';
import 'package:re_highlight/languages/dockerfile.dart';
import 'package:re_highlight/languages/go.dart';
import 'package:re_highlight/languages/gradle.dart';
import 'package:re_highlight/languages/ini.dart';
import 'package:re_highlight/languages/java.dart';
import 'package:re_highlight/languages/javascript.dart';
import 'package:re_highlight/languages/json.dart';
import 'package:re_highlight/languages/kotlin.dart';
import 'package:re_highlight/languages/makefile.dart';
import 'package:re_highlight/languages/markdown.dart';
import 'package:re_highlight/languages/php.dart';
import 'package:re_highlight/languages/python.dart';
import 'package:re_highlight/languages/ruby.dart';
import 'package:re_highlight/languages/rust.dart';
import 'package:re_highlight/languages/sql.dart';
import 'package:re_highlight/languages/swift.dart';
import 'package:re_highlight/languages/typescript.dart';
import 'package:re_highlight/languages/xml.dart';
import 'package:re_highlight/languages/yaml.dart';
import 'package:re_highlight/re_highlight.dart';

import '../../design/design.dart';
import 'code_logic.dart';

/// highlight.js ids from `languageForPath` → re_highlight modes.
final Map<String, Mode> _modes = {
  'bash': langBash,
  'c': langC,
  'cpp': langCpp,
  'csharp': langCsharp,
  'css': langCss,
  'dart': langDart,
  'dockerfile': langDockerfile,
  'go': langGo,
  'gradle': langGradle,
  'ini': langIni,
  'java': langJava,
  'javascript': langJavascript,
  'json': langJson,
  'kotlin': langKotlin,
  'makefile': langMakefile,
  'markdown': langMarkdown,
  'php': langPhp,
  'python': langPython,
  'ruby': langRuby,
  'rust': langRust,
  'sql': langSql,
  'swift': langSwift,
  'typescript': langTypescript,
  'xml': langXml,
  'yaml': langYaml,
};

/// Whether syntax highlighting exists for a highlight.js language id.
bool hasHighlighting(String language) => _modes.containsKey(language);

/// Syntax colours tuned to the Slash palette (zinc + violet).
Map<String, TextStyle> _syntax(SlashPalette p, bool dark) {
  final keyword = dark ? const Color(0xFFC4B5FD) : const Color(0xFF7C3AED);
  final string = dark ? const Color(0xFF86EFAC) : const Color(0xFF15803D);
  final number = dark ? const Color(0xFFFCD34D) : const Color(0xFFB45309);
  final title = dark ? const Color(0xFF93C5FD) : const Color(0xFF1D4ED8);
  final type = dark ? const Color(0xFF67E8F9) : const Color(0xFF0E7490);
  final attr = dark ? const Color(0xFFFDBA74) : const Color(0xFFC2410C);
  final meta = dark ? const Color(0xFFF9A8D4) : const Color(0xFFBE185D);
  final comment = TextStyle(color: p.textFaint, fontStyle: FontStyle.italic);
  return {
    'root': TextStyle(color: p.text),
    'comment': comment,
    'quote': comment,
    'doctag': TextStyle(color: keyword),
    'keyword': TextStyle(color: keyword),
    'formula': TextStyle(color: keyword),
    'selector-tag': TextStyle(color: keyword),
    'section': TextStyle(color: title, fontWeight: FontWeight.w600),
    'name': TextStyle(color: keyword),
    'tag': TextStyle(color: p.textMuted),
    'subst': TextStyle(color: p.text),
    'literal': TextStyle(color: number),
    'number': TextStyle(color: number),
    'string': TextStyle(color: string),
    'regexp': TextStyle(color: string),
    'meta-string': TextStyle(color: string),
    'addition': TextStyle(color: p.success),
    'deletion': TextStyle(color: p.danger),
    'attr': TextStyle(color: attr),
    'attribute': TextStyle(color: attr),
    'variable': TextStyle(color: attr),
    'template-variable': TextStyle(color: attr),
    'params': TextStyle(color: p.text),
    'selector-class': TextStyle(color: attr),
    'selector-attr': TextStyle(color: attr),
    'selector-pseudo': TextStyle(color: attr),
    'selector-id': TextStyle(color: title),
    'type': TextStyle(color: type),
    'built_in': TextStyle(color: type),
    'title.class_': TextStyle(color: type),
    'class-title': TextStyle(color: type),
    'title': TextStyle(color: title),
    'title.function_': TextStyle(color: title),
    'symbol': TextStyle(color: meta),
    'bullet': TextStyle(color: meta),
    'link': TextStyle(color: title, decoration: TextDecoration.underline),
    'meta': TextStyle(color: meta),
    'emphasis': const TextStyle(fontStyle: FontStyle.italic),
    'strong': const TextStyle(fontWeight: FontWeight.bold),
  };
}

/// Editor style for [language] matching the current app theme.
CodeEditorStyle editorStyle(BuildContext context, String language, {double fontSize = 13}) {
  final p = context.palette;
  final dark = Theme.of(context).brightness == Brightness.dark;
  final mono = SlashTheme.mono(size: fontSize);
  final mode = _modes[language];
  return CodeEditorStyle(
    fontSize: fontSize,
    fontFamily: mono.fontFamily,
    fontFamilyFallback: mono.fontFamilyFallback,
    fontHeight: 1.5,
    textColor: p.text,
    hintTextColor: p.textFaint,
    backgroundColor: p.canvas,
    selectionColor: p.accent.withValues(alpha: dark ? 0.32 : 0.22),
    highlightColor: p.warning.withValues(alpha: 0.28),
    cursorColor: p.accent,
    cursorWidth: 2,
    cursorLineColor: p.text.withValues(alpha: dark ? 0.035 : 0.04),
    chunkIndicatorColor: p.textFaint,
    codeTheme: mode == null
        ? null
        : CodeHighlightTheme(
            languages: {language: CodeHighlightThemeMode(mode: mode, maxSize: kMaxEditableBytes)},
            theme: _syntax(p, dark),
          ),
  );
}

/// Line-number gutter (plus fold markers when there's room).
Widget editorGutter(
  BuildContext context,
  CodeLineEditingController editing,
  CodeChunkController chunks,
  CodeIndicatorValueNotifier notifier, {
  bool folding = true,
  double fontSize = 13,
}) {
  final p = context.palette;
  return Container(
    color: p.canvas,
    padding: const EdgeInsets.only(left: 6),
    child: Row(
      children: [
        DefaultCodeLineNumber(
          controller: editing,
          notifier: notifier,
          textStyle: SlashTheme.mono(size: fontSize - 1, color: p.textFaint).copyWith(height: 1.5),
          focusedTextStyle: SlashTheme.mono(size: fontSize - 1, color: p.textMuted).copyWith(height: 1.5),
        ),
        if (folding)
          DefaultCodeChunkIndicator(
            width: 18,
            controller: chunks,
            notifier: notifier,
            painter: DefaultCodeChunkIndicatorPainter(color: p.textFaint),
          )
        else
          const SizedBox(width: 8),
      ],
    ),
  );
}
