import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:http/http.dart' as http;

import '../github/models.dart';
import 'vfs.dart';

class CheckoutProgress {
  const CheckoutProgress(this.stage, {this.done = 0, this.total = 0});

  final String stage;
  final int done;
  final int total;
}

/// Downloads [repo] at [ref] as a tarball and writes it into both [base]
/// (pristine copy used for diffs) and [work] (the agent's working tree).
/// Returns the number of files written.
Future<int> checkoutTarball({
  required String token,
  required RepoRef repo,
  required String ref,
  required Vfs base,
  required Vfs work,
  void Function(CheckoutProgress p)? onProgress,
  http.Client? client,
  String apiBase = 'https://api.github.com',
  int maxFileBytes = 2 * 1024 * 1024,
}) async {
  final c = client ?? http.Client();
  try {
    onProgress?.call(const CheckoutProgress('Downloading'));
    final res = await c.get(
      Uri.parse('$apiBase/repos/${repo.owner}/${repo.name}/tarball/${Uri.encodeComponent(ref)}'),
      headers: {
        'Authorization': 'Bearer $token',
        'Accept': 'application/vnd.github+json',
        'X-GitHub-Api-Version': '2022-11-28',
      },
    );
    if (res.statusCode != 200) {
      throw VfsException('GitHub returned ${res.statusCode} for the ${repo.fullName} tarball.');
    }
    onProgress?.call(const CheckoutProgress('Unpacking'));
    final files = extractTarGz(res.bodyBytes, maxFileBytes: maxFileBytes);
    var i = 0;
    for (final MapEntry(key: path, value: bytes) in files.entries) {
      await base.writeBytes(path, bytes);
      await work.writeBytes(path, bytes);
      if (++i % 50 == 0) onProgress?.call(CheckoutProgress('Writing files', done: i, total: files.length));
    }
    return files.length;
  } finally {
    if (client == null) c.close();
  }
}

/// Unpacks a GitHub-style tarball, dropping the top-level `owner-repo-sha/`
/// directory and files larger than [maxFileBytes].
Map<String, Uint8List> extractTarGz(List<int> gz, {int maxFileBytes = 2 * 1024 * 1024}) {
  final tar = TarDecoder().decodeBytes(GZipDecoder().decodeBytes(gz));
  final out = <String, Uint8List>{};
  for (final f in tar.files) {
    if (!f.isFile) continue;
    final slash = f.name.indexOf('/');
    final path = VfsPath.normalize(slash < 0 ? f.name : f.name.substring(slash + 1));
    if (path.isEmpty || f.size > maxFileBytes) continue;
    out[path] = f.readBytes() ?? Uint8List(0);
  }
  return out;
}

/// Unpacks a `.tar.gz` whose paths are relative (`./a/b`), keeping them.
Map<String, Uint8List> extractTarGzFlat(List<int> gz) {
  final tar = TarDecoder().decodeBytes(GZipDecoder().decodeBytes(gz));
  return {
    for (final f in tar.files)
      if (f.isFile && VfsPath.normalize(f.name).isNotEmpty) VfsPath.normalize(f.name): f.readBytes() ?? Uint8List(0),
  };
}

/// Packs [files] into a `.tar.gz`.
Uint8List packTarGz(Map<String, List<int>> files) {
  final archive = Archive();
  files.forEach((path, bytes) => archive.addFile(ArchiveFile.bytes(path, bytes)));
  return GZipEncoder().encodeBytes(TarEncoder().encodeBytes(archive));
}
