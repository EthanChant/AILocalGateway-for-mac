# Claude Gateway for Mac

A small menu bar app that gives your other programs an **OpenAI-compatible API backed by Claude**, using your existing **Claude subscription** (Pro or Max) instead of a pay-per-token API key.

Apps that can talk to "an OpenAI-compatible server" (Zed, translation plugins, dictation tools, agent frameworks) point at `http://127.0.0.1:8086/v1`. The gateway answers each request by running the [Claude Code](https://code.claude.com) CLI (`claude --print`), signed in with your Claude account.

It is a native Swift app with no third-party dependencies: about 3 MB, one process, no bundled runtime.

What changed in each version is in the [changelog](CHANGELOG.md). Settings and the menu bar menu show the version you have.

> Unofficial project, not affiliated with or endorsed by Anthropic. "Claude" is a trademark of Anthropic. Requests run under your own Claude account and its usage limits; make sure your use fits Anthropic's terms.

## Features

- **OpenAI-compatible endpoints:** `POST /v1/chat/completions`, `GET /v1/models`, `GET /health`.
- **Your subscription, not an API key:** `ANTHROPIC_API_KEY` is never passed to the CLI.
- **Multi-turn chat, streaming (SSE), JSON mode, tool calling and image input.**
- **Real token counts** in `usage`, as reported by the CLI.
- **Usage meters** for your subscription's limits, and notifications as they fill up (see [Claude usage](#claude-usage)).
- **Claude Code's own model list and effort levels**, kept in sync as Claude Code updates, with a setting for the reasoning effort (see [Models](#models)).
- **The model, not Claude Code:** Claude Code's own system prompt, tools, skills and MCP servers are all left out. The system prompt and tools come from the client alone.
- **Stops wasted work:** if a client disconnects, the CLI call for it is stopped at once.
- **Network access with API keys (off by default):** apps on this Mac need no key; other devices need one of your keys.
- **Menu bar app:** start and stop the gateway, see the live log, manage keys and settings, and sign in or out of Claude.

## Requirements

- macOS 14 or later.
- A Claude subscription that includes Claude Code (Pro or Max).
- The Claude Code CLI, signed in. The app offers to install it (Anthropic's installer, `curl -fsSL https://claude.ai/install.sh | bash`) and to sign in.

## Build and run

Needs only the Xcode Command Line Tools (`xcode-select --install`); Xcode itself is not required. There is no prebuilt download: you build the app yourself, which takes about a minute.

```bash
git clone https://github.com/EthanChant/AILocalGateway-for-mac.git
```

```bash
cd AILocalGateway-for-mac
```

```bash
Scripts/build-app.sh
```

```bash
open "dist/Claude Gateway.app"
```

The app is signed ad hoc, for the Mac it was built on. Move it to `/Applications` if you want it to stay put, especially before turning on **Open at login**.

On first start the window opens. If Claude Code is missing or signed out, the Overview pane says so and offers **Install…** or **Sign In…** (both open a Terminal window). The gateway starts by itself; point your client at the base URL shown.

Closing the window keeps the gateway running in the menu bar. Choose **Quit Claude Gateway** from the menu bar icon to stop everything.

## Connecting a client

| Setting | Value |
|---|---|
| Base URL | `http://127.0.0.1:8086/v1` |
| API key | anything, from this Mac; a key from **API Keys**, from another device |
| Model | one of the ids below |

Example for Zed (`settings.json`):

```json
"language_models": {
  "openai_compatible": {
    "Claude Gateway": {
      "api_url": "http://127.0.0.1:8086/v1",
      "available_models": [
        { "name": "claude-sonnet-5-6", "max_tokens": 200000 },
        { "name": "claude-opus-5-6", "max_tokens": 200000 }
      ]
    }
  }
}
```

## Models

The gateway has no model list of its own: it takes the one Claude Code shows in its model picker, with the same names, order and effort levels. With Claude Code 2.1.357 that is:

| Model | Model id | Short name |
|---|---|---|
| Opus 5.6 | `claude-opus-5-6` | `opus` |
| Sonnet 5.6 | `claude-sonnet-5-6` | `sonnet` |
| Fable 5.2 | `claude-fable-5-2` | `fable` |
| Haiku 5.5 | `claude-haiku-5-5` | `haiku` |

followed by Claude Code's older models, such as `claude-opus-5-5` and `claude-sonnet-5-5`. A short name always means the newest model of its family, so clients that use one need no change when a new model comes out.

### Two modes

The Serving pane has one switch with two settings:

- **Clients choose their own model and effort** (the initial setting). Each request runs on what it asks for. The **default model** and **default effort** fill in what a request leaves out: the model if it names none or an unknown one, the effort if it asks for none. They start as Sonnet and Medium.
- **Same model and effort for all clients.** Every request runs on the model and effort you pick, whatever the client asks for. The reply still carries the model name the client sent.

Each mode remembers its own model and effort. Changes apply from the next request; nothing restarts, and requests already running finish as they began. Requests run side by side, on different models if need be.

A current model is remembered by its short name, so if you pick Opus, a newer Opus takes over when Claude Code moves to it.

### Who is being served

Below that, the pane lists the clients of the last hour and what they are running. While clients choose, there is a row for each model and effort a client uses, and **(default)** marks a model or effort the client didn't ask for. **Started** is when the newest request started; the newest is on top, and clicking a column heading sorts by it. A row is in colour while a request runs.

- **Apps on this Mac** appear by name. The gateway asks macOS which program is at the other end of the connection. Safari and apps with web views share one system process, so they can't be told apart, and apps of other users of the Mac can't be seen; those show the name they send, if any.
- **Network devices** appear by the name of their API key, with their IP address. Give each device its own key, with a name, to tell them apart (a key added without a name is called "Key").

The list is kept in memory only.

### Staying in sync

The app asks Claude Code for its list when it starts, when Claude Code's version or sign-in changes, and every six hours. **Available Models…** in the Serving pane shows the list with its ids, and **Sync with Claude Code** there does it at once. This calls no model and uses no tokens.

### Fable and usage credits

The subscription doesn't cover the Fable models; they are paid for with usage credits. The app lists them apart from the others. If you pick one in the Serving pane, it asks Claude Code whether your account has credits it can use, and warns you if not. Clients can still ask for Fable by name; without credits they get Claude's error message.

### Reasoning effort

Effort sets how much the model thinks and how thorough it is. The effort menu in the Serving pane has the levels Claude Code offers: **Low**, **Medium** (the initial setting), **High**, **Extra high** or **Max**. If a model lacks the chosen level, the next lower one it has is used; Haiku 4.5 has no effort setting at all.

A client can choose for itself, in one of two ways:

- `reasoning_effort` in the request: `low`, `medium`, `high`, `xhigh` or `max`. `none` and `minimal` mean the lowest level.
- A level at the end of the model id, such as `claude-sonnet-5-6-low` or `haiku-max`, for clients that can't send extra fields. These ids aren't listed, but they work for every model and win over `reasoning_effort`. The `-nothink` ids of earlier versions mean the lowest level.

There is no "thinking off": the newest models don't allow it.

## Request options

Standard OpenAI chat-completions fields:

- `messages`: the conversation (system, user, assistant and tool messages). Image parts given as `data:` URLs are passed to Claude.
- `stream: true`: server-sent events as Claude writes. `stream_options: {"include_usage": true}` adds a final usage event.
- `response_format`: `{"type": "json_object"}` or a `json_schema` for a JSON-only reply.
- `tools`, `tool_choice`: tool calling. The schemas are given to Claude in its instructions and its answer comes back as OpenAI `tool_calls`. The client runs the tools; the gateway has none of its own.
- `session_id` (or header `X-Session-Id`): keeps the last 20 messages in memory, for clients that send only the newest turn. Don't use it with clients that already send the whole conversation.

## Network access

Off by default: the gateway listens on this Mac only. Turn on **Allow devices on my network to connect** in Settings to serve `http://<this Mac's IP>:8086/v1`.

- **API key required.** Network devices must send a key from the **API Keys** pane (`Authorization: Bearer <key>`). Adding, editing or revoking a key applies at once. A key's value can be your own text of at least 16 characters without spaces.
- **macOS firewall.** If the firewall is on, macOS asks whether to allow incoming connections the first time. Allow it.
- **Quick check from the other device:** open `http://<this Mac's IP>:8086/health`. An "Invalid API key" message means the gateway is reachable.

Traffic is plain HTTP, so use this only on networks you trust.

Web pages are treated like network devices: a request with a website's `Origin` header needs an API key, so a site open in your browser can't use the gateway behind your back. Browser extensions and pages served from `localhost` are not affected.

## Claude usage

The Overview pane has a meter for each limit of your subscription (the current session and the week), with the time it resets, and says whether you have usage credits. The menu bar menu shows the percentages too. They cover your whole Claude account, not just the gateway.

The numbers come from Claude Code, in a separate short call that uses no tokens and never holds up a reply. The app asks when it starts, after requests (at most once a minute, however many there are), and every five minutes, also while the gateway is idle and its window is closed.

If a check fails, and a second try 15 seconds later fails too, one notification says so. After that the app stays quiet until a check works again; then the usual notifications are back. The meters keep the last numbers meanwhile.

**Notifications.** As the current session fills up, a system notification tells you, once per level and session:

| Session usage | Notification |
|---|---|
| 25% | Green |
| 50% | Brown |
| 75%, 80% | Orange |
| 90% | Dark red, with a warning sign and sound |
| 95% | Bright red, with a warning sign, sound and the time the session resets |

From 50% of the weekly limit on, they give the week's usage too, worded more strongly at 75, 90 and 95%. The week alone sends none. macOS draws all banners alike, so the colour is that of the picture in the notification. They depend on the checks described above, so usage outside the gateway shows up with the next check. Settings has a switch and samples of each.

## The app

| Pane | What it does |
|---|---|
| Overview | Start, stop and restart; what is served, uptime, request and client counts; Claude usage; base URLs to copy; Claude Code version and sign-in |
| Serving | The mode, model and effort; live list of clients; the available models |
| API Keys | Named keys for network devices: add, copy, edit (name and value), revoke |
| Log | Live log with coloured levels; copy, save, clear |
| Settings | Port, network access, usage notifications, keep the Mac awake, start the gateway with the app, open at login, appearance |

The menu bar icon is filled while the gateway runs and shows an exclamation mark when something needs attention (it couldn't start, or Claude isn't signed in).

**Sign Out** signs Claude Code out on the whole Mac, not just the gateway.

A sleeping Mac can't answer requests. **Keep the Mac awake while the gateway is running** (Settings, off by default) stops the Mac from going to sleep by itself while the gateway runs. The display can still turn off, and closing the lid or choosing Sleep still sleeps the Mac.

Settings are stored in the app's preferences; API keys in `~/Library/Application Support/Claude Gateway/api-keys.json`, readable only by you.

## How it works

- Each request becomes one `claude --print` call with `stream-json` output. The client's system messages go in as the system prompt (replacing Claude Code's), and the conversation is the input.
- The CLI runs with no tools and without this Mac's Claude Code settings, CLAUDE.md files, skills, MCP servers or saved sessions, from an empty folder.
- The gateway adds instructions only when the client asks for a feature that needs them: how to answer with tool calls (when `tools` are sent), "reply with JSON" (for `response_format`), and one line explaining the transcript layout (when the conversation has several turns).
- **Sessions.** A CLI process stays open for 30 seconds after its last reply and answers the same client's next request, which saves the half second or so it takes to start. It is shared only by requests from the same IP address with the same API key, model, effort and system prompt; on this Mac, where no key is needed, also from the same app. Requests at the same time get a session each. The log says which one answered: `(shared session 1, request 5)`.
- Nothing carries over between requests in a session: the conversation is cleared after every reply. That adds about 120 tokens to each request after the first. At most six idle sessions stay open, at about 160 MB each.
- Nothing is saved to disk. The CLI runs with `--no-session-persistence`, so it writes no transcripts, and the gateway's log never contains messages or replies.
- Paths such as `@/some/file` in a client's text stay text. Claude Code would otherwise replace them with the file from this Mac.
- The HTTP server is built on Apple's Network framework; the window is SwiftUI.

### Privacy

Claude Code normally tells the model your account's email address, the working folder, and your shell and macOS version, and any client could ask for them. The gateway keeps all of that out:

- Claude Code runs with a configuration folder of the gateway's own (`~/Library/Application Support/Claude Gateway/claude`), in which your email address, name and organization name are blank. Your normal Claude Code settings aren't touched, and the sign-in stays where it is.
- The description of this Mac is switched off, and so is Claude Code's telemetry for these requests.
- **Every Claude Code version is checked first.** Claude Code updates itself, and an update could change this. So the gateway lets each new version send two test requests to the gateway instead of to Claude (a few seconds, no tokens) and looks for your email address, name and folders in them. If it finds any, or can't finish the check, it blocks requests and says so in the Overview pane and the log.

What Claude Code still adds: one line of identity ("You are a Claude agent, built on Anthropic's Claude Agent SDK.") and today's date, about 50 tokens in all, and from the second request in a session on a note that the conversation was cleared, about 120 more. Asked who it is, Claude may therefore call itself an agent.

Anthropic still knows whose requests these are, since they run on your subscription. Each also carries account, device and session ids that the model doesn't see. And whatever a client puts in its messages is sent as it is.

## Known limits

- **About a second per short reply.** The first request of a client takes 1 to 1.5 seconds, the next ones in the same session 0.6 to 1. Clients that translate live, one line at a time, may feel it.
- **Every account on the Mac can use it.** `127.0.0.1` is shared by all users logged in to the Mac, and local requests need no key.
- **Usage counts against your subscription.** Each request also carries the roughly 560 tokens described above.
- **Built for the Mac it runs on.** The app is signed ad hoc, not notarized, so it is meant to be built locally.
- **Tested with Claude Code 2.1.357.** The gateway reads the CLI's `stream-json` output and relies on several of its flags, so a future CLI release could break it.

## Troubleshooting

| Symptom | Fix |
|---|---|
| "Port 8086 is already in use" | Another program has the port. Quit it, or pick another port in Settings |
| Requests fail with "Claude Code is not signed in" | Sign in on the Overview pane (needs a Claude subscription) |
| Network device can't connect | Turn network access on in Settings, allow the app in the macOS firewall, and send an API key |
| Clients time out after the Mac has been idle | The Mac went to sleep. Turn on **Keep the Mac awake** in Settings |
| A request runs on another model than the one the client names | Either **Same model and effort for all clients** is on, or the id isn't in **Available Models…**; the log says so. Copy the id from there, or use a short name such as `opus` |

## Development

```bash
Scripts/swiftpm.sh test
```

`Scripts/swiftpm.sh` runs `swift` with two workarounds for building with the Command Line Tools alone (both are explained in the script). The tests run the gateway against a stand-in for the `claude` command, so they need no sign-in. The app ships as an optimized build, so test that way too: `Scripts/swiftpm.sh test -c release -Xswiftc -enable-testing --scratch-path .build/release-tests`. `CLAUDE_GATEWAY_LIVE_TESTS=1 Scripts/swiftpm.sh test` also runs your real `claude` command: it reads the model list and the usage, and checks that requests carry no personal details (no tokens used).

```
Package.swift
Sources/GatewayCore/      the gateway, no UI
  HTTP.swift, HTTPServer.swift   HTTP/1.1 server on Network.framework
  OpenAI.swift                   OpenAI JSON <-> prompt, tool-call parsing
  ClaudeCLI.swift                finds and runs the claude CLI
  Gateway.swift                  routing, access rules, chat completions
  Clients.swift                  who sent a request, and what each client runs
  CLISession.swift               open CLI processes and who shares them
  PrivacyGuard.swift             keeps personal details out of requests, and checks that
  Models.swift, Stores.swift     model catalog, API keys, log, sessions
Sources/ClaudeGateway/    the menu bar app (AppKit + SwiftUI)
Tests/GatewayCoreTests/
Scripts/                  build-app.sh, swiftpm.sh, make-icon.swift
Resources/                Info.plist, AppIcon.icns
```
