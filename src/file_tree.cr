# kodkod — FileTree: a lazy-loading file explorer widget.
#
# TreeView builds its rows from an app-supplied block every frame; a
# directory tree wants the opposite — rows COME from the filesystem,
# read only when a node is first expanded (a repo with 10k files must
# not stat anything until asked). Directory listings are cached per
# path. Refresh is event-driven through the fswatch.cr shard (its
# backends: inotify on Linux, kqueue on macOS/BSD, polling elsewhere)
# — an external touch shows up next frame — with the RECHECK mtime
# poll as the backstop. F5/`refresh` drops the cache wholesale.
#
# Expand state lives in Memory#data keyed by the entry's absolute path
# id — surviving frames like TreeView, no app-held state. Rows carry
# two highlight states: `active` (the app-supplied open file, full
# selection fill) and `last_touched` — the last clicked row that did
# NOT become active (a toggled directory, a file the app declined to
# open), painted as a dimmer fill. Every click records the touch in
# Memory#data; once the touched row graduates to `active`, the touch
# is forgotten. When `active` CHANGES between frames the tree reveals
# it reactively: the ancestor directories are expanded and the row is
# scrolled into view (see `ui`). Icons are
# compile-time-embedded lucide SVGs: folder / folder-open for
# directories, a per-extension map for files, `file` as the fallback.
#
# KEYBOARD: the cursor is APP STATE, not widget focus — egui's focus
# system (one-frame-latched requests, the dead-man's switch, geometric
# arrow navigation, click-outside clears) is a poor home for a list
# cursor, and routing it through focus made the arrows flaky. Instead
# the app holds the cursor path (a reactive, passed back in as
# `cursor:` and reported out through `on_cursor`), and the rows are
# plain click targets — nothing about them is focusable. The tree
# drives the keyboard while it OWNS it: no other widget holds egui
# focus and no modal is up (a click on a row drops focus from
# whatever held it — egui's click-outside rule — so clicking into the
# tree is what hands it the keyboard). Up/Down step one row per press
# through the visible rows in display order, Right expands a
# collapsed folder (or descends into an open one), Left collapses an
# open folder (or climbs to the parent row), Enter acts exactly like
# a click. The widget owns its ScrollArea (stable id under `base`) so
# the cursor row scrolls into view whenever the cursor MOVES (while
# it merely stays, the user's own scrolling is left alone).

require "egui-cr/egui"
require "fswatch"
require "./watch_filter"

module Kodkod
  class FileTree
    record Entry, name : String, dir : Bool

    class Listing
      property mtime : Time?
      property entries : Array(Entry)
      # How many children were cut off by MAX_LISTING (0 = complete).
      property more : Int32
      # When the directory was last re-statted — throttles the
      # recheck (see RECHECK): the walk runs every frame and a stat
      # per expanded directory per frame is the same syscall storm
      # the per-row File.directory? used to cause.
      property checked_at : Time::Instant

      def initialize(@mtime : Time?, @entries : Array(Entry),
                     @more : Int32 = 0)
        @checked_at = Time.instant
      end
    end

    # A directory's listing is cut off after this many entries (the
    # alphabetical head; the sort still puts directories first within
    # what is listed). The pathological case is a workspace opened on
    # a huge directory (~ with tens of thousands of entries): without
    # the cap the first listing stats every child on the UI fiber and
    # every frame afterwards lays out every row — the editor sits in a
    # permanent lag loop. A "… +N more" dim row marks the cut.
    MAX_LISTING = 500

    # path => listing; bounded by the number of directories ever
    # expanded this session. Keyed by the REAL expanded path — the
    # hidden-file filter is applied at render, so toggling it back and
    # forth never re-stats.
    @@listings = {} of String => Listing

    # How long a cached listing is trusted before its directory is
    # re-statted. On platforms WITH filesystem events this is only the
    # BACKSTOP (watch-table limits, event-queue overflow); elsewhere
    # it is the refresh interval proper. Either way the tree renders
    # every frame, so without the throttle each expanded directory
    # would cost one stat per frame.
    RECHECK = 0.5.seconds

    def self.refresh : Nil
      @@listings.clear
    end

    def self.listing(dir : String) : Array(Entry)
      full_listing(dir).entries
    end

    # The cached Listing behind `listing` (the walk also reads #more
    # for the cut-off row).
    def self.full_listing(dir : String) : Listing
      if (cached = @@listings[dir]?)
        if Time.instant - cached.checked_at < RECHECK
          return cached
        end
        cached.checked_at = Time.instant
        mtime = File.info?(dir).try(&.modification_time)
        return cached if cached.mtime == mtime
      end
      mtime = File.info?(dir).try(&.modification_time)
      names = Dir.children(dir).reject { |n| n == ".git" }.sort!
      more = 0
      if names.size > MAX_LISTING
        more = names.size - MAX_LISTING
        names = names.first(MAX_LISTING)
      end
      entries = names.map do |n|
        Entry.new(n, File.directory?(File.join(dir, n)))
      end.sort_by! do |e|
        {e.dir ? 0 : 1, e.name.downcase}
      end
      @@listings[dir] = Listing.new(mtime, entries, more)
    end

    # --- filesystem events -----------------------------------------
    #
    # Directory changes arrive through the fswatch.cr shard: ONE
    # recursive watch on the workspace root; an event drops the
    # affected cached listings and wakes the UI through the repaint
    # doorbell installed by `ui`. The RECHECK mtime poll above stays
    # as the backstop (watch-table limits, event-queue overflow,
    # symlinked directories the shard watches as leaves).
    #
    # The handler runs on the shard's observation fiber; cache drops
    # are safe because the scheduler is cooperative (no yield inside
    # Hash#delete) and the walk only ever holds the entries Array,
    # never the Hash.
    @@fs_watch : FSWatch::Watch? = nil
    @@fs_root : String? = nil
    @@repaint : Proc(Nil)? = nil
    # Coalesces the repaint doorbell: a churning workspace (a browser
    # cache under ~, a build storm) fires events continuously, and one
    # request_repaint per event re-rendered the whole tree per event —
    # the "infinite lag loop". One repaint per window, after the burst
    # settles a little; listing invalidations still land immediately.
    @@repaint_armed = false
    REPAINT_DEBOUNCE = 0.1.seconds

    # The fs-event doorbell, re-anchored by `ui` every frame.
    def self.repaint=(cb : Proc(Nil)) : Nil
      @@repaint = cb
    end

    # (Re)start the root watch when the workspace folder changes. The
    # recursive watch covers directories as they appear, so nothing
    # registers per listing (unlike the old per-directory inotify
    # scheme this replaces). Arming skips hidden and root-.gitignore'd
    # subtrees (WatchFilter): their listings fall back to the RECHECK
    # mtime poll — a 0.5s staleness on vendored noise instead of
    # thousands of kernel watches.
    def self.ensure_watch(root : String) : Nil
      return if @@fs_root == root && @@fs_watch
      @@fs_watch.try(&.stop)
      @@fs_root = root
      @@fs_watch = FSWatch.watch(root, skip: WatchFilter.skip_proc(root)) { |event|
        on_fs_event(event)
      }
    end

    # The kqueue arming (one open descriptor per watched directory)
    # can hit the process's RLIMIT_NOFILE on a tree deeper than the
    # limit — a huge system folder such as /usr/lib/usd. The backend
    # records the failure instead of raising (fswatch's
    # Watch#failure); the app reads it here to route the
    # "too many open files" page.
    def self.watch_failure : String?
      @@fs_watch.try(&.failure)
    end

    def self.watch_fd_exhausted? : Bool
      @@fs_watch.try(&.fd_exhausted?) || false
    end

    private def self.on_fs_event(event : FSWatch::Event) : Nil
      if event.overflow?
        @@listings.clear # events were dropped — reload the world
      else
        # The subject's own listing (directory events) and its
        # parent's (where the tree shows the change).
        @@listings.delete(event.path)
        @@listings.delete(File.dirname(event.path))
      end
      schedule_repaint # wake the loop for a fresh walk (debounced)
    end

    # One repaint per REPAINT_DEBOUNCE window at most: the first event
    # arms a timer fiber, the rest of the burst rides its repaint.
    private def self.schedule_repaint : Nil
      return if @@repaint_armed
      @@repaint_armed = true
      spawn(name: "kodkod-tree-repaint") do
        sleep REPAINT_DEBOUNCE
        @@repaint_armed = false
        @@repaint.try &.call
      end
    end

    # Extension → lucide icon name. Everything missing from the map
    # falls back to the plain `file` icon.
    EXT_ICONS = {
      ".cr" => :file_code, ".rb" => :file_code, ".py" => :file_code,
      ".rs" => :file_code, ".c" => :file_code, ".h" => :file_code,
      ".cc" => :file_code, ".cpp" => :file_code, ".js" => :file_code,
      ".ts" => :file_code, ".go" => :file_code, ".java" => :file_code,
      ".zig" => :file_code, ".sql" => :file_code,
      ".sh" => :file_terminal, ".bash" => :file_terminal,
      ".zsh" => :file_terminal, ".fish" => :file_terminal,
      ".json" => :braces, ".yml" => :braces, ".yaml" => :braces,
      ".toml" => :braces, ".xml" => :braces, ".pem" => :braces,
      ".md" => :file_text, ".txt" => :file_text, ".log" => :file_text,
      ".lock" => :file_text, ".conf" => :file_text, ".ini" => :file_text,
      ".png" => :file_image, ".jpg" => :file_image, ".jpeg" => :file_image,
      ".gif" => :file_image, ".svg" => :file_image, ".webp" => :file_image,
      ".bmp" => :file_image, ".ico" => :file_image,
      ".zip" => :file_archive, ".tar" => :file_archive,
      ".gz" => :file_archive, ".xz" => :file_archive,
      ".a" => :file_archive, ".o" => :file_archive, ".so" => :file_archive,
      ".wasm" => :file_archive,
    }

    ICON_SIZE = 16.0
    CHEVRON_W = 14.0
    INDENT    = 14.0
    # Vertical padding INSIDE a row. Rows stack flush (item_spacing.y
    # is zeroed for the walk, see `ui`), so the breathing room between
    # entries comes from here — the highlight bands stay contiguous.
    ROW_PAD   =        3.0
    FONT_SALT = 0xF017_u64 # Ctrl +/- font zoom override
    FONT_MIN  =        8.0
    FONT_MAX  =       40.0

    def initialize(@id : String)
    end

    def ui(ui : Egui::Ui, root : String, active : String? = nil,
           cursor : String? = nil, show_hidden : Bool = false,
           chevrons : Bool = true, on_cursor : (String ->)? = nil,
           reveal : String? = nil, filter : ((String, Bool) -> Bool)? = nil,
           badge : (String -> String)? = nil,
           &on_activate : String ->) : Nil
      @filter = filter
      @badge = badge
      memory = ui.ctx.memory
      # The fs-event doorbell, re-anchored every frame: fswatch
      # invalidations land BETWEEN frames (the shard's observation
      # fiber), where request_repaint must also wake the backend loop
      # (Egui::Runtime.wake) or the fresh listing would wait for the
      # next unrelated repaint.
      FileTree.repaint = -> { ui.ctx.request_repaint }
      FileTree.ensure_watch(root)
      base = Egui::Id.from("kodkod/file_tree/#{@id}")
      @on_activate = on_activate
      @on_cursor = on_cursor
      @last_touched_id = lt_id = base.child(Egui::Id.from("last_touched").value)
      memory.use_id(lt_id) # survive end-frame pruning
      @last_touched = memory.data.get_string(lt_id)
      if active && @last_touched == active
        @last_touched = ""
        memory.data.set_string(lt_id, "")
      end
      # Reactive reveal: when the app-supplied `active` path CHANGES
      # between frames (a tab switch, a fresh open), the tree follows
      # the editor — expand the ancestor chain below so the walk
      # renders the row this frame, then scroll it into view. Paths
      # outside `root` expand nothing (the highlight matches no row).
      active_id = base.child(Egui::Id.from("last_active").value)
      memory.use_id(active_id) # survive end-frame pruning
      @reveal = false
      if (path = active) && path != memory.data.get_string(active_id)
        @reveal = true
        expand_to(memory, base, root, path)
      end
      memory.data.set_string(active_id, active || "")
      # Folder reveal (quick open's folder pick): one-shot on CHANGE,
      # exactly like `active` — expand the ancestor chain AND the
      # folder itself ("go to the folder" means seeing its children)
      # so the walk renders the row this frame, then scroll to it.
      @reveal_path = reveal
      reveal_id = base.child(Egui::Id.from("last_reveal").value)
      memory.use_id(reveal_id) # survive end-frame pruning
      @folder_reveal = false
      if (path = reveal) && path != memory.data.get_string(reveal_id)
        @folder_reveal = true
        expand_to(memory, base, root, path)
        memory.data.set_bool(base.child(Egui::Id.from(path).value), true) \
          if File.directory?(path)
      end
      memory.data.set_string(reveal_id, reveal || "")
      # The tree scrolls in its OWN area (a stable id under `base`) so
      # the cursor row's rect, recorded during the walk, can be
      # brought into view afterwards (see scroll_rect_into_view).
      # Reset before the walk: this frame's cursor row, if any — and
      # the visible-row list the keyboard navigation walks (see
      # `navigate`).
      @rows.clear
      @cursor_index = nil
      @cursor_rect = nil
      @active_rect = nil
      @reveal_rect = nil
      scroll_id = base.child(Egui::Id.from("scroll").value)
      viewport = Egui::ScrollArea.new(id: scroll_id).show(ui) do |inner|
        # Flush rows: zero the layout's item_spacing.y for the walk so
        # rows stack with NO gap between their highlight bands — the
        # spacing moves into the rows themselves (ROW_PAD in `row`),
        # like a native file explorer list.
        old_is = inner.style.spacing.item_spacing
        inner.style.spacing.item_spacing = Egui::Vec2.new(old_is.x, 0.0)
        begin
          with_zoom(inner, base) do
            # The root's dir-ness is the ONE stat the tree pays per
            # frame (the workspace folder may vanish out from under
            # the app); every row below carries its Entry's flag.
            # The root row follows the filter too: a root outside the
            # filter set renders nothing at all.
            root_dir = File.directory?(root)
            if filter.nil? || filter.not_nil!.call(root, root_dir)
              walk(inner, memory, base, root, root_dir, 0,
                active, cursor, show_hidden, chevrons)
            end
          end
        ensure
          inner.style.spacing.item_spacing = old_is
        end
      end
      # Follow the keyboard cursor ONLY when it MOVES: while it merely
      # STAYS on a row (e.g. after the click that opened the file) the
      # user's own scrolling is left alone — re-clamping every frame
      # would pin the viewport to that row.
      cursor_cell = base.child(Egui::Id.from("last_cursor").value)
      memory.use_id(cursor_cell) # survive end-frame pruning
      if (path = cursor) && !path.empty? &&
         path != memory.data.get_string(cursor_cell) &&
         (rect = @cursor_rect)
        scroll_rect_into_view(ui.ctx, memory, scroll_id, viewport, rect)
      end
      memory.data.set_string(cursor_cell, cursor || "")
      if @reveal && (rect = @active_rect)
        scroll_rect_into_view(ui.ctx, memory, scroll_id, viewport, rect)
      end
      if @folder_reveal && (rect = @reveal_rect)
        scroll_rect_into_view(ui.ctx, memory, scroll_id, viewport, rect)
      end
      navigate(ui.ctx, memory, cursor)
    end

    # The tree's keyboard, driving the APP-OWNED cursor (see `cursor:`
    # / `on_cursor:`). It owns the arrows only while no other widget
    # holds egui focus and no modal is up — a click on a row is what
    # hands it the keyboard (the click drops focus from whatever held
    # it), and clicking into the editor hands it back. Up/Down step
    # one row per PRESS through the visible rows in display order
    # (key repeats may batch several presses into one frame —
    # consume_key_count keeps every step), Right expands a collapsed
    # folder or descends into an open one's first child, Left
    # collapses an open folder or climbs to the parent row, Enter
    # acts exactly like a click. Moves go out through `on_cursor`;
    # the app's reactive carries them back in next frame. Runs after
    # the walk, when @rows and @cursor_index are complete.
    private def navigate(ctx : Egui::Context, memory : Egui::Memory,
                         cursor : String?) : Nil
      return if ctx.memory.focus.id          # another widget's keyboard
      return if ctx.memory.modal_open?       # a dialog owns the input
      return if cursor.nil? || cursor.empty? # never armed
      i = @cursor_index
      return unless i # cursor row not visible
      rows = @rows
      row = rows[i]
      input = ctx.input
      target : String? = nil
      if (steps = input.consume_key_count(Egui::KeyCode::Down)) > 0
        j = {i + steps, rows.size - 1}.min
        target = rows[j].path if j > i
      elsif (steps = input.consume_key_count(Egui::KeyCode::Up)) > 0
        j = {i - steps, 0}.max
        target = rows[j].path if j < i
      elsif input.consume_key(Egui::KeyCode::Right)
        if row.dir && !row.open
          memory.data.set_bool(row.node_id, true)
          ctx.request_repaint
        elsif row.dir && i + 1 < rows.size # open: first child
          target = rows[i + 1].path
        end
      elsif input.consume_key(Egui::KeyCode::Left)
        if row.dir && row.open
          memory.data.set_bool(row.node_id, false)
          ctx.request_repaint
        else # file or collapsed folder: climb to the parent row
          (i - 1).downto(0) do |j|
            next unless rows[j].depth == row.depth - 1
            target = rows[j].path
            break
          end
        end
      elsif input.consume_key(Egui::KeyCode::Enter)
        activate(ctx, memory, row.node_id, row.path, row.dir, row.open)
      end
      if (path = target) && (cb = @on_cursor)
        cb.call(path)
        ctx.request_repaint
      end
    end

    # Keep a row inside the viewport after arrow navigation or a
    # reveal: the walk recorded its rect (screen coords); shifted into
    # content space it must land in [offset.y, offset.y +
    # viewport.height], with one row of context kept above/below.
    # Writing the offset cell directly is picked up by the ScrollArea
    # next frame; the kinetic velocity cell (id.child(3)) is zeroed so
    # a leftover glide cannot fight the correction.
    private def scroll_rect_into_view(ctx : Egui::Context,
                                      memory : Egui::Memory, scroll_id : Egui::Id,
                                      viewport : Egui::Rect,
                                      rect : Egui::Rect) : Nil
      offset = memory.data.get_vec2(scroll_id)
      content = memory.data.get_vec2(scroll_id.child(0))
      max_v = {content.y - viewport.height, 0.0}.max
      margin = rect.height
      top = rect.top - viewport.min.y + offset.y
      bottom = top + rect.height
      target = offset.y
      if top < offset.y + margin
        target = top - margin
      elsif bottom > offset.y + viewport.height - margin
        target = bottom + margin - viewport.height
      end
      target = target.clamp(0.0, max_v)
      return if target == offset.y
      memory.data.set_vec2(scroll_id, Egui::Vec2.new(offset.x, target))
      memory.data.set_f64(scroll_id.child(3), 0.0)
      ctx.request_repaint
    end

    # Ctrl+Minus / Ctrl+Equal zoom the tree's font (whole points only)
    # while the pointer hovers it. The override lives in Memory like
    # the expand state; it rewrites ctx.style.font_size for the walk
    # alone — the surrounding panel keeps its own size.
    private def with_zoom(ui : Egui::Ui, base : Egui::Id, &) : Nil
      ctx = ui.ctx
      id = base.child(FONT_SALT)
      ctx.memory.use_id(id) # survive end-frame pruning
      input = ctx.input
      if (pos = input.pointer_pos) && ui.max_rect.contains?(pos) &&
         input.modifiers.ctrl
        if input.consume_key(Egui::KeyCode::Minus)
          zoom_by(ctx, id, -1)
        elsif input.consume_key(Egui::KeyCode::Equal)
          zoom_by(ctx, id, 1)
        end
      end
      size = ctx.memory.data.get_f64(id, 0.0)
      return yield if size <= 0.0
      old = ctx.style.font_size
      ctx.style.font_size = size
      begin
        yield
      ensure
        ctx.style.font_size = old
      end
    end

    # One whole-point step from the current size (the panel's font
    # before the first override), clamped to FONT_MIN..FONT_MAX.
    private def zoom_by(ctx : Egui::Context, id : Egui::Id,
                        delta : Int32) : Nil
      cur = ctx.memory.data.get_f64(id, 0.0)
      base = cur > 0.0 ? cur : ctx.style.font_size
      ctx.memory.data.set_f64(id, (base + delta).round.clamp(FONT_MIN,
        FONT_MAX))
      ctx.request_repaint
    end

    # Open the root→path directory chain so the upcoming walk renders
    # the active file's row this frame. Paths outside `root` expand
    # nothing — the highlight simply matches no row.
    private def expand_to(memory : Egui::Memory, base : Egui::Id,
                          root : String, path : String) : Nil
      prefix = root.ends_with?('/') ? root : root + '/'
      return unless path.starts_with?(prefix)
      dir = File.dirname(path)
      while dir != "/" && dir != root
        memory.data.set_bool(base.child(Egui::Id.from(dir).value), true)
        dir = File.dirname(dir)
      end
      memory.data.set_bool(base.child(Egui::Id.from(root).value), true)
    end

    # Depth-first walk of the expanded directories; every visible row
    # is laid out in order. `dir` comes from the PARENT's cached
    # listing (the Entry flag) — never a per-row stat: this walk runs
    # every frame, and File.directory? here used to cost one syscall
    # per visible row. Directories render their listing only when
    # open (lazy Dir.children through the listing cache).
    private def walk(ui : Egui::Ui, memory : Egui::Memory, base : Egui::Id,
                     path : String, dir : Bool, depth : Int32, active : String?,
                     cursor : String?, show_hidden : Bool,
                     chevrons : Bool) : Nil
      node_id = base.child(Egui::Id.from(path).value)
      open = memory.data.get_bool(node_id, depth.zero?)

      row(ui, memory, node_id, path, depth, dir, open,
        active == path, path == @last_touched, path == cursor, chevrons)

      if dir && open
        listing = FileTree.full_listing(path)
        listing.entries.each do |e|
          next if !show_hidden && e.name.starts_with?('.')
          child = File.join(path, e.name)
          # The filter drops rows wholesale: files failing it and
          # directories failing it (no matching descendant, by the
          # caller's convention) never render — the tree shows only
          # the filtered subtree.
          if (f = @filter) && !f.call(child, e.dir)
            next
          end
          walk(ui, memory, base, child, e.dir, depth + 1, active, cursor,
            show_hidden, chevrons)
        end
        more_row(ui, depth + 1, listing.more) if listing.more > 0
      end
    end

    # The cut-off marker under a MAX_LISTING'd directory: a plain dim
    # row (not a click target, not keyboard-navigable) noting how many
    # siblings were not listed.
    private def more_row(ui : Egui::Ui, depth : Int32, more : Int32) : Nil
      style = ui.style
      indent = depth * INDENT
      rect = ui.allocate_at_least(
        Egui::Vec2.new(ui.max_rect.width - indent, line_height(style)))
      v = style.visuals
      ui.painter.text(Egui::Pos2.new(rect.left + indent, rect.center.y),
        "… +#{more} more", style.font_size,
        v.fade_color(v.text_color, 0.55), family: style.font_family)
    end

    # One row's height (see `row`).
    private def line_height(style : Egui::Style) : Float64
      {style.font_size * Egui::Fonts::LINE_H_FACTOR,
       style.spacing.interact_size.y}.max + 2.0 * ROW_PAD
    end

    # One row: [chevron|blank][icon] name. Click on a directory toggles
    # it; click on a file (or its row) activates it. Every click also
    # marks the row last_touched — the dim highlight sticks when the
    # row never becomes active (directories, unopenable files) and is
    # dropped by `ui` the moment it does. `chevrons: false`
    # drops the toggle arrows — the folder/folder-open icons carry the
    # open state, and the icon column starts right at the indent.
    #
    # Rows are plain click targets — deliberately NOT focusable: the
    # keyboard cursor is app state (`cursor:`/`on_cursor:`, see
    # `navigate`), and a click both moves it and activates the row.
    private def row(ui : Egui::Ui, memory : Egui::Memory,
                    node_id : Egui::Id, path : String, depth : Int32,
                    dir : Bool, open : Bool, active : Bool,
                    last_touched : Bool, is_cursor : Bool,
                    chevrons : Bool) : Nil
      style = ui.style
      v = style.visuals
      line_h = line_height(style)
      indent = depth * INDENT
      rect = ui.allocate_at_least(
        Egui::Vec2.new(ui.max_rect.width - indent, line_h))
      # The row spans from its indent to the region's right edge —
      # NOT `rect.width - indent`: the allocation was already shrunk
      # by the indent (and clamped by max_rect.right), so re-using it
      # would end the highlight `indent` px short of the edge, before
      # long names on deeply nested rows.
      row_rect = Egui::Rect.from_min_size(
        Egui::Pos2.new(rect.left + indent, rect.top),
        Egui::Vec2.new(
          {ui.max_rect.right - (rect.left + indent), 0.0}.max, line_h))
      response = ui.interact(row_rect, node_id, Egui::Sense.click)
      @rows << Row.new(node_id, path, dir, open, depth)
      if is_cursor
        @cursor_rect = row_rect
        @cursor_index = @rows.size - 1
      end
      @active_rect = row_rect if active
      @reveal_rect = row_rect if @reveal_path == path

      if response.clicked?
        # A click moves the keyboard cursor onto the row (through the
        # app's reactive) and activates it — toggle or open, exactly
        # like Enter on the cursor row.
        @on_cursor.try &.call(path)
        activate(ui.ctx, memory, node_id, path, dir, open)
      end

      if active
        ui.painter.rect(row_rect, 3.0, v.selection_fill)
      elsif last_touched || is_cursor
        ui.painter.rect(row_rect, 3.0, v.fade_color(v.selection_fill, 0.6))
      elsif response.hovered?
        ui.painter.rect(row_rect, 3.0, v.fade_color(v.selection_fill, 0.4))
      end

      fg = v.text_color
      x = row_rect.left

      # Toggle arrow for directories (blank slot for files) — skipped
      # entirely when chevrons are off.
      if chevrons
        if dir
          arrow = open ? "▾" : "▸"
          ui.painter.text(Egui::Pos2.new(x + 2.0, row_rect.center.y),
            arrow, style.font_size, v.fade_color(fg, 0.6),
            family: style.font_family)
        end
        x += CHEVRON_W
      end

      # Folder/file icon.
      icon : Egui::Svg = if dir
        if open
          Egui::Icon.from_file(:lucide, :folder_open, tint: fg)
        else
          Egui::Icon.from_file(:lucide, :folder, tint: fg)
        end
      else
        file_icon(File.extname(path).downcase, fg)
      end
      icon_rect = Egui::Rect.from_min_size(
        Egui::Pos2.new(x, row_rect.center.y - ICON_SIZE / 2.0),
        Egui::Vec2.new(ICON_SIZE, ICON_SIZE))
      icon.paint(ui, icon_rect)
      x += ICON_SIZE + 4.0

      ui.painter.text(Egui::Pos2.new(x, row_rect.center.y),
        File.basename(path), style.font_size, fg, family: style.font_family)

      # The optional badge (filter's companion: e.g. a review-comment
      # count next to a file row): dim, right-aligned at the row's edge.
      if !dir && (b = @badge) && !(text = b.call(path)).empty?
        fonts = ui.ctx.fonts_for(style.font_family)
        w = fonts.measure(text, style.font_size).x
        ui.painter.text(Egui::Pos2.new(row_rect.right - w - 4.0,
          row_rect.center.y), text, style.font_size,
          v.fade_color(fg, 0.5), family: style.font_family)
      end
    end

    # The click/Enter action in one place: touch the row (the dim
    # highlight), toggle a directory open/closed, or hand a file to
    # the app's on_activate block.
    private def activate(ctx : Egui::Context, memory : Egui::Memory,
                         node_id : Egui::Id, path : String,
                         dir : Bool, open : Bool) : Nil
      touch(memory, path)
      if dir
        memory.data.set_bool(node_id, !open)
      elsif (cb = @on_activate)
        cb.call(path)
      end
      ctx.request_repaint
    end

    # Record the click in Memory#data (and this frame's ivar) so the
    # dim highlight survives until the row becomes active or another
    # row is touched.
    private def touch(memory : Egui::Memory, path : String) : Nil
      if (id = @last_touched_id)
        memory.data.set_string(id, path)
      end
      @last_touched = path
    end

    private def file_icon(ext : String, fg : Egui::Color32) : Egui::Svg
      case EXT_ICONS[ext]?
      when :file_code     then Egui::Icon.from_file(:lucide, :file_code, tint: fg)
      when :file_terminal then Egui::Icon.from_file(:lucide, :file_terminal, tint: fg)
      when :braces        then Egui::Icon.from_file(:lucide, :braces, tint: fg)
      when :file_text     then Egui::Icon.from_file(:lucide, :file_text, tint: fg)
      when :file_image    then Egui::Icon.from_file(:lucide, :file_image, tint: fg)
      when :file_archive  then Egui::Icon.from_file(:lucide, :file_archive, tint: fg)
      else                     Egui::Icon.from_file(:lucide, :file, tint: fg)
      end
    end

    @on_activate : (String ->)?
    @on_cursor : (String ->)?
    # This frame's optional row filter (path, is_dir -> visible?) and
    # per-file badge text — set by `ui`, read by `walk`/`row`.
    @filter : ((String, Bool) -> Bool)? = nil
    @badge : (String -> String)? = nil
    @last_touched_id : Egui::Id?
    @last_touched : String = ""
    # This frame's active-row rect, for the reveal scroll; @reveal says
    # `active` changed since the previous frame.
    @active_rect : Egui::Rect?
    @reveal = false
    # Folder reveal (the `reveal:` param): the revealed row's rect plus
    # whether the reveal path CHANGED since the previous frame — the
    # scroll fires on the change only, like the cursor's.
    @reveal_path : String? = nil
    @reveal_rect : Egui::Rect?
    @folder_reveal = false
    # The visible rows of THIS frame's walk, in display order, plus
    # this frame's cursor row (index + rect) — what `navigate` walks
    # and `ui` scrolls into view on cursor moves.
    record Row, node_id : Egui::Id, path : String, dir : Bool, open : Bool,
      depth : Int32
    @rows = [] of Row
    @cursor_index : Int32?
    @cursor_rect : Egui::Rect?
  end
end

class Egui::Ui
  # kodkod's file explorer. `root` is an absolute directory path; the
  # block receives the absolute path of every file row the user
  # clicks (or Enters — see below). Directories toggle expand/collapse
  # on click. `active:` is the open file's path (full selection fill);
  # every clicked row that does not become active (a toggled
  # directory, a file the app declined to open) keeps a dimmer
  # last_touched highlight instead. When `active:` changes from the
  # previous frame the tree REVEALS the file: its ancestor directories
  # are expanded and the row is scrolled into view — pass it as a
  # function of your tab bar and the explorer follows the editor with
  # no extra wiring. `reveal:` is a folder path to jump to (quick
  # open's folder pick): when it changes the tree expands the
  # chain down to the folder, opens it and scrolls it into view —
  # pass it once and clear it after the call to re-fire on every
  # pick. `chevrons:` (default true) draws the ▸/▾ toggle
  # arrows; false leaves the open/closed state to the
  # folder icons alone. `filter:` ((path, is_dir) -> Bool)
  # restricts the rows: an entry renders only when the block
  # accepts it — for a directory that means "may contain matching
  # descendants" (the review sidebar passes the commented-file set
  # plus its ancestor dirs from a DB query). `badge:`
  # (file path -> String) paints a dim right-aligned count on
  # matching file rows.
  #
  # The widget brings its own scroll area. The KEYBOARD CURSOR is app
  # state: pass it back in as `cursor:` (a row path, "" = never
  # armed) and receive its moves through `on_cursor:` — a reactive in
  # the app is the natural home (clicks move it too). While no other
  # widget holds keyboard focus and no modal is up, the tree drives
  # the arrows: Up/Down walk the visible rows in display order (one
  # row per press), Right expands a folder (or steps into an open
  # one's first child), Left collapses a folder (or climbs to the
  # parent row), Enter toggles a folder or opens a file. A cursor
  # MOVE scrolls its row into view automatically; a cursor merely
  # STAYING put never fights the user's own scrolling.
  def file_tree(id : String, root : String, active : String? = nil,
                cursor : String? = nil, show_hidden : Bool = false,
                chevrons : Bool = true, on_cursor : (String ->)? = nil,
                reveal : String? = nil, filter : ((String, Bool) -> Bool)? = nil,
                badge : (String -> String)? = nil,
                &on_activate : String ->) : Nil
    Kodkod::FileTree.new(id).ui(self, root, active, cursor, show_hidden,
      chevrons, on_cursor, reveal, filter, badge, &on_activate)
  end
end
