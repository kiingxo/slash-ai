# /slash

An AI command center for your code and your servers.

Slash 2 is a ground-up rebuild: a real tool-using agent instead of single-shot prompts, one staged changeset shared by every surface, line-level AI code review, CI diagnosis from logs, and a multi-server ops console with a real terminal. It runs on iOS, Android, macOS and the web from one Flutter codebase.

## Highlights

- **Agent** with three modes:
  - **Build** reads your repo, searches code, edits files and stages everything for review.
  - **Ask** explains code, CI and history without touching anything.
  - **Ops** inspects servers over SSH.

  Reads run in parallel. Anything live, such as running a command or posting a comment, waits for your approval inline.
- **Ship**: review every staged file as a diff, revert per file, then commit to a new branch and open a (draft) pull request in one atomic commit. The AI drafts the commit message and PR description.
- **Pull requests**:
  - Inbox of review requests, your PRs and the active repo.
  - **AI review** whose findings are anchored to diff lines, validated against hunk headers and posted as one GitHub review.
  - Approve, request changes and merge in-app.
- **Issues**: triage, label filters, AI-drafted issues from a rough note, and **Fix with agent** in one tap.
- **Actions**: workflow runs and jobs with step logs. Rerun, cancel or dispatch, plus **AI diagnosis** of failed runs that suggests a fix you can hand to the agent.
- **Code**: browse any branch, edit with syntax highlighting, and ask for AI edits on the open file. Edits land in the same staged changeset the agent uses.
- **Servers**: a fleet of VPS profiles with trust-on-first-use host-key pinning and live CPU, memory and disk sparklines. Also containers, systemd services, processes, log tailing, an xterm terminal and reusable runbooks.
- **Insights**: repo health over 24 hours or 7 days, with an AI summary and PDF export.
- **Command palette** (`⌘K` or `/`): `/fix 123`, `/review 45`, `/diagnose`, `/ssh prod`, `/logs prod nginx`, `/model`, `/theme` and more.
- **Today**: one dashboard for review requests, failing CI, server alerts and your GitHub inbox.

## Models

Bring any provider:

| Provider | Notes |
|---|---|
| Anthropic | Claude Opus 5.5 by default. Adaptive thinking, effort control and server-side refusal fallbacks are on. |
| OpenAI | Chat Completions, with reasoning effort on reasoning models |
| OpenRouter | Hundreds of models behind one key |
| Google Gemini | OpenAI-compatible endpoint |
| Ollama | Local models, no key |
| Custom | Any OpenAI-compatible server: Groq, Together, LM Studio, vLLM… |

Keys, tokens and SSH secrets are stored in the platform keychain and are only sent to the service they belong to.

## Getting started

```bash
flutter pub get
flutter run
```

GitHub sign-in uses the device flow when you build with an OAuth App client id:

```bash
flutter run --dart-define=GITHUB_OAUTH_CLIENT_ID=your_client_id
```

Without one, Slash asks for a personal access token with `repo`, `workflow`, `read:user` and `notifications` scopes.

To run in the browser:

```bash
flutter run -d chrome
```

SSH is unavailable on the web.

## Architecture

```
lib/
  core/        storage (keychain vault, prefs), SSE, diffing, fuzzy search, formatting
  design/      tokens, themes and shared widgets (panels, charts, code and diff views, markdown)
  ai/          provider-neutral LLM layer, Anthropic and OpenAI-compatible clients, agent loop, tools
  github/      REST client (incl. atomic multi-file commits), models, device flow, session state
  ops/         SSH connections, probes and parsers, telemetry polling, runbooks
  commands/    slash-command registry and palette
  features/    one folder per screen: home, agent, code, pulls, issues, actions, ops, insights, changes, settings
```

State is Riverpod 3 and navigation is go_router with a stateful shell. The agent loop is provider-agnostic: tools declare a risk level (`read`, `stage` or `live`), and only `live` tools need approval.

## Tests

```bash
flutter test
```

## License

See [LICENSE](LICENSE).
