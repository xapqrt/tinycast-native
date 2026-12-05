# Tinycast Native

A small, native macOS launcher that replaces Tinycast for the way this machine
actually uses it: apps, files, clipboard history, quicklinks, snippets and system
commands — in a menu-bar app with no webview, no Electron and no network access.

Built because Tinycast's launch path can deadlock and take every later launch with
it. See [The deadlock](#the-deadlock) for the root cause and what this design does
and does not guarantee.

![launcher](docs/launcher.png)

## Status

- **Verified on this Mac** (macOS 26, Apple silicon): builds, launches, hotkey
  binds, clipboard history and images migrated, kill list, restart, supervisor.
- **Tier 1 is partly delivered.** Everything marked *done* below was exercised
  here. Four Tier 1 items are deferred rather than stubbed; they are listed with
  reasons in [Not built](#not-built).

Nothing was uninstalled or modified: `/Applications/Tinycast.app`, its data
directory and `com.xapqrt.tinycast-watchdog` are untouched.

## Build and run

Requires the Swift toolchain from Command Line Tools (no Xcode needed).

```bash
cd ~/Documents/code/tinycast-native
./scripts/build-app.sh            # release build + ad-hoc signed .app in dist/
open dist/TinycastNative.app
swift run TinycastChecks          # 123 assertions, exits non-zero on failure
```

Move `dist/TinycastNative.app` to `/Applications` for the most predictable launch
and login-item behaviour.

First run copies Tinycast's data into
`~/Library/Application Support/TinycastNative/` — see [Migration](#migration).

## The deadlock

Tinycast's fault, confirmed by its own watchdog log: one launch request parked
forever in

```
com.apple.launchservices.open-queue → _LSRemoteOpenCall → xpc_connection_send_message_with_reply_sync
```

That queue is serial. Every later launch queued behind the one that never got a
reply, so launching silently did nothing until the app was restarted. Upstream's
`AppLauncher.launch` still calls `NSWorkspace.openApplication(at:configuration:)`
with no completion handler and no timeout, which is the same shape.

What this app does instead (`Sources/TinycastKit/LaunchCenter.swift`):

1. **No shared serial gate.** Each request gets its own record, its own timer and
   its own completion. There is no queue that a second launch can wait behind.
2. **A timeout per request.** After 4 s the request is failed and removed, and the
   UI shows the reason. Nothing is silently swallowed.
3. **The executor is asynchronous.** `NSWorkspace.openApplication(at:configuration:completionHandler:)`
   returns immediately; the completion may arrive later, never, or twice, and the
   first result wins.
4. **The UI stays usable.** A pending launch shows a spinner on its row; a failed
   one shows an orange banner with the app name and why.

Proven by checks (`swift run TinycastChecks`), not by inspection:

```
PASS  the second launch completes while the first is still pending  — fast=true hang=false pending=1
PASS  the hung request times out
PASS  a launch after the timeout still works
PASS  20 launches all complete  — 20/20 in 0.02s
```

**Honest limit:** the deadlock lives inside LaunchServices. If the system daemon
itself wedges, no API can complete a launch; what changes is that the request is
failed and reported instead of queued forever, and the next launch is issued
immediately rather than behind it. The opt-in supervisor ([below](#restart-and-supervision))
covers the case where *this app* is the one that hangs.

## Migration

`Sources/TinycastKit/Migration.swift`

- Databases are copied with SQLite's **online backup API**, which is safe while
  Tinycast is running and holding its WAL — not a file copy.
- `images/` is copied file by file; every `items.image_path` is rewritten to point
  at the new folder, so deleting Tinycast later cannot break thumbnails.
- A marker file (`migrated-from-tinycast.json`) prevents a second import.
- The source is opened read-only and never written. A check asserts the source
  database's bytes are unchanged after a migration.

Measured on this machine: **290 rows before → 290 rows after**, **82 images**
copied, quicklinks 0 → 0 (the Tinycast quicklinks table was empty).

## Commands

Every row is a `Command` (`Sources/TinycastNative/Commands.swift`): the list is
data produced by a registry, not a switch in the UI. Tier refers to the delivery
plan; permission is what the command needs beyond everything else.

| Command | What it does | Permission | Tier |
|---|---|---|---|
| Search apps / files / quicklinks | Fuzzy subsequence ranking, frecency-seeded from Tinycast's `launcher-ranking.json` | none | 1 |
| Open | `⏎` opens the selected app, file or link | none | 1 |
| Actions panel | `⌘K`: open, open with…, reveal in Finder, copy path/link, pin, delete, set alias | none¹ | 1 |
| Clipboard history | Text and images, search, pin, delete, retention, per-app exclusions | none | 1 |
| Quicklinks | Named URLs and paths, add/delete, actions | none | 1 |
| Calculator | Inline result: arithmetic, brackets, powers, sqrt/trig/log, percentages | none | 1 |
| Unit conversion | Length, mass, data, time, temperature (`5 km to mi`, `100 f to c`) | none | 1 |
| Kill an App | Type `kill`: running user apps by memory with pid/CPU/RSS; the same search field filters them; `⏎` quit, `⇧⏎` force; `esc` returns | none | 1 |
| System: sleep, lock | `pmset` | none | 1 |
| System: restart, shut down | Confirmation first | Automation (prompted) | 1 |
| System: empty trash | Confirmation, then removes `~/.Trash` contents | none | 1 |
| System: toggle dark mode | AppleScript appearance | Automation (prompted) | 1 |
| System: toggle hidden files | `defaults` + restart Finder | none | 1 |
| System: flush DNS | `dscacheutil -flushcache` (user cache; the mDNSResponder restart needs admin and is not attempted) | none | 1 |
| Window management | Halves, quarters, maximise, centre, next display | **Accessibility** | 1 |
| Snippets | New snippet, `{{date}}`, `{{time}}`, `{{datetime}}`, `{{clipboard}}`; `⏎` pastes into the front app | **Accessibility** for the paste; falls back to copying | 1 |
| Aliases | Short name for any app, quicklink, snippet or command; typed aliases rank first | none | 1 |
| Global hotkey | Configurable in Settings and applied immediately; the bound chord is read from the preference, never hardcoded | none | 1 |
| Menu-bar item | Same search field, plus recent apps when empty | none | 1 |
| Settings | Hotkey, retention, exclusions, launch at login, file indexing, supervisor | none | 1 |
| Restart Launcher | Detached helper relaunches this app | none | 1 |
| Supervisor | Opt-in LaunchAgent that restarts a hung app | none (installs a user LaunchAgent) | 1 |
| Raycast extension shim | — | — | 2 |

¹ "Open With…" uses a file picker; no extra permission.

### Not built

Deferred, deliberately, rather than shipped as stubs:

- **Quick Look preview** for files. File search itself works, but the preview
  panel is not wired; `Space` does nothing yet.
- **Per-item global hotkeys.** Aliases are done; assigning a *chord* to an item
  needs a key recorder and conflict handling and is not shipped.
- **Raycast extension shim** (the only remaining Tier 2 item).
- **"Run as administrator."** There is no elevation surface in the app; nothing
  claims to do it.

Removed at the user's request: emoji picker, calendar/reminders glance, script
commands, file actions.

## Measured

| What | Budget | Measured |
|---|---|---|
| Idle memory (phys footprint, `top` MEM) | < 40 MB | **29 MB** fresh; ~40 MB after opening windows (Tinycast: 53 MB) |
| Idle memory (`ps` RSS, includes shared frameworks) | — | ~104 MB (Tinycast: 53 MB) |
| Hotkey → usable search field | < 50 ms | **33.2 ms** with ⌘Space, warm (`hotkey.log`) |
| Keystroke → filtered rows | < 16 ms | **0.43–9.1 ms** (`hotkey.log`, `query to rows`) |
| Clipboard search, 10,000 entries | < 16 ms | **median 0.37 ms** over 30 runs |
| Opening a 10k history | < 16 ms | **1.20 ms** |
| Restart Launcher | one instance | **1 → 1**, history **299 → 299** |
| Supervisor recovery | restarts a hung app | killed pid 5541 after **36 s stale**, relaunched, logged `reason=heartbeat-stale-36s` |

`ps` RSS counts clean shared pages (SwiftUI/AppKit are mapped by many processes),
which is why it reads about 3× the Activity Monitor figure. Both are reported so
the comparison to Tinycast's "93 MB" is not flattering by choice of metric.

Network: there is no networking code in the app. Nothing is fetched at idle or on
demand; the calculator and conversions are local.

## Restart and supervision

Two different failures, two different mechanisms:

- **Restart Launcher** (command): spawns `/bin/sh` detached, which waits a second,
  `TERM`s this pid, waits for it to disappear and `open -g`s the bundle. The
  relaunch does not depend on the dying process, so a busy main thread does not
  block it.
- **Supervisor** (opt-in, Settings → Supervision): a LaunchAgent runs every 15 s
  and compares `~/Library/Application Support/TinycastNative/heartbeat` with the
  clock. The heartbeat is written by a main-run-loop timer every 5 s, so a hard
  hang stops it. Older than 30 s → kill and relaunch, with a lock directory and a
  60 s cooldown so it cannot fork-bomb, and a line in `supervisor.log` naming the
  pid and the reason. A command inside the UI cannot fix a hung main thread; this
  is why the agent exists.

Default is **off**; the test above enabled it, verified a 36 s recovery, then
removed it again. `tinycastnative://supervisor?on=1` installs it, `?on=0` removes it.

## Debug and automation routes

The hotkey is stored in `hotkey.keyCode` / `hotkey.modifiers` for the
`com.xapqrt.tinycastnative` domain and read at launch. Settings → Change… records a
new chord, rebinds it in place, and keeps the old one if the new one cannot be
registered. `hotkey.log` records the requested and the bound chord, so a mismatch
is visible rather than silent.

The app answers `tinycastnative://` URLs, which is also how these behaviours were
verified without a human at the keyboard:

| URL | Effect |
|---|---|
| `tinycastnative://show` | open the launcher |
| `tinycastnative://query?q=saf` | open with a query typed |
| `tinycastnative://clipboard` / `quicklinks` | open that tab |
| `tinycastnative://kill` | open the running-apps list |
| `tinycastnative://actions` | open the actions panel for the current row |
| `tinycastnative://settings` | open Settings |
| `tinycastnative://hotkey?code=49&mods=256` | rebind the hotkey (used to verify live rebinding) |
| `tinycastnative://restart` | run Restart Launcher |
| `tinycastnative://supervisor?on=1` / `?on=0` | install / remove the watchdog |
| `tinycastnative://selftest?detached=1` | **debug:** run the keyboard suite without activating or showing a window |
| `tinycastnative://render?mode=dark&path=/tmp/x.png` | **debug:** draw the real view to a bitmap, no window |
| `tinycastnative://appearance?mode=dark` | **debug:** force dark/light appearance |
| `tinycastnative://hang` | **debug:** block the main thread for 60 s (supervisor test) |

## Full-screen apps

The panel is a borderless `NSPanel` at `.popUpMenu` level with
`[.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]`. The app is
an accessory (menu-bar) app and never changes its activation policy — a policy flip
is what makes the window server move the user to another Space.

Showing does `makeKeyAndOrderFront` then activates, because macOS only delivers
keystrokes to the active app; a menu-bar app whose window is `.fullScreenAuxiliary`
joins the full-screen Space rather than switching to it.

Dismissal is explicit only: Esc, running a row, or a click outside the panel. A lost
key window (activation bounce) re-makes the panel key once and never hides it. Every
show and hide writes a line to `hotkey.log` with the trigger, level, behaviour,
`NSApp.isActive` before/after, `isKeyWindow` and whether a Space change fired.

Menu → **Test over full-screen (takes the screen ~10 s)** opens a real full-screen
Space, shows the launcher over it, records the result to `fullscreen-test.json`, then
restores the window, the previous app and the Space. A 20 s watchdog tears it down if
anything stalls. It runs only when chosen; nothing automatic takes the screen.

## Look and keyboard

Graphite surfaces with one warm amber accent, quiet hairlines, no gradients or
glow. Tokens live in `ThemeSpec` so contrast is computed rather than eyeballed; the
checks print the ratios:

| | body text | secondary | accent on base | text on accent |
|---|---|---|---|---|
| Dark | 16.56:1 | 7.34:1 | 9.79:1 | 10.14:1 |
| Light | 17.04:1 | 5.73:1 | 4.52:1 | 4.84:1 |

Increase Contrast strengthens hairlines and secondary text; Reduce Transparency
swaps the material for a flat surface; Reduce Motion drops the 90/120 ms
animations. Selection is a 14% accent fill plus a 2 px leading accent bar.

Both appearances were rendered from the real view with
`tinycastnative://render` into `docs/theme-dark.png` and `docs/theme-light.png` —
no window was created or raised to check them.

### Keyboard

| Key | Action |
|---|---|
| ↑ / ↓ | move the highlight, scrolled into view |
| ← / → | previous / next tab **when the query is empty**; otherwise the caret moves |
| Tab / ⇧Tab | next / previous tab |
| ⌘1 ⌘2 ⌘3 | Search, Clipboard, Quicklinks |
| ⏎ | open, copy or run the row |
| ⇧⏎ | secondary action (force quit, paste) |
| ⌘K | actions panel |
| esc | back a level: help → actions → kill → tab → close |
| ? | keyboard cheatsheet |
| ⌘, | settings |

Navigation is intercepted in `LauncherPanel.sendEvent` because a single-line
`NSTextField` consumes arrows and Esc itself and never forwards them to its
delegate. The search field stays first responder throughout.

## Keyboard model

The search field is the launcher's only responder, and it stays in the view in every
mode. Kill mode and the actions panel are filters over that one field, not separate
screens:

- `kill` switches the list to running apps and changes the placeholder; arrows move,
  `⏎` quits, `⇧⏎` force-quits, `esc` returns to commands.
- Typing and backspace always edit the query. Deleting the last character leaves you
  in a filtered kill list, never jumps out.
- Invariant: while the panel is visible, the key window's first responder is the
  search field or its field editor. The self-test asserts it.

`tinycastnative://selftest` posts key events and records what happened in
`selftest.json`; `TinycastChecks` fails if the field is not focused, if arrows do not
move the selection, if Return does not quit, or if Esc does not leave the mode.
In this environment CGEvent posting to our own process was dropped by the window
server, so the self-test falls back to `NSEvent` delivered through the same responder
chain and records `"mechanism": "NSEvent fallback"`.

## Permissions

- **None** for search, clipboard, quicklinks, calculator, snippets (creation),
  system commands listed as "none", kill, restart and the supervisor.
- **Accessibility** for window management and for pasting a snippet into the front
  app. Requested only when you run one of those; the app never asks at launch, and
  Settings shows the current state with a button to the right pane. Without it, a
  snippet is copied instead of pasted and window commands explain why they cannot run.
- **Automation** (System Events) for restart, shut down and dark mode; macOS
  prompts the first time.
- **Files and folders** never prompted at launch: indexing Desktop/Documents/
  Downloads is off by default and only starts if you turn it on in Settings.

Clipboard capture skips secure input (`IsSecureEventInputEnabled`) and every app in
the exclusion list — 1Password, Bitwarden, Dashlane, Keychain Access, Proton Pass,
LastPass, KeePassXC and Apple Passwords by default — and the list is editable.

## Layout

```
Sources/TinycastKit/      models, fuzzy ranking, LaunchCenter, SQLite stores,
                          migration, calculator, local aliases/snippets,
                          process filter + shell helper
Sources/TinycastNative/   AppKit shell: hotkey, panel, SwiftUI views, commands
Sources/TinycastChecks/   assertion runner (123 checks: keyboard, presentation, contrast, launch, data)
scripts/build-app.sh      release binary → ad-hoc signed .app
```

## Credits and licence

This is an independent implementation. It was informed by reading
[abue-ammar/tinycast](https://github.com/abue-ammar/tinycast) (AGPL-3.0), in
particular the activation-policy technique and the launch call that causes the
deadlock. No source files were copied; behaviour and the Carbon hotkey approach
were reimplemented. See `NOTICE.md`.

Tinycast Native is released under the MIT licence (`LICENSE`).
