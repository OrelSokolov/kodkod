# kodkod

<p align="center"><img src="assets/kodkod.png" alt="kodkod logo" width="168"></p>

A code editor (VSCode/Zed-like) built on
[egui-cr](../egui.cr): a rope buffer for huge files, syntax
highlighting via the [highlight.cr](../myshards/highlight.cr) shard
(a 1:1 port of the highlight.js 11 engine, 38 common languages), a
lazy-loading file tree, an image viewer tab (PNG/SVG), and a basic
VIM modal layer.

![kodkod screenshot](assets/screenshot.png)

## Build & run

with [carat package manager](https://github.com/OrelSokolov/carat.cr)


```
carat install OrelSokolov/kodkod
```

or without carat:


```sh
shards install          # once (egui-cr comes in as a path dependency)
rake build:dev          # → bin/kodkod (fast iteration)
./bin/kodkod            # or: ./bin/kodkod file.cr --dir .
rake spec               # headless spec suite, no GPU needed
```

A dev build runs 10-100× slower than release (no `--release`). For
everyday use:

```sh
rake build:release      # shipped binary
OPT=-O3 rake build:dev  # middle ground: optimized, no full release
```

The native egui-cr static library is built automatically on first
build (or set `EGUI_DIR` if egui.cr lives elsewhere).

## Packaging (crosspack)

Releases are built and packed by the
[crosspack](https://rubygems.org/gems/crosspack) gem (see `Gemfile`
and `crosspack.yml`; the matrix covers Linux, Windows and macOS —
native builds on each host):

```sh
bundle install                      # once
bundle exec crosspack deps ubuntu-25.10   # verify host build deps
bundle exec crosspack build ubuntu-25.10  # rake icons + release build
bundle exec crosspack pack ubuntu-25.10   # → crosspacks/ubuntu/25.10/amd64/kodkod_0.1.0_amd64.deb
sudo apt install ./crosspacks/ubuntu/25.10/amd64/kodkod_0.1.0_amd64.deb
```

The deb installs `/usr/local/bin/kodkod`, a `.desktop` entry and the
icon (`build/appicon.png`, regenerated from `assets/kodkod.svg` by
`rake icons`).

CI (`.github/workflows/build.yml`) runs the same pipeline on all three
desktops: pushing a `v*` tag publishes a GitHub release with the
Ubuntu deb, the Windows MSI (WiX), the macOS DMG and portable
archives; other builds upload the same files as workflow artifacts.

## Keyboard

| Keys | Action |
| --- | --- |
| Ctrl+N / Ctrl+O / Ctrl+Shift+O | new tab / open file / open folder |
| Ctrl+P | go to file (fuzzy search over the workspace) |
| Ctrl+S / Ctrl+Shift+S | save / save as |
| Ctrl+W / Ctrl+Q | close tab / quit |
| Ctrl+Tab / Ctrl+Shift+Tab | next / previous tab |
| Ctrl+F | find (Enter/Shift+Enter = next/prev) |
| Ctrl+click | go to definition (project index; Ctrl underlines resolvable words — code tokens only, not comments/strings) |
| Ctrl+Comma | settings (font size, theme, hidden files…) |
| F5 | refresh explorer |
| Ctrl+Alt+V | toggle VIM mode |
| Ctrl+Space | voice input: start/stop recording (the transcript is inserted at the cursor when ready; see Settings → Voice Messages) |

## VIM mode

Modes: normal / insert / visual / command. Supported: motions
(`h j k l 0 ^ $ w b e gg G {n}G`), operators (`x r dd D yy cc C`),
change/delete (`cw dw …` counts included), put (`p P`), visual —
charwise `v` (inclusive) and linewise `V`, motions extend the
selection, `d y c` operate, `o` swaps the ends — undo/redo (`u
Ctrl+R`), registers (`"ayl`
etc.), `:` command line (`:w :q :wq :q! :{n}`), one unnamed +
lettered registers.

## Architecture

```
src/
  kodkod.cr          entry point
  app.cr             shell: tabs, explorer, menus, search, status bar
  code_editor.cr     the editor widget (gutter, scrollbars, virtual rows)
  editor_buffer.cr   buffer + caret/selection state, re-highlights on edit
  vim_mode.cr        modal input layer over the widget's caret cells
  file_tree.cr       lazy-loading directory tree
  quick_open.cr      Sublime-style Ctrl+P fuzzy file finder
                      (fuzzy.cr is the scorer)
  event_bus.cr       tiny pub/sub: fs events → index queue → UI
  gitignore.cr       .gitignore parser/matcher for the index walk
  symbol_extractor.cr regex-level definitions (def/class/macro…)
  symbol_index.cr    in-memory name → definitions database
  index_queue.cr     per-folder indexing jobs, gitignore-aware walk
  def_popup.cr       the ambiguous go-to-definition chooser popup
  symbol_browser.cr  the Indexing page's filterable definitions table
                      (virtualized; query matches name OR file)
  file_viewer.cr     the image tab: PNG (stb_image) / SVG (NanoSVG),
                     wheel zoom, drag pan, double-click refits
  rope.cr            the text buffer (piece-free rope; huge files)
  review/            code review comments (ActiveRecord + SQLite):
                      FNV-hash anchors per file, line-range regions,
                      re-anchoring when the file changes, floating
                      overlay widgets over the editor, per-comment and
                      per-file LLM prompts (see “Code review”)
  voice/             voice input (GigaAM via gigastt-ffi, dlopen):
                      mic capture → WAV → SQLite queue per project →
                      transcript inserted at the caret; the Voice page
                      downloads the model and replays/retries rows
  syntax/
    syntax.cr        facade: flat (scope, text) tokens over highlight.cr
    palette.cr       scope → color
    grammars/        crystal (highlight.js has none); the other 38
                     languages come from the shard
db/                  review-DB migrations (Rails naming convention;
                     applied automatically at app start) + schema.yml —
                     the active_record.cr model-codegen input
scripts/migrate.cr  dev entry: migrate the review DB + refresh
                     db/schema.yml
spec/                345 examples, headless (no GPU)
```

Voice input notes: `rake build:dev` also builds `ext/libkodkod_rec.so`
(mic capture) and copies `libgigastt_ffi.so` from a `../gigastt`
checkout (`GIGASTT_DIR` overrides). Both load at runtime via dlopen —
builds without them stay valid, and the Voice page just reports voice
input unavailable. The GigaAM model bundle (~310 MB) downloads from
the page itself. While a recording or a transcription is in flight, a
compact strip appears between the editor and the status bar: a
blinking red dot + timer with the stop button while recording, a
spinner while transcribing, and a record button to start the next
take.

Syntax highlighting is delegated to the highlight.cr shard (a path
dependency, `../myshards/highlight.cr`): 38 common languages out of
the box, plus kodkod's own Crystal grammar registered into the
shard's HLJS instance at require time. Highlighting re-runs per edit
and is disabled beyond 512 KB (`HIGHLIGHT_MAX_CHARS` in
`editor_buffer.cr`).

## Code review

Review comments for code written by AI agents — one author, one
comment per region. The storage is ActiveRecord (the
[active_record.cr](https://github.com/OrelSokolov/active_record.cr)
shard, a path dependency on `~/active_record.cr`) over SQLite:
`review_comments` rows keyed by the file's absolute path, an FNV-1a-64
hash of the file's content and a 0-based inclusive line range; the DB
lives under the user data dir (`KODKOD_REVIEW_DATA` overrides; a
`DATABASE_URL` switches to PostgreSQL). Migrations apply
automatically at startup; `rake db:migrate` (or
`crystal run scripts/migrate.cr`) refreshes `db/schema.yml` — the
compile-time input for the model attribute codegen.

- **Anchoring**: a comment stores the file's FNV hash and the text of
  its region (`anchor_text`). When the content changes (agent rewrite,
  reload, your own edits — re-checked ~0.25 s after the last edit),
  the anchor text is searched in the new content: found once → the
  comment moves to the new lines; gone or duplicated → it is marked
  *outdated* (dimmed, badge, kept at clamped lines) until the region
  comes back.
- **Widgets**: comments float over the code at the right edge and ride
  the scroll; the region is highlighted with a translucent band. The
  widget is a rounded semi-transparent black rectangle; expanded, it
  is tall enough to cover all of its region's lines (a longer remark
  grows past the region), collapsed it shrinks to one line; it
  collapses by sliding right (click the « handle), expands on click. Double-click
  the body to edit (textarea), ✓ at the bottom confirms, 🗑 / ✕ deletes
  through a confirmation modal. One comment per region — overlapping
  regions are rejected.
- **Adding**: right-click in the editor → *Comment Selection* (the
  selected lines, or the caret's line without a selection).
- **The Review menu**: *Show Review…* opens the review page
  (`root/review`) — master-detail: the LEFT SIDEBAR shows the project
  tree filtered to the files that carry comments (the file set comes
  from an ActiveRecord query over the review DB), each row with a
  right-aligned comment count; clicking a sidebar row SELECTS the
  file (staying on the page — the name is shown only there), and the
  content area renders that file's `review_card`s only (an `L12–18`
  badge, an "outdated" chip, a dark syntax-highlighted code panel
  with line numbers read from disk, the remark under it). Click a
  card to open the file at the comment; *Copy All* puts every comment
  of the project into the clipboard as one per-file-sections prompt.
- **LLM prompts**: 📋 on a widget copies that comment as a prompt
  (file, lines, the region's code, the remark); right-click → *Copy
  Review Report* copies all comments of the file as one per-file
  report prompt.
- **Roadmap**: voice input for comments (the 🎤 button is a stub for
  it — same GigaAM pipeline as the voice messages).

The `pg` shard that active_record.cr pulls in needs libpq at link
time: on macOS the Rakefile passes
`-L/opt/homebrew/lib/postgresql@18` (homebrew keeps libpq in a
versioned dir); on Linux install `libpq-dev`. Use `rake spec` (it
passes the -L flags); a plain `crystal spec` needs them manually.
