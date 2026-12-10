/// Syntax tree for the sandbox shell language.
library;

/// A parse failure; the shell reports it with exit status 2.
class ShellSyntaxError implements Exception {
  const ShellSyntaxError(this.message);
  final String message;

  @override
  String toString() => message;
}

/// One piece of a shell word, remembering whether it was quoted.
sealed class WordPart {
  const WordPart({required this.quoted});

  /// Quoted parts are never field-split or globbed.
  final bool quoted;
}

/// Literal text.
final class LiteralPart extends WordPart {
  const LiteralPart(this.text, {super.quoted = false});
  final String text;
}

/// `$name` or `${expr}`; [expr] is the text between the braces.
final class ParamPart extends WordPart {
  const ParamPart(this.expr, {super.quoted = false});
  final String expr;
}

/// `$(source)` or `` `source` ``.
final class CommandSubPart extends WordPart {
  const CommandSubPart(this.source, {super.quoted = false});
  final String source;
}

/// `$((expr))`.
final class ArithPart extends WordPart {
  const ArithPart(this.expr, {super.quoted = false});
  final String expr;
}

/// A shell word made of [parts].
class Word {
  const Word(this.parts);

  /// A word holding exactly [text], unquoted.
  Word.literal(String text) : parts = [LiteralPart(text)];

  final List<WordPart> parts;

  /// The text when the word is entirely unquoted literals, else null.
  /// Used to recognise reserved words and operators.
  String? get plain {
    final b = StringBuffer();
    for (final p in parts) {
      if (p is! LiteralPart || p.quoted) return null;
      b.write(p.text);
    }
    return b.toString();
  }
}

/// The body of a `<<` here-document, filled in once its lines are read.
class HereDoc {
  HereDoc(this.delimiter, {required this.expand, required this.stripTabs});
  final String delimiter;

  /// False when the delimiter was quoted, which disables expansions.
  final bool expand;
  final bool stripTabs;
  String body = '';
}

/// An I/O redirection such as `2>&1` or `> out.txt`.
class Redirect {
  const Redirect(this.op, {this.fd, this.target, this.hereDoc});
  final String op;
  final int? fd;
  final Word? target;
  final HereDoc? hereDoc;
}

/// `NAME=value` (or `NAME+=value`).
class Assignment {
  const Assignment(this.name, this.value, {this.append = false});
  final String name;
  final Word value;
  final bool append;
}

/// A node of the command tree.
sealed class Node {
  const Node();
}

/// `NAME=v cmd args... redirects`.
final class SimpleCommand extends Node {
  const SimpleCommand(this.assignments, this.words, this.redirects, {this.literalArgs = false});
  final List<Assignment> assignments;
  final List<Word> words;
  final List<Redirect> redirects;

  /// For `[[ ... ]]`: arguments are expanded without splitting or globbing.
  final bool literalArgs;
}

/// `a | b | c`, optionally negated with `!`.
final class Pipeline extends Node {
  const Pipeline(this.commands, {this.negated = false});
  final List<Node> commands;
  final bool negated;
}

/// `a && b || c`.
final class AndOr extends Node {
  const AndOr(this.first, this.rest);
  final Node first;
  final List<(String, Node)> rest;
}

/// Commands separated by `;`, `&` or newlines.
final class Sequence extends Node {
  const Sequence(this.items);
  final List<Node> items;
}

/// `( body )`: runs in a copy of the current scope.
final class Subshell extends Node {
  const Subshell(this.body, this.redirects);
  final Node body;
  final List<Redirect> redirects;
}

/// `{ body; }`.
final class Group extends Node {
  const Group(this.body, this.redirects);
  final Node body;
  final List<Redirect> redirects;
}

/// `if ...; then ...; elif ...; else ...; fi`.
final class IfNode extends Node {
  const IfNode(this.clauses, this.elseBody, this.redirects);
  final List<(Node, Node)> clauses;
  final Node? elseBody;
  final List<Redirect> redirects;
}

/// `for name in words; do body; done`. [items] is null for `for name; do`.
final class ForNode extends Node {
  const ForNode(this.name, this.items, this.body, this.redirects);
  final String name;
  final List<Word>? items;
  final Node body;
  final List<Redirect> redirects;
}

/// `for ((init; cond; step)); do body; done`.
final class ArithForNode extends Node {
  const ArithForNode(this.init, this.cond, this.step, this.body, this.redirects);
  final String init;
  final String cond;
  final String step;
  final Node body;
  final List<Redirect> redirects;
}

/// `while cond; do body; done` (or `until`).
final class WhileNode extends Node {
  const WhileNode(this.cond, this.body, this.redirects, {this.until = false});
  final Node cond;
  final Node body;
  final List<Redirect> redirects;
  final bool until;
}

/// `case word in pattern|pattern) body;; ... esac`.
final class CaseNode extends Node {
  const CaseNode(this.word, this.items, this.redirects);
  final Word word;
  final List<(List<Word>, Node)> items;
  final List<Redirect> redirects;
}

/// `(( expr ))`: succeeds when the expression is non-zero.
final class ArithCommand extends Node {
  const ArithCommand(this.expr);
  final String expr;
}

/// `name() { body; }`.
final class FunctionDef extends Node {
  const FunctionDef(this.name, this.body);
  final String name;
  final Node body;
}
