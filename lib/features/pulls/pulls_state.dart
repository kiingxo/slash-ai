import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../ai/ai_settings.dart';
import '../../ai/llm.dart';
import '../../github/github_client.dart';
import '../../github/github_state.dart';
import '../../github/models.dart';
import 'ai_review.dart';

enum PullInbox {
  review('Review requested'),
  mine('Mine'),
  repo('This repo');

  const PullInbox(this.label);
  final String label;
}

typedef PullInboxKey = ({PullInbox box, RepoRef? repo});
typedef PullKey = ({RepoRef repo, int number});

final pullInboxProvider = FutureProvider.autoDispose.family<List<PullRequest>, PullInboxKey>((ref, key) {
  final gh = requireGitHub(ref);
  return switch (key.box) {
    PullInbox.review => gh.searchPulls('review-requested:@me'),
    PullInbox.mine => gh.searchPulls('author:@me'),
    PullInbox.repo => key.repo == null ? Future.value(const <PullRequest>[]) : gh.pulls(key.repo!),
  };
});

final pullProvider = FutureProvider.autoDispose.family<PullRequest, PullKey>((ref, key) {
  return requireGitHub(ref).pull(key.repo, key.number);
});

final pullFilesProvider = FutureProvider.autoDispose.family<List<PrFile>, PullKey>((ref, key) {
  return requireGitHub(ref).pullFiles(key.repo, key.number);
});

/// Reviews and conversation comments, oldest first.
final pullConversationProvider = FutureProvider.autoDispose.family<List<Comment>, PullKey>((ref, key) async {
  final gh = requireGitHub(ref);
  final (reviews, comments) = await (
    gh.pullReviews(key.repo, key.number),
    gh.issueComments(key.repo, key.number),
  ).wait;
  final all = [...reviews, ...comments];
  all.sort((a, b) => (a.createdAt ?? DateTime(0)).compareTo(b.createdAt ?? DateTime(0)));
  return all;
});

void refreshPull(WidgetRef ref, PullKey key) {
  ref.invalidate(pullProvider(key));
  ref.invalidate(pullFilesProvider(key));
  ref.invalidate(pullConversationProvider(key));
}

// ── AI review ────────────────────────────────────────────────────────────

enum AiReviewStatus { idle, running, ready, failed, posting, posted }

class AiReviewState {
  const AiReviewState({
    this.status = AiReviewStatus.idle,
    this.review,
    this.prompt,
    this.summary = '',
    this.selected = const {},
    this.error,
  });

  final AiReviewStatus status;
  final AiReview? review;
  final ReviewPrompt? prompt;

  /// Editable summary (starts as the model's).
  final String summary;

  /// Indexes into `review.comments` the user wants to post.
  final Set<int> selected;
  final Object? error;

  bool get busy => status == AiReviewStatus.running || status == AiReviewStatus.posting;

  AiReviewState copyWith({
    AiReviewStatus? status,
    AiReview? review,
    ReviewPrompt? prompt,
    String? summary,
    Set<int>? selected,
    Object? error,
  }) => AiReviewState(
    status: status ?? this.status,
    review: review ?? this.review,
    prompt: prompt ?? this.prompt,
    summary: summary ?? this.summary,
    selected: selected ?? this.selected,
    error: error,
  );
}

class AiReviewController extends Notifier<AiReviewState> {
  AiReviewController(this.key);

  final PullKey key;

  @override
  AiReviewState build() {
    // Keep the PR and its files alive while a review may need them.
    ref.listen(pullProvider(key), (_, _) {});
    ref.listen(pullFilesProvider(key), (_, _) {});
    return const AiReviewState();
  }

  /// Runs the review. Returns false when no model is configured.
  Future<bool> run() async {
    final llm = ref.read(llmProvider);
    if (llm == null) return false;
    if (state.busy) return true;
    state = const AiReviewState(status: AiReviewStatus.running);
    try {
      final pr = await ref.read(pullProvider(key).future);
      final files = await ref.read(pullFilesProvider(key).future);
      final prompt = buildReviewPrompt(pr, files);
      state = state.copyWith(prompt: prompt);
      final reply = await llm.ask(prompt.prompt, system: aiReviewSystem, maxTokens: 8000);
      final parsed = parseAiReview(reply);
      final comments = validateComments(parsed.comments, files);
      final review = AiReview(summary: parsed.summary, risk: parsed.risk, comments: comments);
      if (!ref.mounted) return true;
      state = AiReviewState(
        status: AiReviewStatus.ready,
        review: review,
        prompt: prompt,
        summary: review.summary,
        // Pre-select everything that can be posted inline and isn't a nit.
        selected: {
          for (var i = 0; i < comments.length; i++)
            if (comments[i].isValid && comments[i].severity != CommentSeverity.nit) i,
        },
      );
    } catch (e) {
      if (ref.mounted) state = state.copyWith(status: AiReviewStatus.failed, error: e);
    }
    return true;
  }

  void toggle(int index) {
    final s = {...state.selected};
    if (!s.remove(index)) s.add(index);
    state = state.copyWith(selected: s);
  }

  void selectAll(bool all) {
    final n = state.review?.comments.length ?? 0;
    state = state.copyWith(selected: all ? {for (var i = 0; i < n; i++) i} : {});
  }

  void editSummary(String text) => state = state.copyWith(summary: text);

  /// Posts the selected comments as one review.
  Future<void> post(ReviewEvent event) async {
    final review = state.review;
    if (review == null || state.busy) return;
    final picked = [
      for (var i = 0; i < review.comments.length; i++)
        if (state.selected.contains(i)) review.comments[i],
    ];
    final inline = picked.where((c) => c.isValid).toList();
    final loose = picked.where((c) => !c.isValid).toList();
    final gh = ref.read(githubProvider);
    if (gh == null) throw StateError('Connect GitHub in Settings to post reviews.');
    final previous = state;
    state = state.copyWith(status: AiReviewStatus.posting);
    try {
      await gh.review(
        key.repo,
        key.number,
        event: event,
        body: composeReviewBody(state.summary, review.risk, loose),
        comments: [for (final c in inline) (path: c.path, line: c.line, body: c.body)],
      );
      if (ref.mounted) state = state.copyWith(status: AiReviewStatus.posted);
    } catch (e) {
      if (ref.mounted) state = previous;
      rethrow;
    }
  }

  void reset() => state = const AiReviewState();
}

final aiReviewProvider = NotifierProvider.autoDispose.family<AiReviewController, AiReviewState, PullKey>(
  AiReviewController.new,
);
