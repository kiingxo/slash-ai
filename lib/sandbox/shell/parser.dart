/// Recursive-descent parser producing the [Node] tree.
library;

import 'ast.dart';
import 'lexer.dart';

/// Parses shell source into a command tree. Throws [ShellSyntaxError].
class Parser {
  Parser._(this._t);

  final List<Token> _t;
  int _p = 0;

  static const _redirectOps = {'<', '>', '>>', '>|', '&>', '&>>', '>&', '<&', '<<', '<<-', '<<<'};
  static final _assignRe = RegExp(r'^([A-Za-z_][A-Za-z0-9_]*)(\+?)=');
  static final _nameRe = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');

  /// Parses a complete program.
  static Node parse(String src) {
    final p = Parser._(Lexer.tokenize(src));
    final node = p._list(const {});
    if (p._p < p._t.length) throw p._unexpected();
    return node;
  }

  Token? get _peek => _p < _t.length ? _t[_p] : null;

  bool _isOp(String op) {
    final t = _peek;
    return t is OpToken && t.op == op;
  }

  String? _peekWord() {
    final t = _peek;
    return t is WordToken ? t.word.plain : null;
  }

  void _skipNewlines() {
    while (_isOp('\n')) {
      _p++;
    }
  }

  ShellSyntaxError _unexpected() {
    final t = _peek;
    if (t == null) return const ShellSyntaxError('syntax error: unexpected end of file');
    final text = switch (t) {
      OpToken(op: '\n') => 'newline',
      OpToken(:final op) => op,
      WordToken(:final word) => word.plain ?? 'word',
    };
    return ShellSyntaxError("syntax error near unexpected token `$text'");
  }

  void _expectWord(String w) {
    if (_peekWord() != w) throw _unexpected();
    _p++;
  }

  void _expectOp(String op) {
    if (!_isOp(op)) throw _unexpected();
    _p++;
  }

  Node _list(Set<String> stops) {
    final items = <Node>[];
    _skipNewlines();
    while (_peek != null) {
      final w = _peekWord();
      if (w != null && stops.contains(w)) break;
      if (_isOp(')') || _isOp(';;')) break;
      items.add(_andOr());
      if (_isOp(';') || _isOp('&') || _isOp('\n')) {
        _p++;
        _skipNewlines();
        continue;
      }
      break;
    }
    return items.length == 1 ? items.first : Sequence(items);
  }

  Node _andOr() {
    final first = _pipeline();
    final rest = <(String, Node)>[];
    while (_isOp('&&') || _isOp('||')) {
      final op = (_peek! as OpToken).op;
      _p++;
      _skipNewlines();
      rest.add((op, _pipeline()));
    }
    return rest.isEmpty ? first : AndOr(first, rest);
  }

  Node _pipeline() {
    var negated = false;
    while (_peekWord() == '!') {
      negated = !negated;
      _p++;
    }
    final cmds = [_command()];
    while (_isOp('|') || _isOp('|&')) {
      _p++;
      _skipNewlines();
      cmds.add(_command());
    }
    return cmds.length == 1 && !negated ? cmds.first : Pipeline(cmds, negated: negated);
  }

  Node _command() {
    final t = _peek;
    if (t == null) throw _unexpected();
    if (t is OpToken) {
      if (t.op == '(') {
        _p++;
        final body = _list(const {});
        _expectOp(')');
        return Subshell(body, _redirects());
      }
      if (t.op == '((') {
        _p++;
        return ArithCommand(t.text ?? '');
      }
      if (_redirectOps.contains(t.op)) return _simple();
      throw _unexpected();
    }
    final w = _peekWord();
    switch (w) {
      case '{':
        _p++;
        final body = _list(const {'}'});
        _expectWord('}');
        return Group(body, _redirects());
      case 'if':
        return _if();
      case 'for':
        return _for();
      case 'while' || 'until':
        _p++;
        final cond = _list(const {'do'});
        _expectWord('do');
        final body = _list(const {'done'});
        _expectWord('done');
        return WhileNode(cond, body, _redirects(), until: w == 'until');
      case 'case':
        return _case();
      case 'select' || 'function' || 'coproc':
        throw ShellSyntaxError("`$w' is not supported by the sandbox shell");
      case 'then' || 'elif' || 'else' || 'fi' || 'do' || 'done' || '}' || 'esac':
        throw _unexpected();
    }
    return _simple();
  }

  Node _if() {
    _p++;
    final clauses = <(Node, Node)>[];
    final cond = _list(const {'then'});
    _expectWord('then');
    clauses.add((cond, _list(const {'elif', 'else', 'fi'})));
    Node? elseBody;
    while (true) {
      final w = _peekWord();
      if (w == 'elif') {
        _p++;
        final c = _list(const {'then'});
        _expectWord('then');
        clauses.add((c, _list(const {'elif', 'else', 'fi'})));
        continue;
      }
      if (w == 'else') {
        _p++;
        elseBody = _list(const {'fi'});
      }
      _expectWord('fi');
      break;
    }
    return IfNode(clauses, elseBody, _redirects());
  }

  Node _case() {
    _p++;
    final t = _peek;
    if (t is! WordToken) throw _unexpected();
    _p++;
    _skipNewlines();
    _expectWord('in');
    _skipNewlines();
    final items = <(List<Word>, Node)>[];
    while (_peekWord() != 'esac') {
      if (_isOp('(')) _p++;
      final patterns = <Word>[];
      while (true) {
        final w = _peek;
        if (w is! WordToken) throw _unexpected();
        patterns.add(w.word);
        _p++;
        if (!_isOp('|')) break;
        _p++;
      }
      _expectOp(')');
      final body = _list(const {'esac'});
      items.add((patterns, body));
      if (_isOp(';;')) {
        _p++;
      } else if (_peekWord() != 'esac') {
        throw _unexpected();
      }
      _skipNewlines();
    }
    _expectWord('esac');
    return CaseNode(t.word, items, _redirects());
  }

  Node _for() {
    _p++;
    final t = _peek;
    if (t is OpToken && t.op == '((') {
      _p++;
      final parts = (t.text ?? '').split(';');
      if (parts.length != 3) throw const ShellSyntaxError('syntax error: expected `for ((init; cond; step))\'');
      if (_isOp(';')) _p++;
      _skipNewlines();
      _expectWord('do');
      final body = _list(const {'done'});
      _expectWord('done');
      return ArithForNode(parts[0], parts[1], parts[2], body, _redirects());
    }
    final name = _peekWord();
    if (name == null || !_nameRe.hasMatch(name)) throw _unexpected();
    _p++;
    _skipNewlines();
    List<Word>? items;
    if (_peekWord() == 'in') {
      _p++;
      items = [];
      while (true) {
        final t = _peek;
        if (t is! WordToken) break;
        items.add(t.word);
        _p++;
      }
    }
    if (_isOp(';') || _isOp('\n')) _p++;
    _skipNewlines();
    _expectWord('do');
    final body = _list(const {'done'});
    _expectWord('done');
    return ForNode(name, items, body, _redirects());
  }

  List<Redirect> _redirects() {
    final out = <Redirect>[];
    while (true) {
      final t = _peek;
      if (t is! OpToken || !_redirectOps.contains(t.op)) break;
      out.add(_redirect());
    }
    return out;
  }

  Redirect _redirect() {
    final t = _peek! as OpToken;
    _p++;
    if (t.hereDoc != null) return Redirect(t.op, fd: t.fd, hereDoc: t.hereDoc);
    final w = _peek;
    if (w is! WordToken) throw _unexpected();
    _p++;
    return Redirect(t.op, fd: t.fd, target: w.word);
  }

  Node _simple() {
    final assigns = <Assignment>[];
    final words = <Word>[];
    final redirects = <Redirect>[];
    var literal = false;
    while (true) {
      final t = _peek;
      if (t is WordToken) {
        if (words.isEmpty) {
          final a = _assignment(t.word);
          if (a != null) {
            assigns.add(a);
            _p++;
            continue;
          }
        }
        _p++;
        if (words.isEmpty && t.word.plain == '[[') {
          literal = true;
          words.add(t.word);
          _doubleBracket(words);
          continue;
        }
        words.add(t.word);
        if (words.length == 1 && assigns.isEmpty && redirects.isEmpty && _isOp('(')) {
          return _function(t.word);
        }
        continue;
      }
      if (t is OpToken && _redirectOps.contains(t.op)) {
        redirects.add(_redirect());
        continue;
      }
      break;
    }
    if (assigns.isEmpty && words.isEmpty && redirects.isEmpty) throw _unexpected();
    return SimpleCommand(assigns, words, redirects, literalArgs: literal);
  }

  Node _function(Word nameWord) {
    final name = nameWord.plain;
    if (name == null || !RegExp(r'^[A-Za-z_][A-Za-z0-9_.:-]*$').hasMatch(name)) throw _unexpected();
    _expectOp('(');
    _expectOp(')');
    _skipNewlines();
    return FunctionDef(name, _command());
  }

  /// Collects the words of `[[ ... ]]`, turning operators back into words.
  void _doubleBracket(List<Word> words) {
    while (true) {
      final t = _peek;
      if (t == null) throw const ShellSyntaxError("syntax error: unexpected end of file, expected `]]'");
      _p++;
      if (t is WordToken) {
        words.add(t.word);
        if (t.word.plain == ']]') return;
      } else if (t is OpToken && const {'&&', '||', '(', ')', '<', '>'}.contains(t.op)) {
        words.add(Word.literal(t.op));
      } else {
        _p--;
        throw _unexpected();
      }
    }
  }

  Assignment? _assignment(Word w) {
    if (w.parts.isEmpty) return null;
    final first = w.parts.first;
    if (first is! LiteralPart || first.quoted) return null;
    final m = _assignRe.firstMatch(first.text);
    if (m == null) return null;
    final rest = first.text.substring(m.end);
    return Assignment(
      m.group(1)!,
      Word([if (rest.isNotEmpty) LiteralPart(rest), ...w.parts.skip(1)]),
      append: m.group(2) == '+',
    );
  }
}
