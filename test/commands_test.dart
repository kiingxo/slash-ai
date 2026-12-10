import 'package:flutter_test/flutter_test.dart';
import 'package:slash/commands/registry.dart';

void main() {
  test('every name and alias resolves to one command', () {
    expect(findCommand('ops')!.title, 'Fleet');
    expect(findCommand('agent')!.title, 'Agent sessions');
    expect(findCommand('ask-ops')!.title, 'Ask the ops agent');
    expect(findCommand('sentinel')!.name, 'sentinel');
    expect(findCommand('ssh')!.name, 'ssh');
    expect(findCommand('term')!.name, 'ssh');
    expect(findCommand('status')!.name, 'server');
    final names = <String>{};
    for (final c in builtInCommands) {
      for (final n in [c.name, ...c.aliases]) {
        expect(names.add(n), isTrue, reason: 'duplicate command name or alias: $n');
      }
    }
  });
}
