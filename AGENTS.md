This is a Blood package (`package.blood` + `.blood` files).
Run `blood guide` for syntax/laws, `blood guide std` for typed stdlib signatures, and `blood guide list` for all topics.
Run `blood check` and `blood test` after edits (both auto-sync disk).

## Branches and releases
- `main` holds releases only, each tagged `vX.Y.Z`. Never commit to it: `scripts/release.sh` moves it.
- `dev` holds finished work for the next release.
- Each task has a branch of its own from `dev`, `feat/…` or `fix/…`, in a worktree of its own: several sessions work here at once.
  Merge it into `dev` once `blood check` and `blood test` pass on both together, then delete it.
- Versions: `feat` raises the middle number, `fix` and `perf` the last. `scripts/release.sh X.Y.Z` sets them; don't edit them by hand.
- `scripts/release.sh` refuses a commit that `prove.py` of the test bench hasn't passed: any commit after the proof needs a new one.
- After cloning: `git config core.hooksPath scripts/hooks`.
- Pushing `main` or a tag, and publishing a release, need the owner's go each time.

## Goals
Scripts in brackets belong to the owner's local test bench (skill `bloodfin-test`), which is not in this repo.
1. **Playing never fails and never loses the place.** Before each release: `blood test` and all 75 scenarios pass (`suite/full.sh`).
2. **A film starts at once.** From the click on Play to the first picture: under 0.5 s on a local server (`start.py`; 0.35 to 0.39 s on 23/12/2026).
3. **The app opens at once.** Median first frame under 300 ms (`launch.py`; 201 to 228 ms on 28/12/2026, the first start of a new binary left out).
4. **Light while it plays.** With its window covered, a 4K film takes at most 10 % of a core (`back.py`; 2 to 8 % on 23/12/2026).

When they conflict: playing reliably, then speed and lightness, then new features.

## Principles
- Play files as they are. The server converts only what mpv can't show right, or what is above the quality limit.
- Native only: no web view. The interface is drawn only when something in it changes.
- `src/state` and `src/play` decide without any I/O; `src/io` acts.
- A fix comes with a test that fails without it. The push hook wants a changed `*_tests.blood` in its commit, or a line `No-test: reason`.
- The app offers, the viewer decides. What skips, opens or changes a film by itself is a setting, off or on "Ask" by default (`8983fa9`, `89c7e9a`). Exception: the next episode plays by itself. Showing a file right needs no setting.
- Support stable Jellyfin versions only. Decided against (28/12/2026): workarounds for bugs in preview versions.
- Decided against: the Keychain or a security chip for who is signed in, as a private file asks nothing and is the same on every
  system (31/12/2026). HDR output, a Homebrew cask, an LG TV version. For now also an iPhone version, as there is no free way to publish it (28/12/2026).
