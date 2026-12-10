/// Integer arithmetic for `$(( ))`, `(( ))` and `for (( ))`.
library;

/// Evaluates shell arithmetic. Errors are thrown as [FormatException].
class Arith {
  Arith({required this.read, required this.write});

  /// Reads a variable as an integer (unset or non-numeric reads as 0).
  final int Function(String name) read;
  final void Function(String name, int value) write;

  List<String> _toks = const [];
  int _p = 0;

  static final _tokenRe = RegExp(
    r'\s*(0[xX][0-9a-fA-F]+|\d+|[A-Za-z_][A-Za-z0-9_]*|\*\*=?|<<=?|>>=?|\+\+|--|&&|\|\||[<>=!]=|[-+*/%&|^]=|[-+*/%()<>!~?:,&|^=])',
  );

  /// Evaluates [src]; an empty expression is 0.
  int eval(String src) {
    _toks = _tokenize(src);
    _p = 0;
    if (_toks.isEmpty) return 0;
    final e = _comma();
    if (_p < _toks.length) throw FormatException('syntax error in expression (error token is "${_toks[_p]}")');
    return e();
  }

  List<String> _tokenize(String src) {
    final out = <String>[];
    var i = 0;
    while (i < src.length) {
      final m = _tokenRe.matchAsPrefix(src, i);
      if (m == null) {
        if (src.substring(i).trim().isEmpty) break;
        throw FormatException(
          'syntax error: invalid arithmetic operator (error token is "${src.substring(i).trim()}")',
        );
      }
      out.add(m.group(1)!);
      i = m.end;
    }
    return out;
  }

  String? get _peek => _p < _toks.length ? _toks[_p] : null;

  bool _accept(String t) {
    if (_peek != t) return false;
    _p++;
    return true;
  }

  static bool _isName(String? t) => t != null && RegExp(r'^[A-Za-z_]').hasMatch(t);

  int Function() _comma() {
    var e = _assign();
    while (_accept(',')) {
      final a = e;
      final b = _assign();
      e = () {
        a();
        return b();
      };
    }
    return e;
  }

  static const _assignOps = {'=', '+=', '-=', '*=', '/=', '%=', '<<=', '>>=', '&=', '|=', '^=', '**='};

  int Function() _assign() {
    final name = _peek;
    if (_isName(name) && _p + 1 < _toks.length && _assignOps.contains(_toks[_p + 1])) {
      final op = _toks[_p + 1];
      _p += 2;
      final rhs = _assign();
      return () {
        final r = rhs();
        final v = op == '=' ? r : _binary(op.substring(0, op.length - 1), read(name!), r);
        write(name!, v);
        return v;
      };
    }
    return _ternary();
  }

  int Function() _ternary() {
    final c = _binaryLevel(0);
    if (!_accept('?')) return c;
    final a = _assign();
    if (!_accept(':')) throw const FormatException("syntax error: expected `:'");
    final b = _assign();
    return () => c() != 0 ? a() : b();
  }

  static const _levels = [
    ['||'],
    ['&&'],
    ['|'],
    ['^'],
    ['&'],
    ['==', '!='],
    ['<', '<=', '>', '>='],
    ['<<', '>>'],
    ['+', '-'],
    ['*', '/', '%'],
  ];

  int Function() _binaryLevel(int level) {
    if (level >= _levels.length) return _power();
    var e = _binaryLevel(level + 1);
    while (_peek != null && _levels[level].contains(_peek)) {
      final op = _toks[_p++];
      final a = e;
      final b = _binaryLevel(level + 1);
      e = switch (op) {
        '&&' => () => a() != 0 && b() != 0 ? 1 : 0,
        '||' => () => a() != 0 || b() != 0 ? 1 : 0,
        _ => () => _binary(op, a(), b()),
      };
    }
    return e;
  }

  int Function() _power() {
    final base = _unary();
    if (!_accept('**')) return base;
    final exp = _power();
    return () => _binary('**', base(), exp());
  }

  int Function() _unary() {
    final t = _peek;
    if (t == '++' || t == '--') {
      _p++;
      final name = _peek;
      if (!_isName(name)) throw FormatException('syntax error: operand expected after $t');
      _p++;
      return () {
        final v = read(name!) + (t == '++' ? 1 : -1);
        write(name, v);
        return v;
      };
    }
    if (t == '-' || t == '+' || t == '!' || t == '~') {
      _p++;
      final e = _unary();
      return switch (t) {
        '-' => () => -e(),
        '!' => () => e() == 0 ? 1 : 0,
        '~' => () => ~e(),
        _ => e,
      };
    }
    return _postfix();
  }

  int Function() _postfix() {
    final t = _peek;
    if (_isName(t) && _p + 1 < _toks.length && (_toks[_p + 1] == '++' || _toks[_p + 1] == '--')) {
      final inc = _toks[_p + 1] == '++';
      _p += 2;
      return () {
        final v = read(t!);
        write(t, v + (inc ? 1 : -1));
        return v;
      };
    }
    return _primary();
  }

  int Function() _primary() {
    final t = _peek;
    if (t == null) throw const FormatException('syntax error: operand expected');
    _p++;
    if (t == '(') {
      final e = _comma();
      if (!_accept(')')) throw const FormatException("syntax error: missing `)'");
      return e;
    }
    if (_isName(t)) return () => read(t);
    final v = t.startsWith('0x') || t.startsWith('0X')
        ? int.tryParse(t.substring(2), radix: 16)
        : (t.length > 1 && t.startsWith('0') ? int.tryParse(t, radix: 8) : int.tryParse(t));
    if (v == null) throw FormatException('syntax error: operand expected (error token is "$t")');
    return () => v;
  }

  static int _binary(String op, int a, int b) {
    switch (op) {
      case '+':
        return a + b;
      case '-':
        return a - b;
      case '*':
        return a * b;
      case '/' || '%':
        if (b == 0) throw const FormatException('division by 0');
        return op == '/' ? a ~/ b : a.remainder(b);
      case '**':
        if (b < 0) throw const FormatException('exponent less than 0');
        var r = 1;
        for (var i = 0; i < b; i++) {
          r *= a;
        }
        return r;
      case '<<':
        return a << b;
      case '>>':
        return a >> b;
      case '&':
        return a & b;
      case '|':
        return a | b;
      case '^':
        return a ^ b;
      case '==':
        return a == b ? 1 : 0;
      case '!=':
        return a != b ? 1 : 0;
      case '<':
        return a < b ? 1 : 0;
      case '<=':
        return a <= b ? 1 : 0;
      case '>':
        return a > b ? 1 : 0;
      case '>=':
        return a >= b ? 1 : 0;
    }
    throw FormatException('unknown operator $op');
  }
}
