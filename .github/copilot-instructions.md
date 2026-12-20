# Working on Lumen

Lumen is a free Raycast alternative built for personal use on macOS. Keep
changes focused, preserve keyboard navigation, and keep local search usable
without an account, network connection, or installed embedding model.

## Architecture

- Keep the portable C++20 engine in `src/search/` independent of AppKit.
  Name matches should appear before semantic results.
- In `src/models/`, `onnx.cpp` and `coreml.mm` implement `model.hpp`. Both
  share `tokenizer.hpp` and return normalized 384-dimensional vectors. Keep
  their indexes separate and invalidate incompatible caches when changing embeddings.
- In `src/app/`, `launcher.mm` coordinates the launcher, `palette.mm` renders
  the panel, and `session.hpp` handles restoration. Update AppKit on the main
  thread. Keep slow work off it and discard stale results when the query or
  scope changes.
- Keep each provider and its automation script together under `src/extensions/`.
  Implement `LMExtension` and `LMEntry` from `commands.h` and register providers
  in `LMCommands` in `commands.mm`. Update the Makefile's shared source and
  script lists so both app bundles include new resources.
- Use paths relative to `src/` for includes across modules. Keep build and
  model preparation utilities in `tools/` and checks in `tests/`.

## Privacy and dependencies

- Keep note indexing opt-in. Never send launcher queries to a remote service
  while the user types or automatically load previews on session restore.
- Keep Spotify refresh tokens in Keychain through `src/extensions/spotify/spotify_store.mm`. Never
  log credentials or persist sign-in input, browser records, or playback results.
- Pass arguments to bundled automation scripts as data, not executable source.
  Keep downloads pinned and checksum-verified in `tools/deps.sh`.
- Do not commit `.build/`, app bundles, downloaded models, or personal indexes.

## Validation

Run the checks relevant to the change. Add focused regression cases alongside
the existing tests, and update `README.md` when commands or setup change.

| Change | Check |
| --- | --- |
| Engine or ONNX inference | `make test` on macOS or x86-64 Linux |
| Commands, sessions, or Spotify authorization | `make test-extensions` on macOS; keep the test credential store isolated |
| Chrome or Spotify automation | `node --test tests/*.test.js` |
| AppKit, packaging, or Core ML | `make app` or `make coreml` on macOS 15+ as appropriate |

For launcher UI changes, exercise the affected flow on a Mac. Report any
platform-specific checks you could not run.
