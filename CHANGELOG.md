# Changelog

The version is set in `Resources/Info.plist`. Raise both numbers there for each release: `CFBundleShortVersionString` (the version) and `CFBundleVersion` (the build, plus one).

## 1.2.1 (2026-12-25)

- **Privacy:** requests no longer contain your account's email address, or the working folder, shell and macOS version of this Mac. Earlier versions send them, and any client could ask for them, so please update.
- Each new Claude Code version is checked for this before it is used. If it adds personal details, requests are blocked.
- Requests are some 500 tokens smaller as a result.

## 1.2.0 (2026-12-25)

- **Security:** a path such as `@/some/file` in a client's text no longer makes Claude Code read that file from this Mac. Earlier versions do this, so please update.
- Requests from the same client share a Claude Code session, which stays open for 30 seconds. Nothing carries over between requests. The log says which session answered.
- The usage is checked every five minutes, also while the gateway is idle. If the checks stop working, one notification says so.
- A client's row is in colour while a request runs.
- A text that starts with `/` reaches the model instead of running as a Claude Code command.
- The app shows its version in Settings, the menu bar menu and the log.

## 1.1.0 (2026-12-24)

- Models and effort levels come from Claude Code and stay in sync with it.
- Two serving modes: clients choose, or one model and effort for all.
- Live list of clients, usage meters, usage notifications, and a check for usage credits when a Fable model is picked.
- Fixed: Refresh Models crashed the app.

## 1.0.0

- First version.
