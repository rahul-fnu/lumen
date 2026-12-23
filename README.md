# Lumen

Lumen is a **free Raycast alternative for macOS**. Press **Option-Space** to
launch apps, find files, switch Chrome tabs, or search Spotify. Select an app
and press **Tab** to see its commands.

I built Lumen purely for personal use, but anyone is free to use it.
If you find a bug, need a feature, or have an improvement to share,
you're welcome to open an issue or send a pull request.

Lumen uses a C++20 search engine and a native AppKit interface. Local search
runs on your Mac without an account or a server. Spotify's optional catalog
and playback integration requires a Spotify sign-in.

## Build and run on a Mac

Use a recent macOS release and Xcode Command Line Tools (`xcode-select --install`
if missing). Extract the archive and run these commands from the `lumen` directory:

```sh
make -j2 app
make model
open Lumen.app
```

`make app` creates an ad-hoc-signed app for the current Mac. Move `Lumen.app`
to Applications if desired. It includes ONNX Runtime. `make model` optimizes
the pinned [INT8 MiniLM model](https://huggingface.co/Xenova/all-MiniLM-L6-v2)
offline and compares single-query and batched embeddings against the original
before installing the `.ort` graph and vocabulary under
`~/Library/Application Support/Lumen/native/`. This avoids repeating graph
optimization at startup; it does not generate machine code. Generate it on
the target Mac. Skip `make model` for name search without semantic results. Restart after
adding the model. Existing raw `.onnx` installations are still supported.

Model downloads occur during setup only. `tools/deps.sh` checks SHA-256 digests before
using the dependencies. The `.build` folder holds downloaded archives, compiler
output and test files; it isn't needed to run the installed app.

### Apple Core ML build (macOS 15+, current Command Line Tools)

```sh
make coreml
open Lumen-CoreML.app
```

This alternative calls the system Core ML framework directly, so it doesn't
require full Xcode or the `coremlcompiler` command. It compiles a pinned
[FP16 export of the same MiniLM model](https://huggingface.co/haihengh/all-MiniLM-L6-v2-coreml)
(Apache-2.0), not a conversion of the quantized ONNX file. `make compile-model`
alone produces `.build/model/MiniLM.mlmodelc`. `make coreml` also runs the
native search checks and packages the compiled model and vocabulary in the
app, without downloading or linking ONNX Runtime. It needs no `make model`.
Quit the other build before starting this one; both register Option-Space.

Core ML chooses the CPU, GPU or Neural Engine. The export takes a fixed
256-token input, so short queries may run faster on the dynamic INT8 path.
Both paths use the same tokenizer and 128-token truncation. They keep separate
vector indexes because FP16 and INT8 embeddings can differ. Compare
`make coreml-bench` and `make bench` on the same Mac to choose a backend.

## Use

- Lumen runs in the macOS menu bar instead of the Dock. Click its magnifying
  glass or press **Option-Space** to toggle the search bar. Right-click or
  Control-click the icon for extensions, index status, settings and Quit.
- Type to expand results. Each row shows the item's icon, title and type.
  File locations appear on a second line; hover for the full path.
- Type a domain or HTTP(S) URL directly in the main bar. Return or a click
  opens the website in Chrome. **Command-Y** (Preview) opens an inline web
  preview; Escape closes it. Previews contact the site only on request,
  use a temporary WebKit data store, and disable page JavaScript. Sites that
  require scripts or a signed-in browser may only work in Chrome.
- **Up/Down** selects, **Return** opens, **Escape** goes back or hides Lumen,
  **Command-Q** quits.
- **Command-K** opens actions for the selection. **Command-Return** reveals a
  file in Finder and **Command-Shift-C** copies a path or link.
- **Command-R** refreshes the current extension, or the index and quicklinks
  when you're at the main search bar.
- Try `am` for Activity Monitor, `vscode` for Visual Studio Code, `chrme` for
  Google Chrome or `spotfy` for Spotify. Word prefixes can be in any order:
  `settings system`, `resume 2026` and `tax return` match System Settings,
  `2026_Resume_final.pdf` and `tax-return-2025.pdf`.
- With the model, try `what is draining my battery`,
  `sign a PDF`, or `schedule a meeting`.
- Right-click the menu bar icon and enable **Search Inside Local Text Notes** to match note passages.
  For example, `winter vacation` can find `abc.md` describing a family ski trip.

If **Option-Space** doesn't open the panel, right-click the menu bar icon
and choose **Show Lumen**. The menu also shows whether macOS granted the
shortcut. If it's in use, quit the other launcher (including any second
Lumen build) or change its shortcut, then choose **Retry Option-Space**.
If it shows registered, choose **Re-register Option-Space**. Lumen also
re-registers after wake and retries an unavailable shortcut when an app quits.
The shortcut doesn't require Accessibility or Input Monitoring permission.

### Resume a search

Hide Lumen with Option-Space or switch to another app. When you return, the
previous search is selected so you can continue or replace it by typing.
**Command-L** (New Search) clears the saved search and returns to the main bar.

Across restarts Lumen stores the last query, menu path and row positions in
local app preferences. It omits sign-in prompts, inputs containing `@`, long
inputs over 2,048 characters, and URL query strings and fragments. It does
not save browser records, previews or Spotify result lists. Chrome lists
reload when revisited; Spotify results resume at the previous search prompt
after a full quit. No playback or preview is started automatically.

### Search scope and privacy

Lumen searches `/Applications`, `/System/Applications`, `~/Applications`,
Finder, Desktop, Documents and Downloads. Allow folder access in macOS when
prompted. Hidden entries, symlinks, app internals, `node_modules`, `venv`,
and `__pycache__` are skipped. It doesn't modify Spotlight settings.

Lumen watches these folders with macOS FSEvents. It batches additions, removals
and renames into background refreshes, including app installations and replacements.
Editing file contents triggers a refresh only for `.txt` and `.md` notes with
note search enabled. Command-R still requests an immediate rescan at the main bar.

Successful opens of local apps, files and folders through Lumen affect ranking
within each kind of name match. Each open adds one point; scores halve every
14 days. Lumen keeps up to 256 paths, their scores and a timestamp locally in
`~/Library/Application Support/Lumen/usage.bin` (owner read/write only).
This file contains no queries, web links, browser records or file contents.
Reveal and Copy Path don't count. To reset ranking, quit Lumen and delete
`usage.bin`. No search or usage history is sent to a service for ranking.

By default, only names, parent folder labels and curated descriptions of common
Mac apps are embedded. Note search reads up to 8 KiB and four 80-word passages
from each local `.txt` or `.md` file. It skips dataless cloud placeholders.
The graph stores embeddings and numeric label keys rather than raw text. Treat
it as private. Disabling note search removes those matches, not necessarily all
residual bytes. To erase indexes and model files, quit and remove the Lumen
data directory under `~/Library/Application Support/` (including older versions).

## Extensions

### Command aliases

Type an alias in the main search bar and press Return. Nothing opens or
searches a remote service as you type.

| Input | Action |
| --- | --- |
| `t` | Show open Chrome tabs |
| `t release notes` | Show tabs matching `release notes` |
| `g headphones` | Search Google in Chrome; use Command-Y to preview first |
| `sp Radiohead` | Find the artist on Spotify using your current Spotify setup |

Aliases are case-insensitive and match whole words. `g` or `sp` without
an argument opens the usual prompt. Typing `gmail` or `spotify` still runs
normal search. Alias labels appear beside commands in the extension list.

### Browse commands

Select any application and press **Tab** (or click **Extensions** in the footer)
to browse just that app's commands. Return on the app itself still launches
it. Every app offers Open, Reveal in Finder and Copy Path. **Escape**, **Shift-Tab**
or Backspace in an empty field restores the previous search, one level at a time.
**Command-E** still shows all commands, and you can search for a command by name.

### Google Chrome

- `chrome` → Tab → Return opens **Search Tabs**. Type to filter and press Return to switch.
- `chrome` → Tab → `example.com` → Return opens the website in Chrome. Bare domains use HTTPS.
- `chrome` → Tab → `google` or `amazon` → Return prompts for a search. If you
  type words that don't match a command, choose Google or Amazon directly.
- `chrome` → Tab → `claude` → Return opens a new Claude chat in Chrome.
  **Claude Chat History** opens Claude's recent chats. Sign in on the site if needed.

You can also search bookmarks, history, windows or all sources. Type multiple terms to narrow the list, use
`-term` to exclude a word, or `\-term` to match a literal dash. Return switches
to the selected tab or window. Command-K on a tab also offers Close Tab.
Other commands open a tab, create normal, incognito or guest windows, open
the current regular web page in a guest window, and name the front window.

Live tab and window actions use Apple Events. Allow Lumen to control Google
Chrome when prompted, or use **System Settings > Privacy & Security >
Automation**. Only regular windows are listed. Chrome searches run on demand,
not while you type in the main launcher. They read local Chrome bookmarks
and up to 2,500 recent visible history entries per Default/Profile directory
using read-only SQLite. Up to 100 matches are shown; type to filter the loaded
set. Saved web pages open in Chrome's current profile. Browser results are
not added to the embedding index or sent to a service.

### Spotify

You don't need to start Spotify first. Lumen opens Spotify for Mac when
you choose Play or Open in Spotify, not while you type. If Spotify Connect
has no active player, Lumen plays the selection on your Mac using Apple
Events. Allow Automation access if macOS prompts you.

Paste a track, playlist or artist link in the main bar to open it directly
in Spotify. For a Spotify share URL, Open in Chrome is also available.
**Single-click** a playable result or use **Command-Return** to open the
item in the desktop app instead of starting playback. Return still plays it.

Type `spotify` → Tab, select **Play Song**, **Play Playlist** or **Play Artist**,
then enter the name, `open.spotify.com` share link or `spotify:` URI. Return
finds matches; select a result and press Return to play. You can also type a
name directly in the Spotify command list and choose the item type or open
the search in Spotify.

**Without setup**, links use the Spotify Mac app via Automation. Names open
Spotify's own search so you can choose what to play there.

**For in-launcher name search and playback**, use a Spotify Premium account:

1. Create a Web API app in the [Spotify developer dashboard](https://developer.spotify.com/dashboard).
   Set the redirect URI to exactly `lumen-spotify://callback`.
2. In Lumen, choose **Connect Spotify**, paste the public **Client ID** (never
   the client secret) and authorize playback in the browser.
3. Search by name and select a result. Lumen sends submitted names to
   Spotify's catalog and uses the active Spotify Connect device when available.
   Paste a playlist link if it isn't in the public catalog.

Lumen uses OAuth with PKCE and only requests `user-modify-playback-state`.
The refresh token goes in macOS Keychain. **Disconnect Spotify** removes
the local connection. Revoke access in your Spotify account to remove the grant.

**If Keychain denies access**, Lumen shows the macOS error code. You can still
open the same search in Spotify. Unlock your login keychain, select **Retry
Keychain**, and approve access if you recognize the build. **Reconnect Spotify**
starts a new browser sign-in using the saved public client ID. A failed read
does not erase the login or save the token outside Keychain.

By default Lumen is ad-hoc signed, so macOS can treat a rebuilt app as a
different requester. If you have an Apple Development signing identity, use
the same identity for successive builds, for example
`make coreml SIGN_IDENTITY="Apple Development: Your Name (TEAMID)"`.
The `app` target accepts the same option.

### Custom quicklinks

Create `~/Library/Application Support/Lumen/quicklinks.json`
with a list of HTTPS commands, then press Command-R at the main search bar.

```json
[
  {"title": "Open GitHub", "url": "https://github.com/"},
  {"title": "Search GitHub", "alias": "gh", "url": "https://github.com/search?q={query}",
   "bundleIdentifier": "com.microsoft.VSCode"}
]
```

With the example above, `gh swift` searches GitHub for `swift`. An optional
alias starts with a letter and can contain up to 16 ASCII letters, digits,
hyphens or underscores. Built-ins and earlier quicklinks take priority over
duplicates. `{query}` prompts for text if no argument is supplied.
Lumen encodes the text and opens the link only
when you press Return. An optional `bundleIdentifier` also adds the quicklink
to that app's Tab menu. Quicklinks open in your default browser and cannot run
scripts. Native extensions use the `LMExtension` interface in
[`src/extensions/commands.h`](src/extensions/commands.h).

## Project layout

Run `make` from the repository root. Build outputs stay in `.build/` and
the two app bundles.

| Directory | Contents |
| --- | --- |
| [`src/app/`](src/app/) | macOS entry point, menu bar, hotkey, search panel, session restoration and app metadata |
| [`src/search/`](src/search/) | File scanning, name ranking and vector search |
| [`src/models/`](src/models/) | Shared model interface, tokenizer and ONNX/Core ML backends |
| [`src/extensions/`](src/extensions/) | Command registry, aliases and quicklinks; each provider lives with its automation script |
| [`tests/`](tests/) | Native search and extension checks, benchmark driver and JavaScript tests |
| [`tools/`](tools/) | Dependency downloads and model preparation tools |

## Performance and validation

`src/search/engine.cpp` uses packed, normalized UTF-8 names, binary prefix lookup and
rare-byte substring matching. Exact names, prefixes, app initials and substrings
rank above reordered word prefixes, joined abbreviations and finally up to four
typo guesses. Punctuation, case changes and transitions between letters and
digits separate words. Each query word needs a distinct name word. Typos allow
one edit for 4–7 characters and up to two for longer words, including adjacent
swaps. Short words and numbers aren't spell-corrected. Fewer edits rank first.
Name results appear before inference. Queries
with fewer than three characters or eight name matches bypass the model.
The UI cancels superseded work before dispatch and ignores stale completions.
Repeat queries reuse cached semantic hits without the 16 ms typing delay;
name ordering always reflects the latest opens.

In `src/models/`, `tokenizer.hpp` implements MiniLM WordPiece tokenization.
`onnx.cpp` runs a CPU ONNX session and `coreml.mm` uses Apple's compiled model. Both return
384-dimensional unit vectors. Indexing groups up to 32 similar-length labels
per batch. First-run embedding of a large collection can take minutes. Refresh
only embeds changed labels. The next launch memory-maps an unchanged graph.

`src/search/vector.hpp` uses float16 storage and float32 accumulation, with ARM NEON
and x86 F16C/FMA implementations. USearch scans up to 4,096 labels exactly
and uses approximate HNSW search above that threshold. Approximate search
can miss matches. A 50,000-label graph occupies about 44 MiB on disk.

```sh
make test
make bench-names
make bench
```

On macOS, `make test-extensions` checks app menus, search routing, Spotify
links and Keychain recovery with an isolated test store. It doesn't access
your Spotify credentials. `node --test tests/*.test.js`
exercises the automation scripts with mock applications (Node is only needed
for these script tests).

These engine targets also run on x86-64 Linux with a C++20 toolchain.
`make bench-names` measures index construction and median/p95 name lookups
on 50,000 varied names and 50,000 similar report filenames, both with and
without usage history. It doesn't load a model or build a vector graph.
`.build/lumen test-usage` isolates the usage and concurrent ranking checks.
`make bench` reports median and p95 over 100 iterations and recall@8 against
exhaustive float32 neighbors on 100 clustered synthetic probes. The semantic
timing includes a filename miss, real query inference and graph retrieval
on 50,000 synthetic vectors. It excludes the UI, debounce, scanning, and
document embedding. It is not a Raycast comparison or a measure of relevance
on personal files.

## License

Lumen is licensed under the [MIT License](LICENSE). Third-party libraries
and embedding models retain their own licenses.
