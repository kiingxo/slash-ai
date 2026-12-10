/// A small, jailed filesystem the agent and the sandbox shell work in.
///
/// Every path is workspace-relative and POSIX-style (`lib/main.dart`); the
/// empty string is the root. Nothing can address anything above the root:
/// `..` clamps at it, like a chroot.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'vfs_disk_stub.dart' if (dart.library.io) 'vfs_disk_io.dart' as disk;

class VfsStat {
  const VfsStat({required this.path, required this.isDir, this.size = 0, required this.modified});

  final String path;
  final bool isDir;
  final int size;
  final DateTime modified;

  String get name => VfsPath.basename(path);
}

class VfsException implements Exception {
  const VfsException(this.message);
  final String message;

  @override
  String toString() => message;
}

abstract class Vfs {
  const Vfs();

  /// A filesystem rooted at an absolute directory on disk. Throws on web.
  factory Vfs.disk(String rootPath) => disk.diskVfs(rootPath);

  /// Absolute root on disk, or null for in-memory filesystems.
  String? get hostRoot => null;

  Future<Uint8List?> readBytes(String path);

  /// Writes [bytes], creating parent directories.
  Future<void> writeBytes(String path, List<int> bytes);

  Future<VfsStat?> stat(String path);

  /// Direct children of [dir], sorted by name.
  Future<List<VfsStat>> list(String dir);

  Future<void> mkdir(String path);

  /// Deletes a file, or a directory when [recursive]. False when absent.
  Future<bool> delete(String path, {bool recursive = false});

  Future<void> rename(String from, String to);

  /// Every entry under [dir], depth first, sorted. [skip] prunes directories.
  Stream<VfsStat> walk(String dir, {bool Function(String path)? skip}) async* {
    for (final e in await list(dir)) {
      if (e.isDir && (skip?.call(e.path) ?? false)) continue;
      yield e;
      if (e.isDir) yield* walk(e.path, skip: skip);
    }
  }

  Future<bool> exists(String path) async => await stat(path) != null;

  Future<String?> readText(String path) async {
    final b = await readBytes(path);
    return b == null ? null : utf8.decode(b, allowMalformed: true);
  }

  Future<void> writeText(String path, String text) => writeBytes(path, utf8.encode(text));
}

/// Path helpers for workspace-relative POSIX paths.
abstract final class VfsPath {
  /// Resolves [input] against [cwd]; absolute inputs start at the root.
  /// `.` and `..` are folded, and `..` never climbs above the root.
  static String resolve(String cwd, String input) {
    final parts = <String>[];
    final start = input.startsWith('/') ? '' : cwd;
    for (final seg in [...start.split('/'), ...input.split('/')]) {
      if (seg.isEmpty || seg == '.') continue;
      if (seg == '..') {
        if (parts.isNotEmpty) parts.removeLast();
      } else {
        parts.add(seg);
      }
    }
    return parts.join('/');
  }

  static String normalize(String path) => resolve('', path);

  static String join(String a, String b) => a.isEmpty ? b : (b.isEmpty ? a : '$a/$b');

  static String dirname(String path) {
    final i = path.lastIndexOf('/');
    return i < 0 ? '' : path.substring(0, i);
  }

  static String basename(String path) {
    final i = path.lastIndexOf('/');
    return i < 0 ? path : path.substring(i + 1);
  }

  static String extension(String path) {
    final name = basename(path);
    final i = name.lastIndexOf('.');
    return i <= 0 ? '' : name.substring(i + 1);
  }

  /// Display form: `/` for the root, `/a/b` otherwise.
  static String display(String path) => '/$path';

  static bool isWithin(String parent, String child) =>
      parent.isEmpty || child == parent || child.startsWith('$parent/');
}

/// Heuristic: NUL byte in the first 8 KB means binary.
bool looksBinary(List<int> bytes) {
  final n = bytes.length < 8000 ? bytes.length : 8000;
  for (var i = 0; i < n; i++) {
    if (bytes[i] == 0) return true;
  }
  return false;
}

/// In-memory filesystem, used on the web and in tests.
class MemoryVfs extends Vfs {
  MemoryVfs([Map<String, String>? files]) {
    files?.forEach((p, text) => _put(VfsPath.normalize(p), Uint8List.fromList(utf8.encode(text))));
  }

  final Map<String, Uint8List> _files = {};
  final Map<String, DateTime> _times = {};
  final Set<String> _dirs = {''};

  void _put(String path, Uint8List bytes) {
    _ensureDirs(VfsPath.dirname(path));
    _files[path] = bytes;
    _times[path] = DateTime.now();
  }

  void _ensureDirs(String dir) {
    var d = dir;
    while (true) {
      if (_files.containsKey(d)) throw VfsException('Not a directory: /$d');
      _dirs.add(d);
      if (d.isEmpty) break;
      d = VfsPath.dirname(d);
    }
  }

  @override
  Future<Uint8List?> readBytes(String path) async {
    final p = VfsPath.normalize(path);
    if (_dirs.contains(p)) throw VfsException('Is a directory: /$p');
    return _files[p];
  }

  @override
  Future<void> writeBytes(String path, List<int> bytes) async {
    final p = VfsPath.normalize(path);
    if (p.isEmpty || _dirs.contains(p)) throw VfsException('Is a directory: /$p');
    _put(p, Uint8List.fromList(bytes));
  }

  @override
  Future<VfsStat?> stat(String path) async {
    final p = VfsPath.normalize(path);
    if (_dirs.contains(p)) return VfsStat(path: p, isDir: true, modified: _times[p] ?? DateTime(2000));
    final f = _files[p];
    if (f == null) return null;
    return VfsStat(path: p, isDir: false, size: f.length, modified: _times[p]!);
  }

  @override
  Future<List<VfsStat>> list(String dir) async {
    final d = VfsPath.normalize(dir);
    if (!_dirs.contains(d)) {
      throw VfsException(_files.containsKey(d) ? 'Not a directory: /$d' : 'No such directory: /$d');
    }
    final out = <VfsStat>[];
    for (final sub in _dirs) {
      if (sub.isNotEmpty && VfsPath.dirname(sub) == d) {
        out.add(VfsStat(path: sub, isDir: true, modified: _times[sub] ?? DateTime(2000)));
      }
    }
    _files.forEach((p, b) {
      if (VfsPath.dirname(p) == d) out.add(VfsStat(path: p, isDir: false, size: b.length, modified: _times[p]!));
    });
    return out..sort((a, b) => a.name.compareTo(b.name));
  }

  @override
  Future<void> mkdir(String path) async => _ensureDirs(VfsPath.normalize(path));

  @override
  Future<bool> delete(String path, {bool recursive = false}) async {
    final p = VfsPath.normalize(path);
    if (_files.remove(p) != null) {
      _times.remove(p);
      return true;
    }
    if (!_dirs.contains(p) || p.isEmpty) return false;
    final inside = [..._files.keys, ..._dirs].where((x) => x != p && VfsPath.isWithin(p, x)).toList();
    if (inside.isNotEmpty && !recursive) throw VfsException('Directory not empty: /$p');
    for (final x in inside) {
      _files.remove(x);
      _dirs.remove(x);
      _times.remove(x);
    }
    _dirs.remove(p);
    return true;
  }

  @override
  Future<void> rename(String from, String to) async {
    final a = VfsPath.normalize(from);
    final b = VfsPath.normalize(to);
    if (a == b) return;
    if (_files.containsKey(a)) {
      _put(b, _files.remove(a)!);
      _times.remove(a);
      return;
    }
    if (!_dirs.contains(a) || a.isEmpty) throw VfsException('No such file or directory: /$a');
    if (VfsPath.isWithin(a, b)) throw VfsException('Cannot move /$a into itself');
    _ensureDirs(b);
    for (final d in _dirs.where((x) => x != a && VfsPath.isWithin(a, x)).toList()) {
      _dirs
        ..remove(d)
        ..add('$b${d.substring(a.length)}');
    }
    for (final f in _files.keys.where((x) => VfsPath.isWithin(a, x)).toList()) {
      _put('$b${f.substring(a.length)}', _files.remove(f)!);
      _times.remove(f);
    }
    _dirs.remove(a);
  }
}
