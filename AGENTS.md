This is a Blood package (`package.blood` + `.blood` files).
Run `blood guide` for syntax/laws, `blood guide std` for typed stdlib signatures, and `blood guide list` for all topics.
Run `blood check` and `blood test` after edits (both auto-sync disk).

## Branches and releases
- `main` holds releases only, each tagged `vX.Y.Z`. Never commit to it: `scripts/release.sh` moves it.
- `dev` holds finished work for the next release.
- Each task has a branch of its own from `dev`, `feat/…` or `fix/…`, in a worktree of its own: several sessions work here at once.
  Merge it into `dev` once `blood check` and `blood test` pass on both together, then delete it.
- Versions: `feat` raises the middle number, `fix` and `perf` the last. `scripts/release.sh X.Y.Z` sets them; don't edit them by hand.
- Pushing `main` or a tag, and publishing a release, need the owner's go each time.
