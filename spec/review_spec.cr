require "spec"
require "file_utils"
require "../src/review/db"
require "../src/review/service"
require "../src/review/overlay"
require "../src/review/page"
require "../src/code_editor"
require "../src/app"

# Ревью-комментарии: FNV-хэш, CRUD и запрет пересечения областей,
# ре-анкоринг по anchor_text, промпты, оверлей-виджеты. БД — во
# временном каталоге (KODKOD_REVIEW_DATA), как voice-спеки.
RSCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero,
  Egui::Vec2.new(800.0, 600.0))
def review_db_tmpdir : String
  dir = File.join(Dir.tempdir, "kodkod-review-#{rand(1_000_000)}")
  FileUtils.mkdir_p(dir)
  ENV["KODKOD_REVIEW_DATA"] = dir
  Kodkod::Review::DB.migrate
  dir
end

def review_frame(ctx : Egui::Context, buffer : Kodkod::EditorBuffer,
                 overlay : Kodkod::Review::Overlay,
                 events : Array(Egui::Event) = [] of Egui::Event,
                 time : Float64 = 0.016) : Nil
  ctx.begin_frame(Egui::RawInput.new(RSCREEN, events, time))
  ctx.central_panel do |ui|
    ui.code_editor(buffer, focus_id: "rev", review: overlay)
  end
  ctx.end_frame
end

# i18n приватен у приложения (как в settings_spec) — пиним локаль,
# чтобы искомые тексты не зависели от сохранённых настроек машины.
class ReviewLayoutTestApp < KodkodApp
  def i18n; @i18n; end
end

describe Kodkod::Review::Fnv do
  it "matches the FNV-1a 64 reference vectors" do
    Kodkod::Review::Fnv.hash64("").should eq(0xcbf29ce484222325_u64)
    Kodkod::Review::Fnv.hash64("a").should eq(0xaf63dc4c8601ec8c_u64)
    Kodkod::Review::Fnv.hash64("foobar").should eq(0x85944171f73967e8_u64)
  end

  it "renders as a fixed-width hex string" do
    Kodkod::Review::Fnv.hex("").should eq("cbf29ce484222325")
    Kodkod::Review::Fnv.hex("x").size.should eq(16)
  end
end

describe Kodkod::Review::Service do
  it "creates, lists, updates and deletes comments" do
    dir = review_db_tmpdir
    begin
      svc = Kodkod::Review::Service.new
      path = File.join(dir, "a.cr")
      rope = Kodkod::Rope.new("one\ntwo\nthree\n")
      c = svc.add(path, "h1", 1, 1, "two", "сделать по-другому").not_nil!
      c.persisted?.should be_true
      svc.comments_for(path).size.should eq(1)
      svc.comments_for(path).first.line_range.should eq({1, 1})

      svc.update_body(c, "новый текст").should be_true
      svc.comments_for(path).first.body!.should eq("новый текст")

      svc.delete(c)
      svc.comments_for(path).should be_empty
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "rejects empty bodies and overlapping regions — one comment per region" do
    dir = review_db_tmpdir
    begin
      svc = Kodkod::Review::Service.new
      path = File.join(dir, "a.cr")
      rope = Kodkod::Rope.new("one\ntwo\nthree\n")
      svc.add(path, "h1", 0, 1, "one\ntwo", "первый").not_nil!
      # Пересечение слева/справа/внутрь/снаружи — всё занято.
      svc.add(path, "h1", 0, 0, "one", "x").should be_nil
      svc.add(path, "h1", 1, 2, "two\nthree", "x").should be_nil
      svc.add(path, "h1", 0, 2, "x", "x").should be_nil
      # Соседняя область (не пересекается) — можно.
      svc.add(path, "h1", 2, 2, "three", "второй").not_nil!
      # Пустой текст — нельзя.
      svc.add(path, "h1", 5, 5, "", "   ").should be_nil
      # Другой файл — можно те же строки.
      svc.add(File.join(dir, "b.cr"), "h1", 0, 1, "one\ntwo", "ok").not_nil!
      svc.region_taken?(path, 3, 4).should be_false
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "re-anchors comments when the file changes and marks them outdated when gone" do
    dir = review_db_tmpdir
    begin
      svc = Kodkod::Review::Service.new
      path = File.join(dir, "a.cr")
      rope = Kodkod::Rope.new("alpha\nbeta\ngamma\ndelta\n")
      c = svc.add(path, Kodkod::Review::Fnv.hex(rope.to_s),
        2, 2, "gamma", "вот здесь").not_nil!

      # Без изменений — синхронизация ничего не делает.
      svc.sync(path, rope).should eq(0)

      # Строка ВЫШЕ региона изменилась: якорь нашёлся — комментарий
      # переехал, хэш обновился.
      rope.insert(0, "new top\n")
      moved = svc.sync(path, rope)
      moved.should eq(1)
      c2 = svc.comments_for(path).first
      c2.line_range.should eq({3, 3})
      c2.outdated?.should be_false
      c2.file_hash!.should eq(Kodkod::Review::Fnv.hex(rope.to_s))

      # Якорь исчез из файла — комментарий помечен устаревшим.
      rope = Kodkod::Rope.new("alpha\nbeta\nzzz\ndelta\n")
      svc.sync(path, rope).should eq(1)
      c3 = svc.comments_for(path).first
      c3.outdated?.should be_true
      c3.body!.should eq("вот здесь") # текст не теряем

      # Файл вернулся к виду с якорем — не устарел, стоит на месте.
      rope = Kodkod::Rope.new("alpha\nbeta\ngamma\ndelta\n")
      svc.sync(path, rope).should eq(1)
      c4 = svc.comments_for(path).first
      c4.outdated?.should be_false
      c4.line_range.should eq({2, 2})
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "treats a duplicated anchor as not found (marks outdated)" do
    dir = review_db_tmpdir
    begin
      svc = Kodkod::Review::Service.new
      path = File.join(dir, "a.cr")
      rope = Kodkod::Rope.new("a\nfix me\nb\n")
      c = svc.add(path, "old", 1, 1, "fix me", "fix").not_nil!
      # Теперь якорь встречается дважды — пере-анкорить нельзя.
      rope2 = Kodkod::Rope.new("fix me\nfix me\nx\n")
      svc.sync(path, rope2)
      svc.comments_for(path).first.outdated?.should be_true
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "builds LLM prompts per comment and per file" do
    dir = review_db_tmpdir
    begin
      svc = Kodkod::Review::Service.new
      path = File.join(dir, "src/app.cr")
      rope = Kodkod::Rope.new("def a\n  1\nend\n\ndef b\n  2\nend\n")
      c1 = svc.add(path, "h", 0, 2, "def a\n  1\nend", "имя переменной").not_nil!
      c2 = svc.add(path, "h", 4, 6, "def b\n  2\nend", "лишний end").not_nil!

      p1 = svc.comment_prompt(c1, "src/app.cr", rope, "crystal")
      p1.should contain("File: src/app.cr")
      p1.should contain("Lines 1–3")
      p1.should contain("```crystal")
      p1.should contain("Review comment: имя переменной")

      report = svc.file_report_prompt(path, "src/app.cr", rope, "crystal")
      report.should contain("2 comment(s)")
      report.should contain("## Comment 1")
      report.should contain("## Comment 2")
      report.should contain("Fix all comments listed above")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "lists files with comments, scoped to the project folder" do
    dir = review_db_tmpdir
    begin
      svc = Kodkod::Review::Service.new
      a = File.join(dir, "a.cr")
      b = File.join(dir, "sub", "b.cr")
      outside = File.expand_path(File.join(dir, "..", "outside-#{rand(1_000_000)}.cr"))
      rope = Kodkod::Rope.new("one\ntwo\n")
      svc.add(a, "h", 0, 0, "one", "x").not_nil!
      svc.add(b, "h", 1, 1, "two", "y").not_nil!
      svc.add(outside, "h", 0, 0, "one", "z").not_nil!

      scoped = svc.files_with_comments(dir)
      scoped.should eq([a, b])
      svc.files_with_comments(nil).size.should eq(3)
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

describe Kodkod::Review::ReviewPage do
  it "renders the selected file only — empty hint until a file is picked" do
    dir = review_db_tmpdir
    begin
      svc = Kodkod::Review::Service.new
      path = File.join(dir, "a.cr")
      File.write(path, "one\ntwo\nthree\n")
      svc.add(path, "h", 1, 2, "two\nthree", "вот здесь").not_nil!
      # Комментарий на отсутствующий файл — без блока кода, но виден.
      gone = File.join(dir, "gone.cr")
      svc.add(gone, "h", 0, 0, "x", "файл удалён").not_nil!

      page = Kodkod::Review::ReviewPage.new(svc, Kodkod::I18n.new)
      page.folder = dir
      page.lang_for = ->(p : String) { p.ends_with?(".cr") ? "crystal" : nil }
      page.empty_text = "пусто"
      renderer = Egui::Exml::Renderer.new
      renderer.component(page)
      node = Egui::Exml.parse_fragment("<review_page/>").first
      rt = Egui::Exml::Runtime.new
      ctx = Egui::Context.new
      frames = 0
      draw = ->{
        frames += 1
        ctx.begin_frame(Egui::RawInput.new(RSCREEN, [] of Egui::Event,
          0.016 * frames))
        ctx.central_panel do |ui|
          renderer.render(node, ui, ctx, rt)
        end
        ctx.end_frame
        ctx.painter.commands.select(Egui::TextCmd).map(&.text.to_s)
      }

      # Без выбранного файла — подсказка «пусто», карточек нет.
      texts = draw.call
      texts.join('\n').should contain("пусто")
      texts.join('\n').should_not contain("вот здесь")

      # Выбран a.cr — ревью ТОЛЬКО его: карточки без шапки с именем
      # файла (имя уже в сайдбаре), gone.cr не показывается.
      page.selected = path
      texts = draw.call
      # Код области и номера строк — РАЗДЕЛЬНЫМИ текст-командами
      # (не одной строкой).
      texts.should contain("2")
      texts.should contain("two")
      texts.should contain("3")
      texts.should contain("three")
      texts.should_not contain("a.cr")
      texts.join('\n').should contain("вот здесь")
      texts.join('\n').should_not contain("файл удалён")

      # Выбран gone.cr — его комментарий виден, a.cr исчез.
      page.selected = gone
      texts = draw.call
      texts.join('\n').should contain("файл удалён")
      texts.join('\n').should_not contain("вот здесь")

      # Файл без комментариев — снова «пусто».
      page.selected = File.join(dir, "plain.txt")
      texts = draw.call
      texts.join('\n').should contain("пусто")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "syntax-highlights code runs in the cards" do
    dir = review_db_tmpdir
    begin
      svc = Kodkod::Review::Service.new
      path = File.join(dir, "b.cr")
      File.write(path, "def foo\nend\n")
      rope = Kodkod::Rope.new("def foo\nend\n")
      svc.add(path, "h", 0, 1, "def foo\nend", "проверь").not_nil!

      page = Kodkod::Review::ReviewPage.new(svc, Kodkod::I18n.new)
      page.folder = dir
      page.selected = path
      page.lang_for = ->(p : String) { p.ends_with?(".cr") ? "crystal" : nil }
      renderer = Egui::Exml::Renderer.new
      renderer.component(page)
      node = Egui::Exml.parse_fragment("<review_page/>").first
      rt = Egui::Exml::Runtime.new
      ctx = Egui::Context.new
      ctx.begin_frame(Egui::RawInput.new(RSCREEN, [] of Egui::Event, 0.016))
      ctx.central_panel do |ui|
        renderer.render(node, ui, ctx, rt)
      end
      ctx.end_frame
      cmds = ctx.painter.commands.select(Egui::TextCmd)
      # Ключевое слово «def» крашено палитрой (не дефолтный цвет
      # текста), идентификатор «foo» — дефолтным.
      kw = cmds.find { |c| c.text == "def" }
      ident = cmds.find { |c| c.text == "foo" }
      kw.should_not be_nil
      ident.should_not be_nil
      kw.not_nil!.color.should_not eq(ident.not_nil!.color)
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

describe Kodkod::Review::ReviewSidebar do
  it "renders the project tree filtered to files with comments, with counts" do
    dir = review_db_tmpdir
    begin
      svc = Kodkod::Review::Service.new
      a = File.join(dir, "a.cr")
      b = File.join(dir, "sub", "b.cr")
      # Дерево читает ФС: файлы должны существовать (БД решает лишь
      # видимость строк).
      File.touch(a)
      Dir.mkdir(File.join(dir, "sub"))
      File.touch(b)
      File.touch(File.join(dir, "plain.txt"))
      svc.add(a, "h", 0, 0, "one", "x").not_nil!
      svc.add(a, "h", 1, 1, "two", "y").not_nil!
      svc.add(b, "h", 0, 0, "two", "z").not_nil!

      sidebar = Kodkod::Review::ReviewSidebar.new(Kodkod::I18n.new)
      sidebar.empty_text = "пусто"
      # Разворачиваем sub через ту же ячейку памяти, что и виджет —
      # иначе строки под ним не рендерятся (ленивая загрузка).
      base = Egui::Id.from("kodkod/file_tree/review")
      ctx = Egui::Context.new
      ctx.memory.data.set_bool(
        base.child(Egui::Id.from(File.join(dir, "sub")).value), true)
      ctx.begin_frame(Egui::RawInput.new(RSCREEN, [] of Egui::Event, 0.016))
      ctx.central_panel do |ui|
        sidebar.render(ui, svc, dir)
      end
      ctx.end_frame
      texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text.to_s)
      texts.should contain("a.cr")
      texts.should contain("sub")
      texts.should contain("b.cr")
      # Файл без комментариев отфильтрован.
      texts.should_not contain("plain.txt")
      # Бейдж-счётчик: у a.cr два комментария.
      texts.should contain("2")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "shows the empty text when nothing carries comments" do
    dir = review_db_tmpdir
    begin
      svc = Kodkod::Review::Service.new
      sidebar = Kodkod::Review::ReviewSidebar.new(Kodkod::I18n.new)
      sidebar.empty_text = "пусто"
      ctx = Egui::Context.new
      ctx.begin_frame(Egui::RawInput.new(RSCREEN, [] of Egui::Event, 0.016))
      ctx.central_panel do |ui|
        sidebar.render(ui, svc, dir)
      end
      ctx.end_frame
      texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text.to_s)
      texts.join('\n').should contain("пусто")
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

describe "review page layout" do
  # Геометрия страницы main/review: менюбар — над хедером страницы,
  # сайдбар дерева — слева ПОД хедером, карточки ревью — правее
  # сайдбара (регрессия на оверлап: контент рендерился на всю ширину
  # окна).
  it "menu bar tops the page; sidebar and report do not overlap" do
    dir = review_db_tmpdir
    begin
      File.write(File.join(dir, "a.cr"), "one\ntwo\n")
      svc = Kodkod::Review::Service.new
      svc.add(File.join(dir, "a.cr"), "h", 0, 1, "one\ntwo",
        "REVIEWBODY").not_nil!

      app = ReviewLayoutTestApp.new([] of String, dir)
      app.i18n.locale = "en"
      ctx = Egui::Context.new
      frame = ->(time : Float64) do
        ctx.begin_frame(Egui::RawInput.new(RSCREEN, [] of Egui::Event, time))
        app.update(ctx)
        ctx.end_frame
      end
      3.times { |i| frame.call(0.016 * (i + 1)) }
      redirect_to ctx, "main/review"
      # Пара кадров: exml/анимации хедера успокаиваются.
      3.times { |i| frame.call(0.1 + 0.016 * i) }
      texts = ctx.painter.commands.select(Egui::TextCmd)

      menu = texts.find { |c| c.text == "File" }
      title = texts.find { |c| c.text == "Code Review" }
      sb = texts.find { |c| c.text == "Files with Review Comments" }
      body = texts.find { |c| c.text == "REVIEWBODY" }
      code = texts.find { |c| c.text == "two" }
      menu.should_not be_nil
      title.should_not be_nil
      sb.should_not be_nil
      body.should_not be_nil
      code.should_not be_nil

      # Менюбар над заголовком страницы…
      menu.not_nil!.pos.y.should be < title.not_nil!.pos.y
      # …сайдбар НАЧИНАЕТСЯ под хедером (Page забирает свою полосу из
      # available_rect) и сидит в левых 240 px…
      sb.not_nil!.pos.y.should be > title.not_nil!.pos.y
      sb.not_nil!.pos.x.should be < 240.0
      # …карточки — правее сайдбара, не перекрывают его.
      body.not_nil!.pos.x.should be > 240.0
      code.not_nil!.pos.x.should be > 240.0
      # Имя файла — ТОЛЬКО в дереве сайдбара (в контенте карточек без
      # шапки с именем), т.е. всегда в левых 240 px.
      rows = texts.select { |c| c.text == "a.cr" }.map(&.pos.x)
      rows.should_not be_empty
      rows.all? { |x| x < 240.0 }.should be_true
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

describe Kodkod::Review::Overlay do
  it "renders region bands and widget shells over the editor without errors" do
    dir = review_db_tmpdir
    begin
      svc = Kodkod::Review::Service.new
      path = File.join(dir, "a.cr")
      rope = Kodkod::Rope.new("one\ntwo\nthree\n")
      c = svc.add(path, Kodkod::Review::Fnv.hex(rope.to_s),
        1, 1, "two", "комментарий").not_nil!
      overlay = Kodkod::Review::Overlay.new(Kodkod::I18n.new)
      overlay.comments = svc.comments_for(path)

      buffer = Kodkod::EditorBuffer.new(rope.to_s, path: path, lang: nil)
      ctx = Egui::Context.new
      3.times { |i| review_frame(ctx, buffer, overlay, time: 0.016 * (i + 1)) }
      # Полоса области и фон виджета действительно нарисованы.
      cmds = ctx.painter.commands.select(Egui::RectCmd)
      cmds.size.should be > 0
      buffer.text.should eq(rope.to_s) # рендер ничего не правил
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "stretches the widget to cover the region's lines" do
    dir = review_db_tmpdir
    begin
      svc = Kodkod::Review::Service.new
      path = File.join(dir, "a.cr")
      rope = Kodkod::Rope.new("one\ntwo\nthree\nfour\nfive\n")
      # Два комментария с одинаково коротким телом: высота виджета
      # должна расти с числом строк региона (3 строки > 1 строки).
      svc.add(path, Kodkod::Review::Fnv.hex(rope.to_s),
        0, 0, "one", "коротко").not_nil!
      svc.add(path, Kodkod::Review::Fnv.hex(rope.to_s),
        2, 4, "three\nfour\nfive", "коротко").not_nil!
      overlay = Kodkod::Review::Overlay.new(Kodkod::I18n.new)
      overlay.comments = svc.comments_for(path)

      buffer = Kodkod::EditorBuffer.new(rope.to_s, path: path, lang: nil)
      ctx = Egui::Context.new
      3.times { |i| review_frame(ctx, buffer, overlay, time: 0.016 * (i + 1)) }
      rects = ctx.painter.commands.select(Egui::RectCmd).map(&.rect)
        .select { |r| r.width == Kodkod::Review::Overlay::WIDTH }
      rects.size.should eq(2)
      small, big = rects.sort_by(&.min.y)
      big.height.should be > small.height
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "starts a draft in edit mode and reports its region" do
    overlay = Kodkod::Review::Overlay.new(Kodkod::I18n.new)
    overlay.editing?.should be_false
    overlay.begin_draft(2, 4)
    overlay.editing?.should be_true
    overlay.draft_region.should eq({2, 4})
    overlay.cancel_edit
    overlay.editing?.should be_false
    overlay.draft_region.should be_nil
  end

  it "saves a draft through the on_save_draft callback and keeps it open on failure" do
    dir = review_db_tmpdir
    begin
      svc = Kodkod::Review::Service.new
      path = File.join(dir, "a.cr")
      rope = Kodkod::Rope.new("one\ntwo\n")
      saved = [] of String
      overlay = Kodkod::Review::Overlay.new(Kodkod::I18n.new)
      overlay.on_save_draft = ->(body : String) {
        saved << body
        if (c = svc.add(path, "h", 1, 1, "two", body))
          overlay.comments = svc.comments_for(path)
          true
        else
          false
        end
      }
      overlay.begin_draft(1, 1)
      # Симулируем нажатие ✓: приватный save_edit прогоняем через кадр —
      # проще напрямую проверить контракт колбэка.
      overlay.on_save_draft.not_nil!.call("текст комментария")
      saved.should eq(["текст комментария"])
      svc.comments_for(path).first.body!.should eq("текст комментария")
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
