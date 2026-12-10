/// Backslash-escape decoding shared by `$'...'`, `echo -e` and `printf`.
library;

/// Which dialect of backslash escapes to decode.
enum EscapeMode {
  /// `echo -e` and `printf %b`: octal is written `\0NNN`.
  echo,

  /// A `printf` format string: octal is written `\NNN`.
  printf,

  /// Bash `$'...'` strings.
  ansiC,
}

bool _isOctal(String c) => c.codeUnitAt(0) >= 0x30 && c.codeUnitAt(0) <= 0x37;

bool _isHex(String c) => RegExp(r'[0-9a-fA-F]').hasMatch(c);

/// Decodes backslash escapes in [s]. The flag is true when a `\c` asked for
/// output to stop there.
(String, bool) decodeEscapes(String s, {EscapeMode mode = EscapeMode.echo}) {
  final b = StringBuffer();
  var i = 0;
  while (i < s.length) {
    final c = s[i];
    if (c != r'\' || i + 1 >= s.length) {
      b.write(c);
      i++;
      continue;
    }
    final n = s[i + 1];
    i += 2;
    switch (n) {
      case 'a':
        b.writeCharCode(7);
      case 'b':
        b.writeCharCode(8);
      case 'c':
        return (b.toString(), true);
      case 'e' || 'E':
        b.writeCharCode(27);
      case 'f':
        b.writeCharCode(12);
      case 'n':
        b.write('\n');
      case 'r':
        b.write('\r');
      case 't':
        b.write('\t');
      case 'v':
        b.writeCharCode(11);
      case r'\':
        b.write(r'\');
      case '"' || "'" || '?' when mode != EscapeMode.echo:
        b.write(n);
      case 'x' || 'u' || 'U':
        final max = n == 'x' ? 2 : (n == 'u' ? 4 : 8);
        var j = i;
        while (j < s.length && j - i < max && _isHex(s[j])) {
          j++;
        }
        if (j == i) {
          b.write('\\$n');
        } else {
          b.writeCharCode(int.parse(s.substring(i, j), radix: 16));
          i = j;
        }
      default:
        if (_isOctal(n) && (mode != EscapeMode.echo || n == '0')) {
          // In echo mode the leading 0 is a marker, followed by up to 3 digits.
          var j = mode == EscapeMode.echo ? i : i - 1;
          final start = j;
          while (j < s.length && j - start < 3 && _isOctal(s[j])) {
            j++;
          }
          b.writeCharCode(j == start ? 0 : int.parse(s.substring(start, j), radix: 8) & 0xff);
          i = j;
        } else {
          b.write('\\$n');
        }
    }
  }
  return (b.toString(), false);
}
