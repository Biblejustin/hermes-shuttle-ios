# Hermes Shuttle for iOS

A native SwiftUI client for the [Hermes Agent](https://github.com/NousResearch/hermes-agent)
API server on a Mac (`~/.hermes`, gateway `api_server`, port 8642), reached over Tailscale.
Not on the App Store. An unofficial client: not made by or affiliated with Nous Research.

The Android version is a separate repo, [hermes-shuttle-android](https://github.com/Biblejustin/hermes-shuttle-android), and uses the same server, push
relay and setup codes. This repo also holds the push relay (`relay/`), the Hermes plugin
that feeds it, and the scheduled-job watcher.

What it does:

- Chat through the Runs API: `POST /v1/runs`, then `GET /v1/runs/{id}/events` (SSE).
  Token deltas stream in; the `run.completed` output replaces them as the final answer.
- Answers render as Markdown (`Hermes/Markdown.swift`, Foundation's parser, no
  packages): headings, bulleted and numbered lists (nested), block quotes, tables
  (scroll sideways, column alignment kept), code blocks (monospaced, scroll sideways),
  rules, links, bold, italic, inline code, strikethrough. A single line break stays a
  line break. Long press an answer for Copy and Share (as plain text).
- Tool calls show as rows (spinner, then check or cross, duration); tap for the
  argument and result previews Hermes sends (already redacted server-side).
- `approval.request` opens a sheet with Hermes's own choices (once / session /
  always / deny), answered with the exact `request_id` + `execution_generation`.
- `clarify.request` (Hermes's `clarify` tool) opens "Hermes asks": a button per
  choice, toggles and "Send N picked" when several may be picked, a text field for any
  other answer, and Skip. Answered with `POST /v1/runs/{id}/clarify`
  `{request_id: prompt_id, execution_generation, answer}`; several picks go as a JSON
  array of the labels, Skip as an empty answer. `approval.settled` and
  `clarify.settled` close a sheet answered elsewhere (or timed out).
- After a restart, what a run waits on comes from `pending_controls` in
  `GET /v1/runs/{id}` (Hermes in session-authority mode has no `approval` field there).
- Stop button: `POST /v1/runs/{id}/stop`.
- One Hermes session per chat (`session_id` = `ios-<uuid>`); the pencil button starts
  a new one. History lives on the server.
- Chats (the list button): past sessions from `GET /api/sessions`, newest first.
  "This app" shows the `ios-` chats; "All" adds Telegram, terminal and one-off
  sessions, which open read-only. Tapping one loads `GET /api/sessions/{id}/messages`
  and continues it; swipe to delete (`DELETE /api/sessions/{id}`, permanent, asks
  first). The chat open at quit reloads at launch. Photos in past messages show as a
  "Photo" chip: Hermes keeps only a file path, not the image.
- Outbox: a message sent while the Mac can't be reached (asleep, off the tailnet,
  Hermes down) stays in the chat, faded, marked "Waiting for the Mac", with a "Don't
  send" button. It is saved to disk (`Application Support/outbox.json`) and sent in
  order once the Mac answers: every 20 s while the app is open, when the network
  changes, and at launch. Each message keeps one `Idempotency-Key` across retries,
  so a send that did get through before the connection dropped is replayed, not run
  twice. If the connection drops mid-answer, the chat reloads from the server when
  the Mac is back.
- Why the Mac isn't answering: when a request gets no answer, the app asks the push
  relay (`GET /health` with the relay key) and says which case it is: asleep or
  offline since a time, on but with Hermes down, or up while this phone can't reach
  it (check Tailscale on the phone). The line shows under messages waiting for the
  Mac, in the Chats list (after 4 s, instead of a 60 s "The request timed out."),
  and when opening or deleting a chat fails. Without a relay the old error text stays.
- In the background, iOS runs a refresh task now and then (`fetch` mode,
  `com.biblejustin.hermes.outbox`, at most every 15 min, at iOS's discretion and
  never after the app is swiped away). It sends what is waiting, checks runs that
  started while nobody watched, and posts a local notification with the answer.
  Opening the app is the sure way to send. Messages older than 6 h stop being
  checked in the background.
- Notifications (below): a push when an app chat gets its answer, needs an approval or a
  question answered, or fails; tapping one opens that chat, with its approval or question
  sheet if one is waiting. Long press (or swipe down) for buttons: Allow once / Deny on an
  approval, Answer on a question (a typed choice number or label is matched to the
  choices; "1, 3" for several), Reply on an answer. Allow, Answer and Reply need the
  phone unlocked; Deny doesn't. The buttons work without opening the app: it finds the
  waiting request among the runs it started for that chat in the last 12 h. The chat on screen gets no banner (its answer is already there);
  approvals always do. An approval asked while the app was closed comes back from the
  run's status (`GET /v1/runs/{id}`) when the app opens.
- Server URL in UserDefaults, API key in the Keychain (this device only). Both are
  mirrored to the App Group `group.com.biblejustin.hermes` (its defaults, and a second
  Keychain item `shared-hermes-api-key` in the group's access group) for the share
  extension.
- Share extension "Hermes" (`Share/`): from the share sheet in Safari, Photos, Files and
  other apps. Shows what came in (a link, text, up to 10 photos or files, read the same
  way as attachments), takes an optional note, and starts a new `ios-` chat. The answer
  comes as a notification and the chat is in the list. If the Mac isn't answering, the
  message goes to `share-inbox.json` in the App Group folder and the app moves it into
  its outbox the next time it runs (opening, background refresh, or a notification
  button). The extension needs the app opened once after install, to get the server
  and key.
- Attachments (the + button): Photo Library, Take Photo (only where there is a camera)
  and Choose File. Up to 10 per message.
  - Photos go as inline `image_url` parts (JPEG, at most 1600 px on the long side).
  - Hermes refuses `file` parts, so files are read on the phone: a PDF's text layer
    page by page, RTF as plain text, anything else that decodes as UTF-8 as is.
    A scanned PDF with no text layer goes as images of its first 4 pages.
  - Limits: 25 MB a file, 120,000 characters of text a file, 9 MB a request
    (Hermes allows 10 MB).

## Build and run in the Simulator

    xcodebuild -project Hermes.xcodeproj -scheme Hermes \
      -destination 'platform=iOS Simulator,name=iPhone 17' -derivedDataPath build build

The Simulator reaches the Mac at `http://127.0.0.1:8642`. Enter the key from
`API_SERVER_KEY` in `~/.hermes/.env` in Settings.

### Testing without the real key

`tools/mock_hermes.py` speaks the same event frames as
`gateway/platforms/api_server_runs.py`:

    python3 tools/mock_hermes.py --port 8699 --key <made-up test key>
    SIMCTL_CHILD_HERMES_TEST_API_KEY=<same key> xcrun simctl launch booted \
      com.biblejustin.hermes -hermesBaseURL http://127.0.0.1:8699

The mock also serves `/api/sessions` with fixture chats (tool calls, photos and a
file, a telegram session) and records each mock run as a session. A prompt with
"approve" in it raises an approval; "question" a clarify question with three choices,
"pick" a multi-select one, "ask" an open-ended one; "markdown" answers with headings,
nested lists, a quote, a table and a code block; "slow" runs 30 s so Stop can be
tested. Like Hermes in session-authority mode, the mock lists waiting requests under
`pending_controls` and refuses an approval or clarify body that isn't exactly
`{request_id, execution_generation, choice|answer}` with the current integer
generation. Attachments are listed in the mock's reply and log (image size and
whether it is a JPEG, file names and lengths). The test-key variable is read only in Debug builds, and only
when the Keychain has no key.

## On the phone

1. Expose the API to the tailnet only (never Funnel). On the Mac:
   `tailscale serve --bg --https=8642 http://127.0.0.1:8642`
   The phone then uses `https://<mac-name>.<tailnet>.ts.net:8642`.
2. Set your own team: `DEVELOPMENT_TEAM` in the Xcode project (Signing & Capabilities,
   for the app and the share extension) and `teamID` in
   `tools/ExportOptions-testflight.plist`. The bundle ids (`com.biblejustin.hermes...`)
   and the App Group must be ones your team can register, so change them too if you
   build your own.
3. Free Apple ID: pick your Personal Team and run on the phone from Xcode. The install
   expires after 7 days, and push notifications need a paid team.
4. Apple Developer Program ($99/yr): installs last a year, push notifications and
   TestFlight become available.

The app only answers while the Mac running Hermes is awake. A laptop with its lid
closed sleeps even on power; the outbox (above) holds messages until it is back.

## Setup by QR code

The app opens `hermesios://connect?url=<server>&key=<key>` links. It shows the
server (never the key) and asks before replacing what is in Settings; anything
else gets "Not a Hermes setup code".

    swift tools/connect_qr.swift home              # profile at /p/home
    swift tools/connect_qr.swift default           # the main profile
    swift tools/connect_qr.swift home --check      # also decode the QR and compare

It reads `API_SERVER_KEY` from `~/.hermes/profiles/<profile>/.env` (or
`~/.hermes/.env` for `default`) without printing it, opens the QR in Preview and
deletes the PNG after 5 seconds. The server is this Mac's Tailscale name
(`tailscale status --json`) on port 8642; `--server URL` or `HERMES_SERVER` overrides it.
Scan with the iPhone Camera and tap Connect (on Android: Settings, Scan). The QR carries the key: show it on
the screen, don't print or send it. A renamed profile or a new key needs a new QR.
If the profile has `push_relay.json` (see below), the code also carries the relay URL
and that profile's relay key, and Connect turns notifications on.

## Notifications

Hermes may run on a Mac that sleeps, so the push relay runs on a machine that doesn't
(any always-on Mac or Linux box on the tailnet; on a desktop Mac that never sleeps, the
same Mac works). Three parts:

    phone  --register token-->  relay (always-on host)  --APNs-->  phone
    Hermes plugin (Mac)  --notify-->  relay
    relay  --watches /health-->  Hermes; Mac back after sleep -> silent push -> outbox sends

- `relay/pushrelay.py`: standard library plus `httpx[http2]` and `cryptography` (for the ES256 JWT) in
  `~/pushrelay/venv` on the relay host. Listens on `127.0.0.1:8650`, served to the tailnet
  only by `tailscale serve --bg --https=8650 http://127.0.0.1:8650` (never Funnel).
  launchd label `pro.scaggs.pushrelay` (`relay/pro.scaggs.pushrelay.plist`), log
  `~/pushrelay/relay.log`. Endpoints: `GET /health`, `POST /register`, `/unregister`,
  `/notify`, `/post`, `/feed`, `/test`, all but `/health` behind a profile's relay key.
  Install it on a Mac:

      mkdir -p ~/pushrelay && cp relay/pushrelay.py ~/pushrelay/
      python3 -m venv ~/pushrelay/venv && ~/pushrelay/venv/bin/pip install 'httpx[http2]' cryptography
      sed "s|__HOME__|$HOME|g" relay/pro.scaggs.pushrelay.plist > ~/Library/LaunchAgents/pro.scaggs.pushrelay.plist
      launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/pro.scaggs.pushrelay.plist

- `~/pushrelay/config.json` (mode 600): APNs team, key id, key path
  (`~/pushrelay/AuthKey.p8`, mode 600), topic (the app's bundle id), each profile's
  relay key as a SHA-256, and the `/health` URL to watch. With no `key_id` the relay
  runs dry: it registers phones and logs what it would send. `tokens.json` (mode 600)
  holds the phones, per profile; APNs 410 or `BadDeviceToken` drops a token. A minimal
  `config.json`:

      {"listen": "127.0.0.1:8650",
       "profiles": {"default": {"key_sha256": "<sha256 hex of a long random relay key>"}},
       "watch": {"url": "https://<mac>.<tailnet>.ts.net:8642/health"},
       "apns": {"team_id": "<team>", "key_id": "<key id>", "topic": "<bundle id>"}}

  Leave out `apns` for Android phones only.
- Profiles are kept apart by key: a `home` key reaches only phones registered with
  the `home` key.
- Android phones (the Android app) register a UnifiedPush endpoint instead of a
  token: `POST /register` with `"transport": "unifiedpush"`, the endpoint, and the
  phone's `p256dh` and `auth` keys. The relay encrypts each push for that phone (RFC
  8291, aes128gcm) and POSTs it to the endpoint on an ntfy server, which hands it to
  the ntfy app on the phone. It accepts only endpoints under the origins in
  `config.json`'s `"unifiedpush": {"origins": ["https://ntfy.sh"]}` (or your own ntfy
  server); with none listed, Android registrations are refused. ntfy 404 or 410 drops
  an endpoint. The server only ever sees ciphertext.
  An ntfy server with `auth-default-access: deny-all` needs a login to post: give the
  relay a user with write-only access to `up*` (`ntfy user add`, `ntfy token add`,
  `ntfy access <user> 'up*' write-only`), put the token in `~/pushrelay/ntfy.token`
  (mode 600), and add `"token_files": {"<ntfy origin>": "ntfy.token"}` to the same
  block. Without it ntfy answers 403 and the relay logs why.
  Tests, including the RFC 8291 Appendix A vector (needs `httpx` and `cryptography`):
  `python3 -m unittest relay/test_unifiedpush.py`.
- `relay/hermes-plugin/push-relay`: observer hooks only (`post_llm_call`,
  `on_human_input_request`, `on_session_end`), for sessions whose id starts with
  `ios-` or `android-`. Copy the folder into `~/.hermes/plugins/` (and
  `~/.hermes/profiles/<name>/plugins/` for other profiles), and enable it under
  `plugins: enabled:` in each profile's `config.yaml`. Reads
  `<profile home>/push_relay.json` (mode 600):
  `{"url": "https://<relay host>.<tailnet>.ts.net:8650", "key": "...", "previews": true}`.
  `"previews": false` sends "Hermes answered." instead of the answer's first 180
  characters, and leaves the command out of an approval and the question out of a
  question (all of it passes through Apple; Hermes has already redacted credentials
  from what the hook gets). Kinds it sends: `answer`, `approval`, `question` (the
  `clarify` tool), `input` (a sudo password or an MCP form, answered on the Mac),
  `failed`. Posts on a background thread with a
  5 s timeout, so an unreachable relay never holds up a turn. `hermes gateway restart` after
  changing it.
- Mac-back wake: the relay polls `/health` every 30 s; after at least two misses, the
  next success sends a background push (`content-available`, priority 5) to every
  phone, at most once per 10 min. iOS wakes the app, which sends its outbox. iOS
  rations background pushes and never delivers them to an app swiped away, so
  opening the app stays the sure way.
- Mac status for the app: with a relay key, `GET /health` adds `mac_reason` and
  `mac_away_since` while the Mac is down. `asleep` means no answer at all (a closed
  lid, off, off the tailnet); `hermes` means `tailscale serve` answered for the Mac
  but Hermes behind it did not (a 502). `mac_away_since` is when the absence began:
  a sleeping Mac answers for a few seconds at each maintenance wake (every 15-60
  min), so only 90 s of answers in a row (`watch.steady`, default 3 polls) ends it.
  After a relay restart during an absence the start is unknown and left out.
- Buttons: the relay sets `aps.category` from the kind (`approval` ->
  `HERMES_APPROVAL`, `question` -> `HERMES_QUESTION`, `answer` -> `HERMES_ANSWER`;
  `Hermes/NotificationActions.swift`). Approvals and questions are time-sensitive and
  collapse to one per chat.
- The app: notification permission is asked at the first send; the token goes to the
  relay at launch and whenever iOS hands out a new one. Settings, Notifications shows
  the status and has "Send test notification". Xcode installs are signed with a
  development profile, so the app registers as `sandbox` and the relay sends those
  through `api.sandbox.push.apple.com`.

Testing in the Simulator: `xcrun simctl push <device> com.biblejustin.hermes file.apns`
with `"kind"` and `"session_id"` at the top level of the payload, and `"category"` in
`aps` for the buttons. The Simulator
refuses a push with no alert, so test the wake with an alert added; the app's
handler runs either way.

The APNs key: developer.apple.com, Certificates, IDs & Profiles, Keys, +, Apple Push
Notifications service, environment Sandbox & Production. The `.p8` downloads once:
keep a copy in your password manager. Copy it to `~/pushrelay/AuthKey.p8` on the relay
host (mode 600), set `key_id` in `config.json`, and run
`launchctl kickstart -k gui/$(id -u)/pro.scaggs.pushrelay` there.

## Updates (scheduled jobs)

The Chats sheet has a third tab, **Updates**: the output of Hermes's scheduled script
jobs (a morning digest, a nightly report), with a notification for each new run. Script jobs (`no_agent`) have no plugin hook and no Inbox, so a watcher reads the
files Hermes saves for every run instead.

- `relay/cronfeed/cronfeed.py` (on the Mac running Hermes, standard library only) runs every minute from
  launchd (`pro.scaggs.cronfeed`, log `~/Library/Logs/cronfeed.log`). For each profile
  with a `push_relay.json` it reads `<profile home>/cron/output/<job id>/*.md`, skips
  silent runs ("**Status:** silent" or `no_change`), and POSTs the rest to the relay's
  `/post`. A run counts as sent only after a 200, so an unreachable relay means a retry
  next minute. Sent names are kept in `<profile home>/cron_feed_state.json`. The first pass for
  a profile posts the last 7 days quietly and stays quiet until one pass gets everything
  through. `cronfeed.py --dry-run` shows what it would send.
- The relay keeps each profile's items 30 days (200 at most) in `~/pushrelay/feed.json`,
  ignores a repeated id, and sends an alert with `"kind": "update"` and `"item_id"`.
  `GET /feed` with the profile's relay key returns that profile's items, newest first.
- The app loads the feed when it becomes active and when an update notification
  arrives. A red dot on the Chats button means unread updates; tapping a notification
  opens that item. On a phone's first load only the last day counts as unread.

Install the watcher:

    sed -e "s|__REPO__|$PWD|g" -e "s|__HOME__|$HOME|g" relay/cronfeed/pro.scaggs.cronfeed.plist > ~/Library/LaunchAgents/pro.scaggs.cronfeed.plist
    launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/pro.scaggs.cronfeed.plist

(Run it from the repo root: the plist points at this checkout's `relay/cronfeed/cronfeed.py`.)

Testing in the Simulator against a local relay: run `relay/pushrelay.py` with
`PUSHRELAY_HOME` pointing at a scratch folder whose `config.json` has
`"listen": "127.0.0.1:8651"` and test keys, point `cronfeed.py` at a scratch Hermes folder
with `HERMES_ROOT`, and launch the Debug app with
`SIMCTL_CHILD_HERMES_TEST_RELAY_KEY=<test key>` and `-pushRelayURL http://127.0.0.1:8651`
(read only in Debug builds, and only when the Keychain has no relay key). An update
payload for `simctl push` needs `"kind": "update"` and `"item_id"` at the top level.

## Profiles

Each Hermes profile is served at `/p/<name>/v1` with its own API key, memory and
sessions, and gets its own setup code (`connect_qr.swift <name>`) and relay key. A
profile for family use can be limited to a few toolsets (for example `web`, `vision`,
`memory`, `session_search`) with `security.allow_private_urls: false`; the app needs
no change for that. For Hermes to ask questions (the "Hermes asks" sheet), add
`clarify` to `platform_toolsets.api_server` in the profile's `config.yaml`.

## Next

- App Intents for Siri/Shortcuts.

## TestFlight

App Store Connect record "Hermes Shuttle" (bundle `com.biblejustin.hermes`; "Hermes" was
taken, and the phone still shows Hermes). Internal testing only, so no App Review.

    tools/testflight.sh

archives a Release build numbered by date and time (YYYYMMDD.HHMM) and uploads it.
Builds expire after 90 days. The export re-signs for production push, so TestFlight
installs register with the relay as `production`. The first archive with the share
extension registers its App ID (`com.biblejustin.hermes.share`) and the App Group
`group.com.biblejustin.hermes` on the team (`-allowProvisioningUpdates`). Internal testers need a user seat on
the team (Users and Access; Customer Support is enough) and the TestFlight app.

## Icon

The app icon is the Nous Girl from Hermes Agent (`assets/icon-master.svg` and
`icon-master-dark.svg`), rendered to 1024 px with square corners for iOS. Light and
dark variants are in `Hermes/Assets.xcassets/AppIcon.appiconset`. Hermes Agent is
MIT licensed, Copyright (c) 2025 Nous Research; its notice is in
`THIRD_PARTY_NOTICES.md`.

## License

MIT, see `LICENSE`.

