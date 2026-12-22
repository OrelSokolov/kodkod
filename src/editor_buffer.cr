# kodkod — the document model: a rope buffer (large-file editing) plus
# an edit journal (undo/redo) and a syntax-token cache keyed by buffer
# version — for large buffers the recompute runs off the frame on a
# Parallel execution context (Crystal >= 1.21). The widget never
# mutates the rope directly — every edit funnels through `#apply`, so
# the journal and the highlight cache stay coherent with one code path.

require "./rope"
require "./syntax"
require "./fold_map"
require "./display_doc"

module Kodkod
  class EditorBuffer
    property rope : Rope
    property path : String?
    property lang : String?
    property? dirty : Bool = false
    # The file's mtime as the app last saw it (set on open, save, and
    # reload — see KodkodApp). An fs event arriving with an unchanged
    # mtime is the app's own write, not an external change.
    property disk_mtime : Time? = nil

    # Files above this many characters skip whole-file tokenization
    # entirely: even off the frame (see the syntax cache below), a
    # per-keystroke O(file) recompute past half a megabyte is worker
    # churn the pool doesn't need. Incremental highlighting can lift
    # this later.
    HIGHLIGHT_MAX_CHARS = 512_000

    # Buffers below this many characters re-highlight synchronously in
    # the frame (sub-millisecond — and specs, with their tiny buffers,
    # keep the exact old behavior). Above it the recompute moves to
    # the pool and the widget paints stale tokens until the fresh ones
    # land.
    HIGHLIGHT_ASYNC_MIN = 4_000

    # How long after the LAST edit (not each keystroke) the pool
    # recompute waits: while the user is mid-burst on a line, the token
    # set stays FROZEN — no jobs, no mid-burst color swaps. The text
    # being typed is unfinished anyway; other lines keep whatever the
    # last settled recompute produced until typing pauses. (This is the
    # pragmatic core of the Vim/VS Code approach: an edit during a
    # burst does not reprocess the file, it just moves the deadline.)
    HIGHLIGHT_DEBOUNCE = 0.25.seconds

    def initialize(text : String = "", @path : String? = nil,
                   @lang : String? = nil)
      @rope = Rope.new(text)
    end

    def name : String
      (path = @path) ? File.basename(path) : "Untitled"
    end

    def text : String
      @rope.to_s
    end

    # Whether the file on disk no longer matches the app's last known
    # state — an external change to the file behind an open tab (a
    # missing file is not a change: nothing to reload from). The
    # reload prompt keys off this (see KodkodApp#on_doc_fs_event).
    def changed_on_disk? : Bool
      return false unless (path = @path) && (info = File.info?(path))
      info.modification_time != @disk_mtime
    end

    def version : Int32
      @rope.version
    end

    # --- edit journal -----------------------------------------------
    #
    # One journal entry per user-visible edit; undo reapplies the
    # inverse. No coalescing: five typed characters are five undos —
    # simple and predictable, and rope edits make each step cheap.

    record Edit, pos : Int32, inserted : String, deleted : String

    @undo_stack = [] of Edit
    @redo_stack = [] of Edit
    # Instant of the last edit (apply/undo/redo) — the async highlight
    # recompute debounces from THIS, not per keystroke: mid-burst the
    # token set stays frozen (see the syntax cache section below).
    @last_edit_at : Time::Instant? = nil

    def apply(pos : Int32, insert : String = "", delete_count : Int32 = 0) : Nil
      pos = pos.clamp(0, @rope.size)
      delete_count = delete_count.clamp(0, @rope.size - pos)
      return if insert.empty? && delete_count.zero?
      deleted = delete_count > 0 ? @rope.slice(pos, delete_count) : ""
      @rope.delete(pos, delete_count) if delete_count > 0
      @rope.insert(pos, insert) unless insert.empty?
      @undo_stack << Edit.new(pos, insert, deleted)
      @redo_stack.clear
      @dirty = true
      @last_edit_at = Time.instant
    end

    # Returns {edit, cursor_hint} — after an undo the caret belongs at
    # the end of the restored text; after a redo at the end of the
    # re-applied insertion.
    def undo : {Edit, Int32}?
      return nil if @undo_stack.empty?
      e = @undo_stack.pop
      @rope.delete(e.pos, e.inserted.size) unless e.inserted.empty?
      @rope.insert(e.pos, e.deleted) unless e.deleted.empty?
      @redo_stack << e
      @last_edit_at = Time.instant
      {e, e.pos + e.deleted.size}
    end

    def redo : {Edit, Int32}?
      return nil if @redo_stack.empty?
      e = @redo_stack.pop
      @rope.delete(e.pos, e.deleted.size) unless e.deleted.empty?
      @rope.insert(e.pos, e.inserted) unless e.inserted.empty?
      @undo_stack << e
      @last_edit_at = Time.instant
      {e, e.pos + e.inserted.size}
    end

    def undoable? : Bool
      !@undo_stack.empty?
    end

    def redoable? : Bool
      !@redo_stack.empty?
    end

    # --- syntax cache ------------------------------------------------
    #
    # Whole-file tokenization. `token_starts[i]` is the character
    # offset where `tokens[i]` begins — the widget binary-searches it
    # per visible line. nil when highlighting is unavailable (unknown
    # language or buffer over the size cap).
    #
    # Small buffers recompute SYNCHRONOUSLY (sub-millisecond — and specs,
    # with their tiny buffers, keep the exact old behavior). Big buffers
    # recompute OFF the frame on a Parallel execution context — OPEN
    # INCLUDED: the widget paints plain text for a frame or two until
    # the first result lands, instead of blocking the open on a
    # whole-file tokenize. highlight.cr compiles grammar modes lazily
    # into its SHARED registry, so the one-time per-language compile
    # runs on the render thread (Syntax.ensure_compiled, called before
    # any pool job is spawned) — after that, pool-side tokenization
    # never touches shared state. Otherwise as before: the recompute is
    # FROZEN, not per keystroke: the recompute debounces
    # HIGHLIGHT_DEBOUNCE from the LAST edit, and results for
    # superseded versions are dropped, so a typing burst triggers at
    # most one job at its end and the widget's token set never swaps
    # mid-burst. The render path clamps token spans into the current
    # line bounds (CodeEditor#ui), so stale spans miscolor for a frame
    # or two at worst — never crash. At most one job is in flight per
    # buffer; results land in a channel and are applied by the render
    # thread, the only thread that ever touches @hl_* state. The pool
    # is app-wide; the frame loop stays on the default context
    # (parallelism 1), so highlighting can never starve the UI.

    @hl_version : Int32 = -1
    @hl_lang : String? = nil
    @tokens = [] of Syntax::Token
    @token_starts = [] of Int32
    @hl_pending = false # a pool job is computing a fresher token set
    @hl_timer_armed = false # a debounce-deadline timer fiber is set
    @hl_chan = Channel(HlJob).new(1)

    # One completed pool job: spans for `lang` as of buffer `version`.
    private record HlJob, version : Int32, lang : String,
      starts : Array(Int32), tokens : Array(Syntax::Token)

    @@hl_pool : Fiber::ExecutionContext::Parallel? = nil

    # Shared tokenization pool (lazily built — always from the render
    # thread, so the memoization itself never races).
    def self.hl_pool : Fiber::ExecutionContext::Parallel
      (pool = @@hl_pool) ||
        (@@hl_pool = Fiber::ExecutionContext::Parallel.new("kodkod-hl", maximum: 2))
    end

    def token_spans : {Array(Int32), Array(Syntax::Token)}?
      lang = @lang
      return nil if lang.nil? || @rope.size > HIGHLIGHT_MAX_CHARS
      return nil if Syntax[lang].nil? # unknown language: plain render
      drain_hl
      if @hl_version != @rope.version || @hl_lang != lang
        if @rope.size < HIGHLIGHT_ASYNC_MIN
          compute_hl(lang) # small buffer: sub-millisecond, in-frame
        elsif !@hl_pending
          if hl_idle?
            spawn_hl(lang) # idle (open/reload/typing paused): recompute now
          elsif !@hl_timer_armed
            # Frames are input-driven (the loop sleeps when idle), so
            # the debounce deadline would only arrive with the next
            # keystroke/mouse event — the "highlighting catches up on
            # cursor movement" effect. Arm a timer fiber that wakes
            # the loop at the deadline.
            arm_hl_timer
          end
        end
      end
      return nil if @hl_version < 0
      {@token_starts, @tokens}
    end

    # Block until the in-flight job has landed (specs use this; the UI
    # never blocks — it paints stale tokens and drains next frame).
    def wait_hl : Nil
      while @hl_pending
        apply_hl(@hl_chan.receive)
      end
    end

    private def compute_hl(lang : String) : Nil
      tokens = Syntax.highlight(@rope.to_s, lang)
      return if tokens.nil? # registry pre-checked; defensive
      @token_starts = EditorBuffer.build_starts(tokens)
      @tokens = tokens
      @hl_version = @rope.version
      @hl_lang = lang
    end

    private def spawn_hl(lang : String) : Nil
      # Grammar compile on the render thread BEFORE the pool job: the
      # modes live in highlight.cr's SHARED registry and compiling them
      # is a one-time mutation (pool workers of two languages would
      # race it). After this, `compile_mode` early-returns and the
      # job below never touches shared state.
      Syntax.ensure_compiled(lang)
      @hl_pending = true
      version = @rope.version
      rope = @rope # snapshot: nodes immutable, edits only swap @root
      chan = @hl_chan
      pool = EditorBuffer.hl_pool
      pool.spawn do
        tokens = Syntax.highlight(rope.to_s, lang).not_nil!
        chan.send(HlJob.new(version, lang,
          EditorBuffer.build_starts(tokens), tokens))
        # The result is applied on the NEXT frame — wake the loop so
        # that frame happens without user input (no-op in headless
        # specs and vsync-ticking builds). The doorbell contract for
        # fibers working between frames (see egui http.cr).
        Egui::Driver::Base.current.try &.wake
      end
    end

    # One-shot wake at the debounce deadline. Runs on the default
    # context — same thread as the render fiber — so touching the
    # buffer flag here is single-threaded by construction. Fires early
    # when typing continues (each edit moves the deadline later); the
    # woken frame re-arms with the new remaining time.
    private def arm_hl_timer : Nil
      @hl_timer_armed = true
      remaining = HIGHLIGHT_DEBOUNCE - (Time.instant - @last_edit_at.not_nil!)
      remaining = 0.01.seconds if remaining < 0.01.seconds
      spawn do
        sleep remaining
        @hl_timer_armed = false
        Egui::Driver::Base.current.try &.wake
      end
    end

    # Non-blocking: a pending job that hasn't landed yet is simply
    # left for a later frame (select with `else` never waits).
    private def drain_hl : Nil
      select
      when job = @hl_chan.receive
        apply_hl(job)
      else
      end
    end

    # Typing paused long enough: the burst is over, recompute. No
    # edits since open (nil) counts as idle — a fresh reload or a
    # switched-to tab re-highlights immediately.
    private def hl_idle? : Bool
      at = @last_edit_at
      at.nil? || (Time.instant - at) > HIGHLIGHT_DEBOUNCE
    end
    # Apply a pool result — render thread only. STRICT freeze: a
    # result for anything but the CURRENT version (the job raced a new
    # burst) is dropped, not swapped in — mid-burst token swaps were
    # the visible glitches. The next idle token_spans call reschedules.
    private def apply_hl(job : HlJob) : Nil
      @hl_pending = false
      return unless job.lang == @lang && job.version == @rope.version
      @token_starts = job.starts
      @tokens = job.tokens
      @hl_version = job.version
      @hl_lang = job.lang
    end

    # Token start offsets; one past-the-end entry included, so token i
    # spans [starts[i], starts[i+1]).
    def self.build_starts(tokens : Array(Syntax::Token)) : Array(Int32)
      starts = Array(Int32).new(tokens.size + 1, 0)
      acc = 0
      tokens.each_with_index do |t, i|
        starts[i] = acc
        acc += t.text.size
      end
      starts[tokens.size] = acc
      starts
    end

    # --- view modes / display projection ------------------------------
    #
    # The view-mode flags are projection INPUTS, per document like
    # `lang` — the app writes them when settings change, and every
    # consumer (the widget's render, vertical_line, goto_line's
    # reveal) sees one truth through `#display` without reaching into
    # a widget instance or a memory cell.
    property hide_annotations : Bool = false
    property hide_blocks : Bool = false

    # Foldable blocks (FoldMap.scan_blocks), computed once per
    # (version, lang) like the token cache. `reveal_line` unfolds the
    # blocks covering a jump target (search, :123, symbol browser) —
    # reveals live on the buffer (the widget is rebuilt every frame)
    # and reset on any edit: line indexes shift under them.

    @fb_version : Int32 = -1
    @fb_lang : String? = nil
    @fb_blocks = [] of FoldMap::Block
    @revealed = Set(Int32).new # headers of jump-unfolded blocks
    @reveal_gen = 0

    # THE projection: structure cached by (version, mode flags,
    # reveals); materialized rows live inside it (see DisplayDoc).
    @dd_key : {Int32, Bool, Bool, Int32} = {-1, false, false, -1}
    @dd : DisplayDoc = DisplayDoc.identity(0)

    def fold_blocks : Array(FoldMap::Block)
      if @fb_version != @rope.version || @fb_lang != @lang
        @fb_blocks = FoldMap.scan_blocks(@rope, @lang)
        @fb_version = @rope.version
        @fb_lang = @lang
        @revealed.clear
        @reveal_gen += 1
      end
      @fb_blocks
    end

    # Unfold every block whose hidden range contains `line` — the
    # hidden range is (header, stop]: the body AND the `end` line.
    def reveal_line(line : Int32) : Nil
      fold_blocks.each do |b|
        if line > b.header && line <= b.stop && @revealed.add?(b.header)
          @reveal_gen += 1
        end
      end
    end

    def display : DisplayDoc
      # fold_blocks FIRST: the very first call bumps @reveal_gen
      # (cache reset), and a key computed before that would mismatch
      # the freshly built doc — the cache (with its materialized
      # rows) then dropped on the very next access.
      blocks = @revealed.empty? ? fold_blocks :
                 fold_blocks.reject { |b| @revealed.includes?(b.header) }
      key = {@rope.version, @hide_blocks, @hide_annotations, @reveal_gen}
      return @dd if @dd_key == key
      @dd = @hide_blocks ?
        DisplayDoc.new(@rope.line_count, blocks) :
        DisplayDoc.identity(@rope.line_count)
      @dd_key = key
      @dd
    end
  end
end
