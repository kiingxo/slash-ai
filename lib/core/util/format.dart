import 'dart:math' as math;

/// Short id, unique enough for local records (sessions, servers, runbooks).
String newId() {
  final rand = math.Random();
  final time = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
  final salt = rand.nextInt(1 << 32).toRadixString(36).padLeft(6, '0');
  return '$time$salt';
}

/// "just now", "5m", "3h", "2d", "4w", "Mar 3".
String timeAgo(DateTime? time, {DateTime? now}) {
  if (time == null) return '';
  final diff = (now ?? DateTime.now()).difference(time);
  if (diff.inSeconds < 45) return 'just now';
  if (diff.inMinutes < 60) return '${diff.inMinutes}m';
  if (diff.inHours < 24) return '${diff.inHours}h';
  if (diff.inDays < 7) return '${diff.inDays}d';
  if (diff.inDays < 35) return '${diff.inDays ~/ 7}w';
  const months = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];
  return '${months[time.month - 1]} ${time.day}';
}

String formatDuration(Duration d) {
  if (d.inHours > 0) return '${d.inHours}h ${d.inMinutes % 60}m';
  if (d.inMinutes > 0) return '${d.inMinutes}m ${d.inSeconds % 60}s';
  return '${d.inSeconds}s';
}

String formatBytes(num bytes) {
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  return '${value.toStringAsFixed(value >= 10 || unit == 0 ? 0 : 1)} ${units[unit]}';
}

String compactNumber(int n) {
  if (n >= 1000000) return '${(n / 1000000).toStringAsFixed(1)}M';
  if (n >= 1000) return '${(n / 1000).toStringAsFixed(1)}k';
  return '$n';
}

String truncate(String text, int max) =>
    text.length <= max ? text : '${text.substring(0, max - 1)}…';

/// Guesses a highlight.js language id from a file path.
String languageForPath(String path) {
  final name = path.split('/').last.toLowerCase();
  if (name == 'dockerfile') return 'dockerfile';
  if (name == 'makefile') return 'makefile';
  final ext = name.contains('.') ? name.split('.').last : '';
  return switch (ext) {
    'dart' => 'dart',
    'js' || 'mjs' || 'cjs' || 'jsx' => 'javascript',
    'ts' || 'tsx' => 'typescript',
    'py' => 'python',
    'rb' => 'ruby',
    'go' => 'go',
    'rs' => 'rust',
    'java' => 'java',
    'kt' || 'kts' => 'kotlin',
    'swift' => 'swift',
    'c' || 'h' => 'c',
    'cc' || 'cpp' || 'hpp' => 'cpp',
    'cs' => 'csharp',
    'php' => 'php',
    'json' => 'json',
    'yml' || 'yaml' => 'yaml',
    'md' || 'markdown' => 'markdown',
    'html' || 'htm' => 'xml',
    'xml' || 'svg' => 'xml',
    'css' || 'scss' => 'css',
    'sh' || 'bash' || 'zsh' => 'bash',
    'sql' => 'sql',
    'toml' => 'ini',
    'gradle' => 'gradle',
    _ => 'plaintext',
  };
}
