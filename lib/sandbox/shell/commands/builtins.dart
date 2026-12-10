/// The full table of builtin commands.
library;

import '../context.dart';
import 'diff.dart';
import 'find.dart';
import 'fs.dart';
import 'grep.dart';
import 'misc.dart';
import 'sed.dart';
import 'text.dart';

/// Every builtin command, keyed by name.
Map<String, ShellCommand> builtinCommands() => {
  ...fsCommands(),
  ...textCommands(),
  ...grepCommands(),
  ...sedCommands(),
  ...findCommands(),
  ...diffCommands(),
  ...miscCommands(),
};
