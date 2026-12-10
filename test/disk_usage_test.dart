import 'package:flutter_test/flutter_test.dart';
import 'package:slash/ops/disk_usage.dart';

void main() {
  test('parses df, points at the deepest culprit and finds reclaimable space', () {
    const gb = 1024 * 1024 * 1024;
    final r = parseDisk('''
@@df
/dev/sda1 ${50 * gb} ${47 * gb} ${3 * gb} 94% /
/dev/sda15 109422592 6000000 100000000 6% /boot/efi
@@inodes
/dev/sda1 3200000 400000 2800000 13% /
@@dirs
${47 * gb} /
${30 * gb} /var
${28 * gb} /var/lib
${27 * gb} /var/lib/docker
${10 * gb} /home
${4 * gb} /home/app
${3 * gb} /home/deploy
@@files
${6 * gb} /var/lib/mysql/ibdata1
@@journal
Archived and active journals take up 3.9G in the file system.
@@aptcache
524288000 /var/cache/apt/archives
@@rotated
0
@@tmp
0
@@docker
Images\t12.4GB (60%)
Containers\t0B (0%)
Local Volumes\t2.1GB (40%)
Build Cache\t800MB
@@deleted
${2 * gb}
@@end
''');
    expect(r.mounts.single.mount, '/');
    expect(r.mounts.single.pct, closeTo(0.94, 0.01));
    expect(r.mounts.single.inodePct, 13);
    expect(r.dirs.first.path, '/var/lib/docker');
    expect(r.dirs.map((d) => d.path), isNot(contains('/var')));
    expect(r.dirs.map((d) => d.path), contains('/home'));
    expect(r.files.single.path, '/var/lib/mysql/ibdata1');
    final titles = r.reclaim.map((x) => x.title).toList();
    expect(titles.first, 'Unused Docker images');
    expect(
      titles,
      containsAll([
        'Systemd journal',
        'APT package cache',
        'Docker build cache',
        'Unused Docker volumes',
        'Deleted files still held open',
      ]),
    );
    expect(r.reclaim.firstWhere((x) => x.title == 'Unused Docker volumes').safe, isFalse);
    expect(r.reclaimableSafe, greaterThan(15 * gb));
  });

  test('parseSize reads docker and journalctl units', () {
    expect(parseSize('12.4GB'), (12.4 * 1024 * 1024 * 1024).round());
    expect(parseSize('800MB (10%)'), 800 * 1024 * 1024);
    expect(parseSize('3.9G'), (3.9 * 1024 * 1024 * 1024).round());
    expect(parseSize('0B'), 0);
  });
}
