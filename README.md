# Claude Gateway for Mac

A small menu bar app that gives your other programs an **OpenAI-compatible API backed by Claude**, using your existing **Claude subscription** (Pro or Max) instead of a pay-per-token API key.

Apps that can talk to "an OpenAI-compatible server" (Zed, translation plugins, dictation tools, agent frameworks) point at `http://127.0.0.1:8086/v1`. The gateway answers each request by running the [Claude Code](https://code.claude.com) CLI (`claude --print`), signed in with your Claude account.

It is a native Swift app with no third-party dependencies: about 2 MB, one process, no bundled runtime.

> Unofficial project, not affiliated with or endorsed by Anthropic. "Claude" is a trademark of Anthropic. Requests run under your own Claude account and its usage limits; make sure your use fits Anthropic's terms.

## Features

- **OpenAI-compatible endpoints:** `POST /v1/chat/completions`, `GET /v1/models`, `GET /health`.
- **Your subscription, not an API key:** `ANTHROPIC_API_KEY` is never passed to the CLI.
- **Multi-turn chat, streaming (SSE), JSON mode, tool calling and image input.**
- **Real token counts** in `usage`, as reported by the CLI.
- **Model ids with the effort level baked in**, for clients that can't send extra fields (see [Models](#models)).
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
        { "name": "claude-sonnet-5-5", "max_tokens": 200000 },
        { "name": "claude-sonnet-5-5-low", "max_tokens": 200000 }
      ]
    }
  }
}
```

## Models

| Model id | Runs | Effort |
|---|---|---|
| `claude-sonnet-5-5` | Sonnet | medium |
| `claude-sonnet-5-5-low` | Sonnet | low |
| `claude-opus-5-5` | Opus | medium |
| `claude-opus-5-5-low` | Opus | low |
| `claude-fable-5-2` | Fable | medium |
| `claude-fable-5-2-low` | Fable | low |
| `claude-haiku-5-5` | Haiku | medium |

Effort sets how much the model thinks and how thorough it is. The `-low` ids are for short, simple work such as translating a line or tidying dictated text: replies are quicker and use fewer output tokens, because the model thinks little or not at all.

There are no "thinking off" ids. The Claude Code CLI offers no way to request that, and Opus and Fable don't allow it at all. The `-nothink` ids of earlier versions still work and now mean `-low`. Haiku has no `-low` id, because low effort made it neither faster nor cheaper in testing; a `-low` or `-nothink` Haiku name gives plain Haiku.

Unknown ids use `claude-sonnet-5-5`. A family name (`sonnet`, `opus`, `fable`, `haiku`, or `sonnet-low` and so on) also works as a model id. Clients may send `reasoning_effort` (`low`, `medium`, `high`, `xhigh` or `max`; `none` and `minimal` are treated as `low`). A `-low` id always wins over it.

**Refresh Models** (Models pane) asks the CLI what each family points to now and updates the list. When a model changes, its id changes too, so update your clients.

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

## The app

| Pane | What it does |
|---|---|
| Overview | Start, stop and restart; uptime and request count; base URLs to copy; Claude Code version and sign-in |
| Models | The served model ids, and Refresh Models |
| API Keys | Named keys for network devices: add, copy, edit (name and value), revoke |
| Log | Live log with coloured levels; copy, save, clear |
| Settings | Port, network access, keep the Mac awake, start the gateway with the app, open at login, appearance |

The menu bar icon is filled while the gateway runs and shows an exclamation mark when something needs attention (it couldn't start, or Claude isn't signed in).

**Sign Out** signs Claude Code out on the whole Mac, not just the gateway.

A sleeping Mac can't answer requests. **Keep the Mac awake while the gateway is running** (Settings, off by default) stops the Mac from going to sleep by itself while the gateway runs. The display can still turn off, and closing the lid or choosing Sleep still sleeps the Mac.

Settings are stored in the app's preferences; API keys in `~/Library/Application Support/Claude Gateway/api-keys.json`, readable only by you.

## How it works

- Each request becomes one `claude --print` call with `stream-json` output. The client's system messages go in as the system prompt (replacing Claude Code's), and the conversation is the input.
- The CLI runs with no tools and without this Mac's Claude Code settings, CLAUDE.md files, skills, MCP servers or saved sessions, from an empty folder.
- The gateway adds instructions only when the client asks for a feature that needs them: how to answer with tool calls (when `tools` are sent), "reply with JSON" (for `response_format`), and one line explaining the transcript layout (when the conversation has several turns).
- Each call starts a new CLI process, which takes about a third of a second. The gateway answers the moment Claude's reply ends and stops the CLI there, skipping the CLI's own after-turn work. A short reply takes about 1.5 seconds in all.
- The HTTP server is built on Apple's Network framework; the window is SwiftUI.

### What Claude Code still adds

The CLI inserts three things into every request that the gateway cannot switch off. Together they cost about 560 input tokens:

- One line of identity: "You are a Claude agent, built on Anthropic's Claude Agent SDK."
- A note with the email address of the signed-in Claude account, marked as private.
- An environment block: the (empty, temporary) working folder, platform, shell, OS version, the model's name and today's date.

Two effects to know about. Asked who it is or what it can do, Claude may describe itself as an agent with a shell and file tools, which it does not have here. And a client can ask Claude for the details above, including the account email, so think before giving network access to devices you don't control.

## Known limits

- **About 1.5 seconds per short reply.** Starting the CLI and reaching the model set a floor that a per-request gateway can't go below. Clients that translate live, one line at a time, may feel it.
- **Every account on the Mac can use it.** `127.0.0.1` is shared by all users logged in to the Mac, and local requests need no key.
- **Usage counts against your subscription.** Each request also carries the roughly 560 tokens described above.
- **Built for the Mac it runs on.** The app is signed ad hoc, not notarized, so it is meant to be built locally.
- **Tested with Claude Code 2.1.322.** The gateway reads the CLI's `stream-json` output and relies on several of its flags, so a future CLI release could break it.

## Troubleshooting

| Symptom | Fix |
|---|---|
| "Port 8086 is already in use" | Another program has the port. Quit it, or pick another port in Settings |
| Requests fail with "Claude Code is not signed in" | Sign in on the Overview pane (needs a Claude subscription) |
| Network device can't connect | Turn network access on in Settings, allow the app in the macOS firewall, and send an API key |
| Clients time out after the Mac has been idle | The Mac went to sleep. Turn on **Keep the Mac awake** in Settings |
| A model id stopped working after a refresh | Update the id in your client; unknown ids use Sonnet |

## Development

```bash
Scripts/swiftpm.sh test
```

`Scripts/swiftpm.sh` runs `swift` with two workarounds for building with the Command Line Tools alone (both are explained in the script). The tests run the gateway against a stand-in for the `claude` command, so they need no sign-in. `CLAUDE_GATEWAY_LIVE_TESTS=1 Scripts/swiftpm.sh test` also runs a check of model refresh against your real, signed-in `claude` command.

```
Package.swift
Sources/GatewayCore/      the gateway, no UI
  HTTP.swift, HTTPServer.swift   HTTP/1.1 server on Network.framework
  OpenAI.swift                   OpenAI JSON <-> prompt, tool-call parsing
  ClaudeCLI.swift                finds and runs the claude CLI
  Gateway.swift                  routing, access rules, chat completions
  Models.swift, Stores.swift     model catalog, API keys, log, sessions
Sources/ClaudeGateway/    the menu bar app (AppKit + SwiftUI)
Tests/GatewayCoreTests/
Scripts/                  build-app.sh, swiftpm.sh, make-icon.swift
Resources/                Info.plist, AppIcon.icns
```
