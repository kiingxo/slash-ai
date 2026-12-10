import 'dart:io';
import 'dart:typed_data';

import 'vfs.dart';

Vfs diskVfs(String rootPath) => DiskVfs(rootPath);

/// A [Vfs] backed by a directory. Paths are resolved inside the root and
/// symlinks that point outside it are refused.
class DiskVfs extends Vfs {
  DiskVfs(String rootPath) : root = Directory(rootPath).absolute.path {
    Directory(root).createSync(recursive: true);
  }

  final String root;
  late final String _realRoot = Directory(root).resolveSymbolicLinksSync();

  @override
  String get hostRoot => root;

  String _abs(String path) {
    final p = VfsPath.normalize(path);
    return p.isEmpty ? root : '$root/$p';
  }

  /// Rejects paths whose real location is outside the root (via symlinks).
  String _checked(String path) {
    final abs = _abs(path);
    if (FileSystemEntity.typeSync(abs, followLinks: false) == FileSystemEntityType.notFound) {
      // Check the closest existing parent instead.
      var dir = Directory(abs).parent;
      while (!dir.existsSync() && dir.path.length > root.length) {
        dir = dir.parent;
      }
      _ensureInside(dir.resolveSymbolicLinksSync(), path);
      return abs;
    }
    _ensureInside(File(abs).resolveSymbolicLinksSync(), path);
    return abs;
  }

  void _ensureInside(String real, String path) {
    if (real != _realRoot && !real.startsWith('$_realRoot/')) {
      throw VfsException('Outside the workspace: /${VfsPath.normalize(path)}');
    }
  }

  String _rel(String abs) => abs.length <= root.length ? '' : abs.substring(root.length + 1);

  @override
  Future<Uint8List?> readBytes(String path) async {
    final abs = _checked(path);
    final type = FileSystemEntity.typeSync(abs);
    if (type == FileSystemEntityType.notFound) return null;
    if (type == FileSystemEntityType.directory) throw VfsException('Is a directory: /${VfsPath.normalize(path)}');
    return File(abs).readAsBytes();
  }

  @override
  Future<void> writeBytes(String path, List<int> bytes) async {
    if (VfsPath.normalize(path).isEmpty) throw const VfsException('Is a directory: /');
    final abs = _checked(path);
    if (FileSystemEntity.isDirectorySync(abs)) throw VfsException('Is a directory: /${VfsPath.normalize(path)}');
    final f = File(abs);
    await f.parent.create(recursive: true);
    await f.writeAsBytes(bytes, flush: false);
  }

  @override
  Future<VfsStat?> stat(String path) async {
    final abs = _checked(path);
    final s = await FileStat.stat(abs);
    if (s.type == FileSystemEntityType.notFound) return null;
    return VfsStat(
      path: VfsPath.normalize(path),
      isDir: s.type == FileSystemEntityType.directory,
      size: s.size,
      modified: s.modified,
    );
  }

  @override
  Future<List<VfsStat>> list(String dir) async {
    final abs = _checked(dir);
    final d = Directory(abs);
    if (!d.existsSync()) {
      throw VfsException(
        File(abs).existsSync() ? 'Not a directory: /${VfsPath.normalize(dir)}' : 'No such directory: /${VfsPath.normalize(dir)}',
      );
    }
    final out = <VfsStat>[];
    await for (final e in d.list(followLinks: false)) {
      final s = await e.stat();
      out.add(VfsStat(
        path: _rel(e.path),
        isDir: s.type == FileSystemEntityType.directory,
        size: s.size,
        modified: s.modified,
      ));
    }
    return out..sort((a, b) => a.name.compareTo(b.name));
  }

  @override
  Future<void> mkdir(String path) async => Directory(_checked(path)).create(recursive: true);

  @override
  Future<bool> delete(String path, {bool recursive = false}) async {
    if (VfsPath.normalize(path).isEmpty) throw const VfsException('Refusing to delete the workspace root');
    final abs = _checked(path);
    final type = FileSystemEntity.typeSync(abs, followLinks: false);
    switch (type) {
      case FileSystemEntityType.notFound:
        return false;
      case FileSystemEntityType.directory:
        final d = Directory(abs);
        if (!recursive && d.listSync().isNotEmpty) throw VfsException('Directory not empty: /${VfsPath.normalize(path)}');
        await d.delete(recursive: true);
      case FileSystemEntityType.link:
        await Link(abs).delete();
      default:
        await File(abs).delete();
    }
    return true;
  }

  @override
  Future<void> rename(String from, String to) async {
    final a = _checked(from);
    final b = _checked(to);
    await Directory(b).parent.create(recursive: true);
    if (FileSystemEntity.isDirectorySync(a)) {
      await Directory(a).rename(b);
    } else {
      await File(a).rename(b);
    }
  }
}
