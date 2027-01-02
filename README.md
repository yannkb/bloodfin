<img src="assets/icon.svg" alt="A twisted red ring whose hole is a play symbol" width="144">

# Bloodfin

A native macOS client for a [Jellyfin](https://jellyfin.org) server, written in
[Blood](https://github.com/anomalyco/blood). Films play through mpv's library; there is no web view.
It is an unofficial client, not part of the Jellyfin project.

## What it does

- **Sign in** with a password or Quick Connect, or get a new password with a PIN. Several accounts, on one or more
  servers, stay signed in.
- **Home**: what to continue, Next Up, live TV and the latest titles, in the order the server keeps for all your apps.
- **Libraries** of films, shows, music, music videos, books, photos, collections, playlists and live TV, each with its
  own tabs, filters, orders and layouts. Search covers all of them.
- **Pages** for every kind of title. A right click opens a menu with what can be done with it; ⌘-click chooses several.
- **Player**: resume, audio and subtitle tracks, a second subtitle, their look and timing, speed, quality, chapters,
  previews on the timeline, intros and credits to skip, the next episode without a gap, trailers, playback info, a window
  that stays on top, picture in picture, if you like by itself when another app covers the film, a choice of sound
  device, clearer voices in surround films, even sound at night, a lower quality offered when the connection is too slow,
  media keys.
- **Music**: a queue to rearrange, shuffle, repeat, lyrics, instant mixes, equal loudness, songs without gaps.
- **Live TV**: channels, guide, recordings and series to record.
- **Photos** full screen, as a slideshow too. **Books** open in the app the Mac has for them.
- **Playlists and collections**: make, fill and sort them, and share playlists. **Downloads** go to the Downloads folder.
- **Other devices**: play on them or let them play here, and watch together with others (SyncPlay).
- **Editing**, for those who may: names, texts, pictures, subtitles, lyrics, identifying a title, merging versions.
- **The server**, for administrators: what plays now, users, devices, activity, libraries, transcoding, tuners and guide,
  recording, plugins, tasks, networking, keys, logs, backups, restart.
- **Unsteady connections**: it reads up to 20 minutes ahead onto the disk when there is room. A stream that breaks off
  resumes by itself once, then offers Try Again.

Not there: other languages than English, a light look, Chromecast, reading books and comics in the app itself, screen
savers, game controllers, finding servers on the network, HDR output. A plugin with settings of its own design opens
them in the browser as well.

| Keys while a film plays | |
| --- | --- |
| Space or K, J L or ← →, ⇧← ⇧→ | pause, back 10 s or forward 30 s, 5 s either way |
| 0 to 9, Home, End | jump to that tenth, to the start, to the end |
| Page Up, Page Down, `,` `.` | next and previous chapter, one frame back or on |
| ↑ ↓, M | volume, mute |
| < >, S, P N | speed, skip the intro, previous and next |
| G, I, T | subtitles on or off, playback info, stay on top |
| F or ⌃⌘F, ⌃⌘P, Esc | full screen, picture in picture, close |

| Keys elsewhere | |
| --- | --- |
| ⌘F, ⌘R, ⌘[, ⌘1 to ⌘9 | search, refresh, back, home and libraries |
| ⌘, | settings and the server |
| ⌘-click, ⇧-click, ⌘A | choose several titles |
| Space, ⌘← ⌘→, ⌘↑ ⌘↓ | with music: pause, previous and next, volume |

## How it plays

mpv decodes on the graphics chip and draws straight into a layer of the window that lies behind the interface. The
interface is drawn only when something in it changes, so a film doesn't redraw the window with each frame. Files are played
as they are; the server converts only what is above the quality limit, and Dolby Vision profile 5, whose colours mpv gets
wrong (a server that converts in hardware needs tone mapping on).

## Next to the official client

Measured on 29/12/2026 with Bloodfin 0.5.0 and the official client for the Mac, in its latest stable version (Jellyfin Media
Player 1.12.0) and its latest preview (Jellyfin Desktop 2.1.0-pre2).

| | Bloodfin | Official, stable | Official, preview |
| --- | --- | --- | --- |
| Window on the screen | 0.3 s | 0.9 s | 0.7 s |
| Data of the home page loaded | 0.5 s | 3.5 s | 3.5 s |
| From the click on Play to the first picture | 0.4 s | 0.4 s | 0.3 to 0.5 s |
| Memory on the home page | 136 MB | 396 MB | 485 MB |
| Memory with a 4K film | 627 MB | 998 MB | 1120 MB |
| CPU with a 1080p film: the app, with macOS's share | 18 %, 52 % | 31 %, 58 % | 30 %, 62 % |
| CPU with a 4K film | 20 %, 54 % | 39 %, 64 % | 38 %, 61 % |
| CPU with a 4K film behind another window | 6 %, 27 % | 11 %, 28 % | 12 %, 30 % |
| Size of the app | 70 MB | 459 MB | 744 MB |

- CPU is in percent of one core. macOS's share is what its video decoder and its window server take meanwhile, the rest of the
  screen included. Bloodfin leaves more of the work to them, so its lead is smaller once they count.
- All three start a film about equally fast: a second series put them in another order.
- Bloodfin takes up to 0.5 s more to draw the home page once its data is there. That wasn't measured for the official client.
- How: MacBook Air M1 with 8 GB, macOS 27.3.1, a Jellyfin 12.4.0 server on the same Mac, default settings, windows of 1240 x 800
  points, one app at a time and in turns, already signed in. Medians of 4 to 10 runs. All played the original files with mpv:
  1080p HEVC at 3 Mbit/s and 4K HEVC 10 bit at 20 Mbit/s, both made for the test. Other films, Macs and networks give other
  numbers.

## Install

For a Mac with Apple silicon and macOS 15 or later.

1. Open the disk image from the [releases](https://github.com/yannkb/bloodfin/releases) and drag Bloodfin to Applications.
2. Open Bloodfin. macOS blocks it, because Apple hasn't checked it. Go to System Settings → Privacy & Security, scroll
   down and click Open Anyway. The button is there for about an hour after the attempt.

## Build it yourself

It needs macOS 15, Blood 0.0.25 and Apple's command line tools (`xcode-select --install`). Only built and tested on Apple
silicon.

```sh
scripts/mpv.py                 # fetches mpv, once and after scripts/mpv.lock changed
blood build && ./bloodfin      # dev build
scripts/bundle.sh              # dist/Bloodfin.app, signed for this Mac only
scripts/bundle.sh --install    # also replaces /Applications/Bloodfin.app (the old one goes to the Trash)
scripts/bundle.sh --dmg        # also makes a disk image
```

`scripts/identity.sh BACKUP` makes a certificate of your own, with which later builds are signed.

A server on https needs a certificate from a public authority. With one that is only trusted in your Keychain the pages
work, but nothing plays: mpv doesn't look there.

Settings are in `~/Library/Application Support/Bloodfin/settings.json`. Beside it, `accounts.json` keeps who is signed in: the
access tokens of your servers, never a password. Other users of the Mac can't read it, but any program you run can, and so can
whoever gets a copy, such as a backup. To make a token useless, sign out while the server can be reached, or remove the device on the server.
Versions up to 0.5.0 used the Keychain, and the first start after them may ask for its password a last time.
On disk the app also caches pictures and, while something plays, what it read ahead.

## Development

`main` holds releases, `dev` what comes next: base changes on `dev`. `scripts/release.sh X.Y.Z` makes a release.

```sh
blood test                                       # state, replies, playback rules
JF_STEPS=steps.txt blood test -k drive           # the real app, offscreen, against a real server
```

`src/drive_tests.blood` explains the steps: click, type, press keys, wait for something, save a picture. Use a
throwaway server: playing changes the watch history of the account.

| Folder | What it does |
| --- | --- |
| `src/state/` | Decides, without any I/O: `app` holds the state and what changes it, `replies` what the server's answers do, `api` and `items` the requests and the shape of titles, the rest one subject each |
| `src/play/` | The same for playing: `player`, `queue`, `streams` (which file and tracks), `wire` (the live connection), `remote` (other devices), `party` (watching together) |
| `src/panels/` | Settings, management and editing: pages of rows made from the server's JSON documents. `panel` is the machinery, `pages` says which documents a page needs, the rest are the pages |
| `src/ui/` | Draws the state: `pages`, `library`, `title`, `music`, `photos`, `picks` (several chosen titles), `panel`, `stage` (the player) and `look` (shared parts) |
| `src/io/` | Everything with an effect: `outside` (network, pictures, settings, accounts), `mpv` (the player core) and `native` (bindings to `native/`) |
| `native/` | C and Objective-C: `mpv.c` runs the player and draws its picture, `net.m` does HTTP, downloads and the live connection through URLSession, `mac.m` media keys, full screen, picture in picture, right clicks, dialogs for long texts, display sleep |

`src/main.blood` ties them to a window. The state queues jobs, `outside.blood` carries them out once per turn
of the loop, and native threads wake that loop with an event of the app.

Tests sit next to what they test. Every file is in `namespace bloodfin`, whatever its folder.

## Licence

Bloodfin's own code is under the [MIT licence](LICENSE). The app you download also contains mpv and the libraries it needs, as
Homebrew built them, so as a whole it is under the GPL, version 3. Their licences and where to find their sources are in
`Bloodfin.app/Contents/Resources/Licences`, their versions in `scripts/mpv.lock`.
