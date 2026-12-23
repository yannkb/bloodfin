<img src="assets/icon.svg" alt="A grinning shark fin made of blood, in a sea of blood" width="144">

# Bloodfin

A native macOS client for a [Jellyfin](https://jellyfin.org) server, written in
[Blood](https://github.com/anomalyco/blood). Films play through mpv's library; there is no web view.
It is an unofficial client, not part of the Jellyfin project.

*Written with AI.*

## What it does

- **Sign in** with a password or Quick Connect. The session is kept in the Keychain.
- **Home**: Continue Watching, Next Up, and the latest titles of each library.
- **Libraries**: sort by name, date added, release or rating; filter by genre, unwatched and favorites.
- **Pages** for films, series, seasons, episodes and people. Search. Mark as watched or favorite.
- **Player**: resume, audio and subtitle tracks (also separate subtitle files), subtitle size and timing,
  speed, quality limit, previous and next episode, Skip Intro when the server knows where it is, full
  screen, media keys. Progress goes to the server, so any other client can carry on from there.
- **Unsteady connections**: a stream that breaks off resumes by itself once, then offers Try Again.

Not there: music, live TV, photos, books, playlists, admin pages, remote control ("Play On"), SyncPlay,
chapters, timeline previews, choice of audio device, HDR output.

| Keys | |
| --- | --- |
| Space or K, ← →, ⇧← ⇧→ | pause, back 10 s or forward 30 s, 5 s either way |
| 0 to 9 | jump to that tenth |
| ↑ ↓, M | volume, mute |
| < >, S, P N | speed, skip the intro, previous and next episode |
| F or ⌃⌘F, Esc | full screen, close |
| ⌘F, ⌘R, ⌘[, ⌘1 to ⌘9 | search, refresh, back, home and libraries |

## Setup

It needs macOS 15, Blood 0.0.19 and Homebrew's mpv (`brew install mpv`), which the app uses in place and
doesn't contain. Only built and tested on Apple silicon.

```sh
blood build && ./bloodfin      # dev build
scripts/bundle.sh              # dist/Bloodfin.app, signed for this Mac only
scripts/bundle.sh --install    # also replaces /Applications/Bloodfin.app (the old one goes to the Trash)
```

After each rebuild macOS asks once whether the app may read its saved session, because a locally signed
app counts as a new one. Choose Always Allow, or Deny and sign in again.

Settings are in `~/Library/Application Support/Bloodfin/settings.json`. Only pictures are cached on disk.

## Development

```sh
blood test                                       # state, replies, playback rules
JF_STEPS=steps.txt blood test -k drive           # the real app, offscreen, against a real server
```

`src/drive_tests.blood` explains the steps: click, type, press keys, wait for something, save a picture. Use a
throwaway server: playing changes the watch history of the account.

| Folder | What it does |
| --- | --- |
| `src/state/` | Decides, without any I/O: `app` holds the state and what changes it, `player` the same for playback, `api` the requests to the server and the shape of its replies |
| `src/ui/` | Draws the state: `pages`, `stage` (the player) and `look` (shared parts) |
| `src/io/` | Everything with an effect: `outside` (network, pictures, settings, Keychain), `mpv` (the player core) and `native` (bindings to `native/`) |
| `native/` | C and Objective-C: `mpv.c` draws into a texture the UI shows, `net.m` does HTTP through URLSession, `mac.m` media keys, full screen, cursor and display sleep |

`src/main.blood` ties them to a window. The state queues jobs, `outside.blood` carries them out once per turn
of the loop, and native threads wake that loop through a pipe.

Tests sit next to what they test. Every file is in `namespace bloodfin`, whatever its folder.
