import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../github/github_state.dart';
import '../../github/models.dart';
import 'pulse.dart';

typedef PulseKey = ({RepoRef repo, PulseWindow window});

/// Selected time window for the pulse.
class PulseWindowController extends Notifier<PulseWindow> {
  @override
  PulseWindow build() => PulseWindow.week;

  void set(PulseWindow w) => state = w;
}

final pulseWindowProvider = NotifierProvider<PulseWindowController, PulseWindow>(PulseWindowController.new);

/// Gathered pulse data; kept alive so flipping windows back is instant.
final pulseProvider = FutureProvider.family<PulseData, PulseKey>(
  (ref, k) => gatherPulse(requireGitHub(ref), k.repo, k.window),
  retry: (_, _) => null,
);

final pulseStatsProvider = Provider.family<PulseStats?, PulseKey>((ref, k) {
  final data = ref.watch(pulseProvider(k)).value;
  return data == null ? null : PulseStats.from(data);
});

/// In-memory AI digests per (repo, window).
class DigestCache extends Notifier<Map<PulseKey, ({String markdown, DateTime at})>> {
  @override
  Map<PulseKey, ({String markdown, DateTime at})> build() => const {};

  void put(PulseKey k, String markdown) => state = {...state, k: (markdown: markdown, at: DateTime.now())};
}

final digestCacheProvider =
    NotifierProvider<DigestCache, Map<PulseKey, ({String markdown, DateTime at})>>(DigestCache.new);
