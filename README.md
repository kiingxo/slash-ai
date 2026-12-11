<img src="assets/slash.png" width="72" alt="">

# /slash

Slash is an app for keeping an eye on your Linux servers from your phone.

Add a server once over SSH and you get its live numbers, a terminal, its logs and a security check in one place. When something looks off, describe it in plain words and the agent goes and looks. It can read whatever it likes, but nothing that changes the server runs until you say yes.

**[Download for Android](https://github.com/kiingxo/slash-ai/releases/latest/download/slash.apk)** · [all releases](https://github.com/kiingxo/slash-ai/releases)

<p align="center">
  <img src="docs/screens/live.gif" width="300" alt="A server streaming live CPU, memory and network, then the security check opening">
</p>

## A quick look

<table>
  <tr>
    <td><img src="docs/screens/pulse.png" alt="Pulse"></td>
    <td><img src="docs/screens/server.png" alt="A server"></td>
    <td><img src="docs/screens/security.png" alt="Security check"></td>
  </tr>
  <tr>
    <td align="center">Pulse</td>
    <td align="center">A server</td>
    <td align="center">Security check</td>
  </tr>
  <tr>
    <td><img src="docs/screens/sentinel.png" alt="Sentinel"></td>
    <td><img src="docs/screens/agent.png" alt="Agent"></td>
    <td><img src="docs/screens/kit.png" alt="Kit"></td>
  </tr>
  <tr>
    <td align="center">Sentinel</td>
    <td align="center">Agent</td>
    <td align="center">Kit</td>
  </tr>
</table>

## What you can do

**Watch your servers.** Fleet lists every server with its CPU, memory and disk. Open one and it streams the numbers every second, along with network traffic and the busiest processes. Each server also has:

- a terminal
- containers and services
- log tailing
- a disk usage breakdown
- cron jobs and timers
- SSH tunnels
- a record of every command Slash ran there

**Check how exposed a server is.** The security check scores the server and tells you what to fix: pending updates, password logins, open ports, unknown SSH keys. It only reads. If you want the fixes made, hand the list to the agent.

**Let it keep watch.** Sentinel runs on the server itself, so it keeps working when your phone is off. You set rules for disk, CPU, memory, failed services, dead containers, certificates, and so on. When one trips, it opens an incident and tells you on Slack, Teams, Discord, Telegram, ntfy, PagerDuty or a webhook. If you add a model key, it also has a first look at the cause before it pings you.

**Ask the agent.** Type something like "why is web-1 slow?" or "check every server and fix what's wrong". In Ops mode it works on your servers over SSH. In Build mode it works on your GitHub repos. In Ask mode it only answers questions. Reads run straight away; anything that changes something waits for you. You can also pass a job to Claude Code, Codex or Gemini CLI running on the server.

**Repeat the boring bits.** Runbooks are saved lists of commands you can run on any server with one tap.

**Reach for a tool.** Kit has the small things you end up googling: DNS, HTTP and TLS checks, open ports, whois, ping, traceroute, JWT and encoding helpers, CIDR maths, cron syntax and a secret generator. Most of them run from your phone or from one of your servers.

**Jump anywhere.** Tap the `/` button and type a command like `/ssh web-1`, `/incident web-1 disk full` or `/dns example.com`, or just say what you want.

The GitHub side from the first version is still here under Build: pull requests with AI review, issues, Actions logs with failure diagnosis, and a code browser.

## slashd

Slash works with nothing but SSH. If you let it, it also installs `slashd` on the server. `slashd` is a small Rust program that powers the live stream, Sentinel, the change history and a read-only MCP server for coding agents. The app talks to it through the same SSH connection, so it never opens a port. The source is in [native/slashd](native/slashd).

## Models

Use whichever you like: Anthropic, OpenAI, OpenRouter, Gemini, Ollama, or anything that speaks the OpenAI API. Keys, tokens and SSH secrets stay in the device keychain and only go to the service they belong to.

## Running it

```bash
flutter pub get
flutter run
```

To sign in to GitHub with the device flow, build with an OAuth App client id:

```bash
flutter run --dart-define=GITHUB_OAUTH_CLIENT_ID=your_client_id
```

Without one, Slash asks for a personal access token instead. It runs on iOS, Android, macOS and the web, but there's no SSH in the browser.

To rebuild `slashd`, see [native/slashd/README.md](native/slashd/README.md).

## Tests

```bash
flutter test
```

The first version of Slash, which was mostly about code, lives on the [`slash-1`](../../tree/slash-1) branch.

## License

See [LICENSE](LICENSE).
