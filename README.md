# coax-remote

Turn your phone into a remote for [Coax](https://apps.apple.com/app/id6752622762) running on
a Mac. Channel up/down, shuffle, jump to any channel, both of Coax's
[two full screens](#two-full-screens), the info overlay, and a tappable channel
guide — served from the Mac itself, so there's no app to install.

Add it to your Home Screen and it launches chrome-less, like a native remote.

<p align="center">
  <img src="docs/screenshot.png" width="300" alt="The remote on an iPhone: current channel, channel up/down, chaos, full screen, weather and search">
  &nbsp;&nbsp;
  <img src="docs/screenshot-guide.png" width="300" alt="The channel guide open on an iPhone: every channel, tappable">
</p>

Above: the remote running as a Home Screen web app on an iPhone. On the left, the
status panel shows what's on and the volume keys are greyed out — this Mac feeds a
TV over HDMI, which owns its own volume (see [caveats](#notes-and-caveats)). On the
right, the channel guide: every channel Coax generated, tap to tune.

```
iPhone ──http──▶ Hammerspoon ──menu bar──▶ Coax
```

Coax has no scripting interface, so this drives it the two stable ways there are.
Mostly the **menu bar**, via `hs.application:selectMenuItem` — the most reliable
handle on the app, and the only one that survives the video area being a single
Metal-drawn view. But some controls exist *only* as on-screen HUD buttons with no
menu item and no key shortcut — the info pane, and the `FULL SCRN` panel toggle —
so those are reached by walking the window's **accessibility tree** and matching a
button on its description. Channel up/down are `Watch ▸ Channel Up/Down` (Coax
1.5.4+), falling back to the arrow keys on older builds.

## What you get

A web remote (the main thing), plus two other ways in — all on one dispatcher:

| Front end | How | Good for |
|---|---|---|
| **Web** | `http://your-mac:8765` | the remote itself; add to Home Screen |
| **CLI** | `coax full`, `coax ch 113` | Shortcuts over SSH → Siri, Action Button, widgets |
| **File** | `echo u > /tmp/coax_cmd` | anything that can write a file |

### Commands

| Command | Does |
|---|---|
| `u` / `d` | channel up / down |
| `scrn [on\|off]` | the stream panel full screen — Coax's own **FULL SCRN** |
| `full [on\|off]` | the app *window's* full screen — [a different axis](#two-full-screens) |
| `info [on\|off]` | the info / EPG overlay on top of either — a cinema declutter |
| `ch <n>` | tune to a channel number |
| `find <text>` | tune to the first channel matching text — `find horror`, `find tarantino` |
| `chaos [category]` | random channel, never the one already on |
| `cat <category>` | first channel of a category |
| `weather` / `whatson` / `recent` | the one-off channels |
| `list [category]` | the guide, as text |
| `theme [retro\|modern]` | switch theme |
| `wt` / `multi` | Watch Together / Multi-Window |
| `vol <up\|down\|0-100>` / `mute` | system output volume; on an HDMI TV, `mute` is Coax's own — see below |
| `timer [off\|10\|30\|60\|end]` | Coax's sleep timer; `end` stops after the programme on now, no argument cycles end → 30 → 60 → off |
| `status` | what's on, both full screen states, volume |
| `open` / `quit` | launch / quit Coax |
| `screenoff` | put the display to sleep |
| `help` | the list above |

Categories: Genre, Studio, Decades, Recents, Director, Collections, Actors, Chaos,
Now Playing, Weather — matched loosely, so `nowplaying`, `now playing` and `now` all
work. Aliases exist for the obvious alternatives (`up`, `next`, `fs`, `shuffle`,
`tune`, `guide`, `power`, `sleep`, …).

## Two full screens

> **Coax 1.5.4** plays full screen in a second window, and Escape now takes the
> app *window* out of macOS full screen instead of leaving the player. So `scrn
> off` brings the guide window forward and presses the pane's **Bring Back**,
> which is how Coax itself returns the stream to the guide. Entering, the info
> toggle and the state read below are unchanged (1.5.4 labels the hidden info
> pane `Show info pane`).

Coax has two, they are independent, and mixing them up is the single most likely
way to be confused by this remote — so:

| | What it resizes | When you want it |
|---|---|---|
| **`scrn`** | the **stream panel** inside the app — the guide plays its stream in a pane beside the EPG, and this hands the whole app view to the player | every time you sit down to watch |
| **`full`** | the **app window**, against the desktop | once, when you first set the Mac up on the TV |

**On the phone they share one key: tap for the panel, hold for the window.** The
key is labelled `⛶ FULL SCRN` with a `HOLD: WINDOW` hint underneath, lights up
while the panel is full, and the status line reads `full scrn` or `in guide`.

A hold rather than a double-tap, deliberately. The panel takes a moment to swap,
and the instinct when a press looks like it missed is to press again — under a
double-tap scheme that second press would fire the rare command at exactly the
wrong moment, yanking the window out of full screen mid-film. A hold is the one
gesture an impatient thumb can't produce by accident. It commits at 600 ms, gives
you a two-beat haptic and lights the key when it does, and aborts if your finger
travels more than 12 px, so scrolling past the key never triggers it.

### Why this needed its own command

`scrn` is not `full` with a different argument, because Coax labels **both** of
them `"Enter Full Screen"` in the accessibility layer. The menu item of that name
resizes the window; a HUD button with the identical description resizes the panel.
The panel has no menu item and no key shortcut at all, so entering means finding
and pressing that button.

Leaving sends **Escape** instead of pressing `Back to Guide`, because the player's
HUD auto-hides after a few seconds and takes its whole accessibility subtree with
it — by the time you want out, there is often no button left to press. Escape works
either way.

Reading the state is a three-way match for the same reason:

| What's in the accessibility tree | State |
|---|---|
| an `Enter Full Screen` button | guide — panel not full |
| a `Back to Guide` button | player, HUD still up — panel full |
| nothing at all | player, HUD hidden — panel full |

The guide's own HUD never auto-hides, so an empty tree is unambiguous. After
acting, `scrn` waits for the view to actually swap and reports **what it observes**
rather than what it was asked for — the web remote paints its key from the state
travelling back with that reply, and a press that didn't take should say so.

## Install

Requires [Hammerspoon](https://www.hammerspoon.org/) and Coax.

```sh
git clone https://github.com/bisacciamd/coax-remote.git
cd coax-remote

# Hammerspoon loads modules from ~/.hammerspoon
ln -s "$PWD/coax.lua"         ~/.hammerspoon/coax.lua
ln -s "$PWD/coaxweb.lua"      ~/.hammerspoon/coaxweb.lua
ln -s "$PWD/coax-remote.html" ~/.hammerspoon/coax-remote.html
ln -s "$PWD/bin/coax"         /usr/local/bin/coax      # optional CLI
```

Add to `~/.hammerspoon/init.lua`:

```lua
coax = require("coax").start()
```

Then **grant Hammerspoon Accessibility** in System Settings → Privacy & Security
→ Accessibility. This is the step everything depends on: it's what lets
Hammerspoon read Coax's menus. (Hammerspoon is signed, so the grant sticks —
an ad-hoc AppleScript helper loses it on every rebuild.)

Reload the config. You'll see a `Coax remote loaded` alert, and the token is
generated into `~/.hammerspoon/coax-token`.

### Get the URL onto your phone

```lua
-- in the Hammerspoon console
coax.web.url("your-mac.local")
```

Open that in Safari on the phone → Share → **Add to Home Screen**. The token is
carried in the bookmark, so you never type it.

### Options

```lua
coax = require("coax").start({
  port       = 8765,
  interface  = nil,          -- "localhost" to refuse anything off-machine
  extraHosts = { "tv-mac" }, -- extra hostnames you reach it by (see Security)
  web        = true,
  alert      = true,
})
```

## Security

This hands whoever reaches it control of your Mac, so:

- **Token on every route**, as `?t=` or an `X-Coax-Token` header. Generated on
  first run into `~/.hammerspoon/coax-token` (chmod 600, 128 bits), compared
  without early-exit, and never expires — your bookmark keeps working across
  restarts.
- **The token is scrubbed from the address bar.** The page stashes it in
  `localStorage` and `replaceState`s it out of the URL, so it doesn't linger in
  browser history — or in a screenshot you post somewhere.
- **DNS-rebinding guard.** Requests whose `Host` is a real domain are refused; a
  browser only ever reaches this by IP, `localhost`, `.local` or a tailnet name.
  Add your own names via `extraHosts`.
- **It is plain HTTP on your LAN.** Anyone already sniffing that segment can read
  the token. Treat it as house-key-grade, not password-grade. If you want it
  off-LAN, put it on [Tailscale](https://tailscale.com/) rather than forwarding a
  port.
- Commands run from a fixed dispatch table — no shell is constructed from input.

## Notes and caveats

**Volume may do nothing, and that's macOS; mute is Coax's own.** If your Mac
outputs to a TV over HDMI/DisplayPort, macOS exposes no software volume for it —
`outputVolume()` returns `nil` and the set runs its own mixer — so the volume keys
grey out. (Coax 1.5.4's `Watch ▸ Volume Up/Down` change nothing audible here, so
they aren't used.) `mute` then presses Coax's own Mute button in the guide's
control column, which silences everything Coax plays, Weather music included.
From the full-screen player it hops to the guide, presses, and hops back (~2.5 s).

**Haptics: one tick, and only on iOS 17.4+.** WebKit never shipped
`navigator.vibrate`, and iOS 26.5 patched the scripted-haptic trick, so a web
page gets a single fixed system tick and no control over intensity. Each key
carries an invisible `<input type="checkbox" switch>` (clipped with `clip-path`,
which clips hit-testing) so your finger lands on a real control and iOS ticks.
Per-button *feels* only materialise where `navigator.vibrate` exists (Android);
elsewhere the difference is carried by the press animation.

**The channel guide** is a full-screen sheet over the remote: every channel by
category, what's on now under each, the current channel highlighted, and a
filter box (number, channel or film). The remote's keys each carry an invisible
iOS switch for the haptic tick, and a finger that starts a scroll on one drags
the switch instead, so the guide never sits under them: it has its own scrolling
pane, and its rows are plain taps. It refetches when reopened after a minute.

**Channel titles go stale.** Menu titles embed the current programme
(`CH 113: Horror - Nope (6:45PM-9PM)`), so a lookup refetches the menus and
retries once. That's why an occasional command takes a beat longer.

**What's on comes from Coax's widget file.** Up to 1.5.3 Coax put the channel in
its window title (`CH 113: Horror`). 1.5.4 titles the window after the library
(`Film`) instead, but writes `now-playing.json` into its app group
(`~/Library/Group Containers/group.pro.out-to-lunch.coax/`) for its new widgets,
rewritten on every channel change. The remote reads the tuned channel, and the
programme airing on it, from there. The file is the whole guide (~1 MB), and a
full `hs.json` decode blocks Hammerspoon for seconds, so it is read raw and only
when its mtime changes. The window title is still tried as a fallback for older
builds.

**Coax's own API is read-only.** 1.5.4 also ships a `coax` CLI
(`Coax.app/Contents/Helpers/coax`) and an HTTP API on port 2629. Both are for
lineups and schedules: there's no verb to tune, report the tuned channel, or touch
either full screen. So they don't replace any of this, and `bin/coax` here is a
different program that happens to share the name. Don't put both on your `PATH`.

**Double-tap zoom** is disabled with `touch-action: manipulation`; pinch-zoom is
deliberately left working.

Every command and reply is logged to `/tmp/coax_log`.

## API

| Route | Returns |
|---|---|
| `GET /api/status` | `{running, channel, num, name, now, panel, full, infoShown, coaxMuted, device, volume, muted, canVolume, sleepTimer}` — `now`, `coaxMuted` and `sleepTimer` need Coax 1.5.4+; `sleepTimer` is absent when off |
| `GET /api/guide` | `[{num, name, cat, now}, …]` — `&fresh=1` bypasses the menu cache |
| `GET /api/cmd?c=<cmd>` | `{reply, state}` |

`status` and `guide` never focus Coax, so polling them won't yank the app forward
while you're using the Mac.

### Dashboard tile (Homepage)

```yaml
- Media:
    - Coax:
        icon: mdi-television-classic
        href: http://YOUR-MAC-IP:8765/?t={{HOMEPAGE_VAR_COAX_TOKEN}}
        siteMonitor: http://YOUR-MAC-IP:8765/api/status?t={{HOMEPAGE_VAR_COAX_TOKEN}}
        widget:
          type: customapi
          url: http://YOUR-MAC-IP:8765/api/status?t={{HOMEPAGE_VAR_COAX_TOKEN}}
          refreshInterval: 10000
          mappings:
            - field: channel
              label: On air
            - field: name
              label: Channel
```

with `HOMEPAGE_VAR_COAX_TOKEN` in Homepage's `.env`. `customapi` fetches
server-side, so the container has to be able to reach the Mac.

## Not built

- **Stream Options and Coax's own Shuffle Chaos: reachable, just not wired
  up.** `Watch ▸ Stream Options` lists quality, audio tracks, subtitles and zoom
  as plain menu items, and so is `Watch ▸ Shuffle Chaos`. These are a few lines
  each; they're absent because nothing has needed them yet. (The existing `chaos`
  command picks a random channel itself, deliberately never the one already on,
  rather than using Coax's shuffle.)
- **The TV's own volume** would need HDMI-CEC hardware, DDC, or the set's network
  remote. Per-app volume (e.g. SoundSource) would also do, if it were scriptable.

## Licence

MIT — see [LICENSE](LICENSE).

Not affiliated with Coax or its developer. Coax is lovely; go buy it.
