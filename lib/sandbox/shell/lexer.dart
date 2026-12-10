/// Splits shell source into words and operators.
library;

import 'ast.dart';
import 'escapes.dart';

/// A lexical token.
sealed class Token {
  const Token();
}

/// A word, with its quoting preserved for later expansion.
final class WordToken extends Token {
  const WordToken(this.word);
  final Word word;
}

/// An operator such as `|`, `&&`, `2>`, a newline, or `((expr))` (in [text]).
final class OpToken extends Token {
  const OpToken(this.op, {this.fd, this.hereDoc, this.text});
  final String op;
  final int? fd;
  final HereDoc? hereDoc;
  final String? text;
}

bool _isDigit(String c) => c.codeUnitAt(0) >= 0x30 && c.codeUnitAt(0) <= 0x39;

bool _isNameStart(String c) => RegExp(r'[A-Za-z_]').hasMatch(c);

bool _isNameChar(String c) => RegExp(r'[A-Za-z0-9_]').hasMatch(c);

/// Tokenizer for the sandbox shell language.
class Lexer {
  Lexer._(this._src);

  final String _src;
  int _i = 0;
  final List<HereDoc> _pending = [];
  final List<Token> _tokens = [];

  static const _ops = [
    '&>>', '<<<', '<<-', '&&', '||', ';;', '>>', '&>', '>&', '<&', '<<', '>|', '|&', //
    '|', '&', ';', '(', ')', '<', '>',
  ];

  /// Tokenizes a whole program.
  static List<Token> tokenize(String src) => Lexer._(src)._run();

  /// Parses the operand of `${name:-operand}`: quotes are honoured but blanks
  /// and operators are ordinary characters.
  static Word parseOperand(String text) => Lexer._(text)._readWord(operand: true);

  /// Parses text where only `$`, `` ` `` and backslash are special, as in an
  /// unquoted here-document body or an arithmetic expression.
  static Word parseHereDoc(String text) => Lexer._(text)._readHereDocWord();

  List<Token> _run() {
    while (true) {
      _skipBlanks();
      if (_i >= _src.length) break;
      final c = _src[_i];
      if (c == '#') {
        while (_i < _src.length && _src[_i] != '\n') {
          _i++;
        }
        continue;
      }
      if (c == '\n') {
        _i++;
        _tokens.add(const OpToken('\n'));
        _readHereDocs();
        continue;
      }
      if (_tryOperator()) continue;
      _tokens.add(WordToken(_readWord()));
    }
    _readHereDocs();
    return _tokens;
  }

  void _skipBlanks() {
    while (_i < _src.length) {
      final c = _src[_i];
      if (c == ' ' || c == '\t' || c == '\r') {
        _i++;
      } else if (c == r'\' && _i + 1 < _src.length && _src[_i + 1] == '\n') {
        _i += 2;
      } else {
        break;
      }
    }
  }

  bool _tryOperator() {
    var j = _i;
    while (j < _src.length && _isDigit(_src[j])) {
      j++;
    }
    int? fd;
    if (j > _i && j < _src.length && (_src[j] == '<' || _src[j] == '>')) {
      fd = int.parse(_src.substring(_i, j));
    }
    final start = fd != null ? j : _i;
    if (fd == null && _src.startsWith('((', _i)) {
      final end = _findArithEnd(_i + 2);
      if (end != null) {
        _tokens.add(OpToken('((', text: _src.substring(_i + 2, end)));
        _i = end + 2;
        return true;
      }
    }
    for (final op in _ops) {
      if (!_src.startsWith(op, start)) continue;
      if (fd != null && !(op.startsWith('<') || op.startsWith('>'))) return false;
      _i = start + op.length;
      if (op == '<<' || op == '<<-') {
        _hereDoc(op, fd);
      } else {
        _tokens.add(OpToken(op, fd: fd));
      }
      return true;
    }
    return false;
  }

  /// Index of the `))` closing an arithmetic expression that starts at [from].
  int? _findArithEnd(int from) {
    var depth = 0;
    for (var j = from; j < _src.length; j++) {
      final c = _src[j];
      if (c == '(') {
        depth++;
      } else if (c == ')') {
        if (depth == 0) return j + 1 < _src.length && _src[j + 1] == ')' ? j : null;
        depth--;
      } else if (c == '\n' && depth == 0) {
        return null;
      }
    }
    return null;
  }

  void _hereDoc(String op, int? fd) {
    _skipBlanks();
    if (_i >= _src.length || _src[_i] == '\n') {
      throw const ShellSyntaxError("syntax error near unexpected token `newline'");
    }
    final w = _readWord();
    final delim = StringBuffer();
    var quoted = false;
    for (final p in w.parts) {
      quoted |= p.quoted;
      delim.write(switch (p) {
        LiteralPart(:final text) => text,
        ParamPart(:final expr) => '\$$expr',
        CommandSubPart(:final source) => '\$($source)',
        ArithPart(:final expr) => '\$(($expr))',
      });
    }
    final doc = HereDoc(delim.toString(), expand: !quoted, stripTabs: op == '<<-');
    _pending.add(doc);
    _tokens.add(OpToken(op, fd: fd, hereDoc: doc));
  }

  void _readHereDocs() {
    for (final doc in _pending) {
      final b = StringBuffer();
      while (_i < _src.length) {
        var end = _src.indexOf('\n', _i);
        final hasNewline = end >= 0;
        if (!hasNewline) end = _src.length;
        var line = _src.substring(_i, end);
        _i = hasNewline ? end + 1 : end;
        if (doc.stripTabs) line = line.replaceFirst(RegExp(r'^\t+'), '');
        if (line == doc.delimiter || line.trimRight() == doc.delimiter) break;
        b
          ..write(line)
          ..write('\n');
      }
      doc.body = b.toString();
    }
    _pending.clear();
  }

  Word _readWord({bool operand = false}) {
    final parts = <WordPart>[];
    final lit = StringBuffer();
    var litQuoted = false;
    void flush() {
      if (lit.isNotEmpty) {
        parts.add(LiteralPart(lit.toString(), quoted: litQuoted));
        lit.clear();
      }
    }

    void add(String s, bool quoted) {
      if (s.isEmpty) return;
      if (lit.isNotEmpty && litQuoted != quoted) flush();
      litQuoted = quoted;
      lit.write(s);
    }

    void addPart(WordPart p) {
      flush();
      parts.add(p);
    }

    void emptyQuote() {
      flush();
      parts.add(const LiteralPart('', quoted: true));
    }

    final start = _i;
    while (_i < _src.length) {
      final c = _src[_i];
      if (!operand && (c == ' ' || c == '\t' || c == '\r' || c == '\n' || '|&;<>()'.contains(c))) break;
      switch (c) {
        case "'":
          final end = _src.indexOf("'", _i + 1);
          if (end < 0) throw const ShellSyntaxError("unexpected EOF while looking for matching `''");
          if (end == _i + 1) {
            emptyQuote();
          } else {
            add(_src.substring(_i + 1, end), true);
          }
          _i = end + 1;
        case '"':
          _i++;
          final before = parts.length + lit.length;
          _readDouble(add, addPart);
          if (parts.length + lit.length == before) emptyQuote();
        case r'\':
          if (_i + 1 >= _src.length) {
            add(r'\', false);
            _i++;
          } else if (_src[_i + 1] == '\n') {
            _i += 2;
          } else {
            add(_src[_i + 1], true);
            _i += 2;
          }
        case r'$':
          _readDollar(quoted: false, add: add, addPart: addPart);
        case '`':
          addPart(CommandSubPart(_readBacktick()));
        case '~' when !operand && _i == start && _tildeEnds(_i + 1):
          addPart(const ParamPart('HOME', quoted: true));
          _i++;
        default:
          add(c, false);
          _i++;
      }
    }
    flush();
    return Word(parts);
  }

  bool _tildeEnds(int j) => j >= _src.length || ' \t\n/|&;<>()'.contains(_src[j]);

  void _readDouble(void Function(String, bool) add, void Function(WordPart) addPart) {
    while (true) {
      if (_i >= _src.length) throw const ShellSyntaxError('unexpected EOF while looking for matching `"\'');
      final c = _src[_i];
      if (c == '"') {
        _i++;
        return;
      }
      if (c == r'\' && _i + 1 < _src.length && '\$`"\\\n'.contains(_src[_i + 1])) {
        if (_src[_i + 1] != '\n') add(_src[_i + 1], true);
        _i += 2;
      } else if (c == r'$') {
        _readDollar(quoted: true, add: add, addPart: addPart);
      } else if (c == '`') {
        addPart(CommandSubPart(_readBacktick(), quoted: true));
      } else {
        add(c, true);
        _i++;
      }
    }
  }

  Word _readHereDocWord() {
    final parts = <WordPart>[];
    final lit = StringBuffer();
    void add(String s, bool quoted) => lit.write(s);
    void addPart(WordPart p) {
      if (lit.isNotEmpty) {
        parts.add(LiteralPart(lit.toString(), quoted: true));
        lit.clear();
      }
      parts.add(p);
    }

    while (_i < _src.length) {
      final c = _src[_i];
      if (c == r'\' && _i + 1 < _src.length && '\$`\\'.contains(_src[_i + 1])) {
        lit.write(_src[_i + 1]);
        _i += 2;
      } else if (c == r'\' && _i + 1 < _src.length && _src[_i + 1] == '\n') {
        _i += 2;
      } else if (c == r'$') {
        _readDollar(quoted: true, add: add, addPart: addPart);
      } else if (c == '`') {
        addPart(CommandSubPart(_readBacktick(), quoted: true));
      } else {
        lit.write(c);
        _i++;
      }
    }
    if (lit.isNotEmpty || parts.isEmpty) parts.add(LiteralPart(lit.toString(), quoted: true));
    return Word(parts);
  }

  void _readDollar({
    required bool quoted,
    required void Function(String, bool) add,
    required void Function(WordPart) addPart,
  }) {
    final n = _i + 1 < _src.length ? _src[_i + 1] : '';
    if (n == '(') {
      if (_src.startsWith('((', _i + 1)) {
        final end = _findArithEnd(_i + 3);
        if (end != null) {
          addPart(ArithPart(_src.substring(_i + 3, end), quoted: quoted));
          _i = end + 2;
          return;
        }
      }
      final end = _matchClose(_i + 2, '(', ')');
      addPart(CommandSubPart(_src.substring(_i + 2, end), quoted: quoted));
      _i = end + 1;
    } else if (n == '{') {
      final end = _matchClose(_i + 2, '{', '}');
      addPart(ParamPart(_src.substring(_i + 2, end), quoted: quoted));
      _i = end + 1;
    } else if (n == "'" && !quoted) {
      var j = _i + 2;
      while (j < _src.length && _src[j] != "'") {
        j += _src[j] == r'\' ? 2 : 1;
      }
      if (j >= _src.length) throw const ShellSyntaxError("unexpected EOF while looking for matching `''");
      final (text, _) = decodeEscapes(_src.substring(_i + 2, j), mode: EscapeMode.ansiC);
      if (text.isEmpty) {
        addPart(const LiteralPart('', quoted: true));
      } else {
        add(text, true);
      }
      _i = j + 1;
    } else if (n == '"' && !quoted) {
      _i++; // `$"..."` is a plain double-quoted string.
    } else if (n.isNotEmpty && _isNameStart(n)) {
      var j = _i + 1;
      while (j < _src.length && _isNameChar(_src[j])) {
        j++;
      }
      addPart(ParamPart(_src.substring(_i + 1, j), quoted: quoted));
      _i = j;
    } else if (n.isNotEmpty && (_isDigit(n) || '?\$#@*!-'.contains(n))) {
      addPart(ParamPart(n, quoted: quoted));
      _i += 2;
    } else {
      add(r'$', quoted);
      _i++;
    }
  }

  /// Index of the [close] that balances an already-consumed [open].
  int _matchClose(int from, String open, String close) {
    var depth = 1;
    var j = from;
    while (j < _src.length) {
      final c = _src[j];
      if (c == r'\') {
        j += 2;
        continue;
      }
      if (c == "'" && open == '(') {
        final end = _src.indexOf("'", j + 1);
        if (end < 0) break;
        j = end + 1;
        continue;
      }
      if (c == '"') {
        j++;
        while (j < _src.length && _src[j] != '"') {
          j += _src[j] == r'\' ? 2 : 1;
        }
        j++;
        continue;
      }
      if (c == open) depth++;
      if (c == close && --depth == 0) return j;
      j++;
    }
    throw ShellSyntaxError("unexpected EOF while looking for matching `$close'");
  }

  String _readBacktick() {
    final b = StringBuffer();
    var j = _i + 1;
    while (j < _src.length && _src[j] != '`') {
      if (_src[j] == r'\' && j + 1 < _src.length && '`\\\$'.contains(_src[j + 1])) {
        b.write(_src[j + 1]);
        j += 2;
      } else {
        b.write(_src[j]);
        j++;
      }
    }
    if (j >= _src.length) throw const ShellSyntaxError('unexpected EOF while looking for matching ``\'');
    _i = j + 1;
    return b.toString();
  }
}
