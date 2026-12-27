# kodkod review — overlay-виджеты комментариев поверх кода.
#
# Рендерится ИЗ CodeEditor (геометрия — viewport редактора: виджет
# «езжает» вместе с прокруткой, висит над кодом справа): CodeEditor
# вызывает #paint_regions (полосы подсветки областей, ПОД текстом) и
# #render (сами виджеты, над текстом). Список комментариев app
# присваивает в #comments каждый кадр; события уходят в app через
# колбэки (on_save_draft/on_update/on_delete/on_copy).
#
# Виджет — скруглённый полупрозрачный чёрный прямоугольник; в развёрнутом
# виде по высоте он накрывает строки своего региона (длинное тело
# замечания растёт поверх), но не выше ПОЛОВИНЫ viewport-а редактора, в
# свёрнутом — сжат до одной строки. Скрытие —
# «отъезд» вправо (анимация @anim: 0 = развёрнут, 1 = свёрнут),
# разворачивание — клик по ручке-«‹», оставшейся у правого края.
# Редактирование — двойной клик по телу (textarea), подтверждение —
# галочка внизу блока, удаление — крестик с подтверждением через
# модалку app-у. В одной области файла не бывает двух комментариев —
# сервис это гарантирует, UI только рисует. Кнопка микрофона —
# заглушка (голосовой ввод в планах).

require "./service"
require "../i18n"

module Kodkod
  module Review
    class Overlay
      # Идентификатор черновика (новый, ещё не сохранённый комментарий)
      # — реальные id из БД начинаются с 1.
      DRAFT = -1_i64

      # Геометрия кадра — всё, что виджеты должны знать о viewport-е
      # редактора (см. CodeEditor#ui, откуда приходят значения).
      record Geom, rect : Egui::Rect, inner : Egui::Rect, disp : DisplayDoc,
        v_off : Float64, line_h : Float64, rope : Rope, base_id : Egui::Id

      # Виджет: ширина, ширина свёрнутой ручки, шрифты/отступы.
      WIDTH       = 320.0
      HANDLE_W    =  18.0
      # Свёрнутая ручка ШИРЕ ручки развёрнутой: выпячивается левее от
      # правого края — по ней удобнее попасть курсором.
      COLLAPSED_W =  30.0
      PAD         =   8.0
      HEADER_H    =  26.0
      FOOTER_H    =  30.0
      BODY_FONT   =  13.0
      # Сколько строк тела показываем развёрнутым (дальше — «…»).
      MAX_BODY_LINES = 12
      # Строк textarea в режиме редактирования.
      EDIT_ROWS = 4
      # Скорость анимации сворачивания (доля пути за секунду).
      ANIM_SPEED = 10.0

      BG        = Egui::Color32.rgba(12, 12, 16, 180)
      BG_STROKE = Egui::Color32.rgba(255, 255, 255, 30)
      TEXT_DIM  = Egui::Color32.rgba(235, 235, 235, 200)
      # Тинт lucide-иконок на полупрозрачном чёрном фоне.
      ICON_TINT = Egui::Color32.rgba(235, 235, 235, 220)

      # События наружу (app назначает; все — UI-поток).
      property on_save_draft : (String -> Bool)? = nil
      property on_update : (ReviewComment, String -> Bool)? = nil
      property on_delete : (ReviewComment ->)? = nil
      property on_copy : (ReviewComment ->)? = nil
      property on_voice_stub : (->)? = nil

      # Список комментариев активного файла (app присваивает каждый
      # кадр; сортировка по line_start — на сервисе).
      property comments : Array(ReviewComment) = [] of ReviewComment

      @i18n : I18n
      @collapsed = Set(Int64).new
      @anim = {} of Int64 => Float64
      @editing_id : Int64? = nil
      @edit_text = ""
      @draft_region : {Int32, Int32}? = nil

      def initialize(@i18n : I18n)
      end

      def editing? : Bool
        !@editing_id.nil?
      end

      # Новый комментарий к диапазону [a0, a1] (0-based, включительно):
      # сразу открывается в режиме редактирования.
      def begin_draft(a0 : Int32, a1 : Int32) : Nil
        @draft_region = {a0, a1}
        @editing_id = DRAFT
        @edit_text = ""
      end

      def cancel_edit : Nil
        @editing_id = nil
        @draft_region = nil
        @edit_text = ""
      end

      # Диапазон строк черновика (app берёт его при сохранении).
      def draft_region : {Int32, Int32}?
        @draft_region
      end

      # --- полосы подсветки областей (ПОД текстом) ---------------------

      def paint_regions(ui : Egui::Ui, g : Geom, painter : Egui::Painter,
                        visuals : Egui::Visuals) : Nil
        items(g).each do |item|
          a0 = item.a0.clamp(0, {g.rope.line_count - 1, 0}.max)
          a1 = item.a1.clamp(a0, {g.rope.line_count - 1, 0}.max)
          y0 = g.inner.min.y + g.disp.row_of_line(a0).to_f64 * g.line_h - g.v_off
          y1 = g.inner.min.y + (g.disp.row_of_line(a1) + 1).to_f64 * g.line_h - g.v_off
          next if y1 < g.inner.min.y || y0 > g.inner.max.y
          base = if item.draft
                   Egui::Color32.rgb(0xe0, 0xb0, 0x40)
                 elsif item.outdated
                   Egui::Color32.rgb(0x90, 0x90, 0x90)
                 else
                   visuals.hyperlink_color
                 end
          # Полупрозрачная полоса ПОВЕРХ фона, но ПОД текстом (вызывается
          # до paint_galley): альфа, а не fade_color — текст читается.
          painter.rect(Egui::Rect.from_min_size(
            Egui::Pos2.new(g.inner.min.x, y0),
            Egui::Vec2.new(g.inner.width, y1 - y0)), 2.0,
            translucent(base, 0.20))
        end
      end

      private def translucent(c : Egui::Color32, alpha : Float64) : Egui::Color32
        Egui::Color32.rgba(c.r, c.g, c.b, (255.0 * alpha).round.to_u8)
      end

      # --- виджеты (НАД текстом) ---------------------------------------

      def render(ui : Egui::Ui, g : Geom) : Nil
        input = ui.ctx.input
        animating = false
        prev_bottom = g.inner.min.y
        items(g).each do |item|
          anchor_y = g.inner.min.y +
                     g.disp.row_of_line(item.a0.clamp(0,
                       {g.rope.line_count - 1, 0}.max)).to_f64 * g.line_h - g.v_off
          # Далеко за пределами вьюпорта — не рендерим (едет с кодом).
          next if anchor_y < g.rect.top - 500.0 || anchor_y > g.rect.bottom

          target = @collapsed.includes?(item.id) ? 1.0 : 0.0
          anim = step_anim(item.id, target, input.dt)
          animating = true if (anim - target).abs > 0.01

          # Развёрнутый виджет накрывает свою область: высота — не меньше
          # высоты полосы региона (в row-ах, как paint_regions, — фолды
          # учитываются); длинное тело растёт ПОВЕРХ региона. Потолок —
          # ПОЛОВИНА viewport-а редактора: область больше экрана не
          # утягивает блок за пределы видимости (иначе clamp по y
          # уводил бы его за экран). Сворачивание сжимает и высоту — до
          # ОДНОЙ строки кода: свёрнутая ручка не занимает вертикально
          # больше линии.
          a0c = item.a0.clamp(0, {g.rope.line_count - 1, 0}.max)
          a1c = item.a1.clamp(a0c, {g.rope.line_count - 1, 0}.max)
          rows = g.disp.row_of_line(a1c) + 1 - g.disp.row_of_line(a0c)
          region_h = rows.to_f64 * g.line_h
          max_h = g.inner.height / 2.0
          h_full = { {widget_height(ui, item), region_h}.max, max_h }.min
          h = h_full + (g.line_h - h_full) * anim
          y = {anchor_y, prev_bottom + 4.0}.max.clamp(g.rect.top, g.rect.max.y - h)
          slide = anim * (WIDTH - COLLAPSED_W)
          x = g.inner.max.x - WIDTH + slide
          widget_rect = Egui::Rect.from_min_size(
            Egui::Pos2.new(x, y), Egui::Vec2.new(WIDTH, h))

          draw_widget(ui, g, item, widget_rect, anim)

          prev_bottom = widget_rect.max.y
        end
        # Чистим анимации удалённых комментариев.
        @anim.select! { |id, _| id == DRAFT || @comments.any? { |c| c.id == id } }
        ui.ctx.request_repaint if animating
      end

      # --- внутреннее ---------------------------------------------------

      private record Item, id : Int64, a0 : Int32, a1 : Int32, body : String,
        outdated : Bool, draft : Bool, comment : ReviewComment? do
        def self.draft(a0 : Int32, a1 : Int32)
          new(DRAFT, a0, a1, "", false, true, nil)
        end
      end

      private def items(g : Geom) : Array(Item)
        list = @comments.map do |c|
          a0, a1 = c.line_range
          Item.new(c.id.not_nil!, a0, a1, c.body!.to_s, c.outdated?, false, c)
        end
        if (dr = @draft_region) && @editing_id == DRAFT
          list << Item.draft(dr[0], dr[1])
        end
        list.sort_by!(&.a0)
      end

      private def step_anim(id : Int64, target : Float64, dt : Float64) : Float64
        cur = @anim.fetch(id, target)
        step = ANIM_SPEED * {dt, 1.0 / 60.0}.max
        cur = cur < target ? {cur + step, target}.min : {cur - step, target}.max
        @anim[id] = cur
        cur
      end

      private def widget_height(ui : Egui::Ui, item : Item) : Float64
        if @editing_id == item.id
          line_h = BODY_FONT * Egui::Fonts::LINE_H_FACTOR
          PAD + HEADER_H + EDIT_ROWS * line_h + 4.0 + FOOTER_H + PAD
        else
          fonts = ui.ctx.fonts_for("monospace")
          lines = wrap(item.body, fonts, WIDTH - HANDLE_W - PAD * 2.0)
          line_h = BODY_FONT * Egui::Fonts::LINE_H_FACTOR
          PAD + HEADER_H + {lines.size, 1}.max * line_h + PAD
        end
      end

      private def draw_widget(ui : Egui::Ui, g : Geom, item : Item,
                              rect : Egui::Rect, anim : Float64) : Nil
        painter = ui.painter
        painter.rect(rect, 8.0, BG, BG_STROKE, 1.0)

        # Ручка — всегда видна (левый край виджета; при anim→1 виджет
        # уезжает вправо и у края остаётся одна вкладка). Ширина ручки
        # растёт до COLLAPSED_W: свёрнутая вкладка целиком кликабельна.
        grip_w = HANDLE_W + (COLLAPSED_W - HANDLE_W) * anim
        grip = Egui::Rect.from_min_size(rect.min,
          Egui::Vec2.new(grip_w, rect.height))
        grip_id = g.base_id.child(item.id.to_u64!).child(1)
        grip_resp = ui.interact(grip, grip_id, Egui::Sense::Click)
        if grip_resp.clicked?
          if @collapsed.includes?(item.id)
            @collapsed.delete(item.id)
          else
            @collapsed << item.id
          end
        end
        # Развёрнут — «›» (свернуть: отъезд вправо); свёрнут — «‹»
        # (развернуть обратно влево). Иконка — по центру видимой
        # ручки (свёрнутая вкладка — одна строка высотой).
        if @collapsed.includes?(item.id)
          Egui::Icon.from_file(:lucide, :chevron_left, tint: ICON_TINT)
            .paint(ui, Egui::Rect.from_min_size(
              Egui::Pos2.new(rect.left + (grip_w - 14.0) / 2.0,
                rect.top + rect.height / 2.0 - 7.0),
              Egui::Vec2.new(14.0, 14.0)))
        else
          Egui::Icon.from_file(:lucide, :chevron_right, tint: ICON_TINT)
            .paint(ui, Egui::Rect.from_min_size(
              Egui::Pos2.new(rect.left + (grip_w - 14.0) / 2.0,
                rect.top + rect.height / 2.0 - 7.0),
              Egui::Vec2.new(14.0, 14.0)))
        end

        # Контент рисуем только в почти-развёрнутом состоянии: при
        # сжатии высоты до одной строки шапка/тело/textarea наложились
        # бы друг на друга — вкладка остаётся чистой.
        return if anim > 0.2

        content = Egui::Rect.from_min_size(
          Egui::Pos2.new(rect.left + HANDLE_W, rect.top),
          Egui::Vec2.new(rect.width - HANDLE_W, rect.height))
        draw_content(ui, g, item, content)
      end

      private def draw_content(ui : Egui::Ui, g : Geom, item : Item,
                               rect : Egui::Rect) : Nil
        wid = g.base_id.child(item.id.to_u64!)
        painter = ui.painter
        editing = @editing_id == item.id

        # Шапка: бейдж строк (+ «устарел»), кнопки копировать/удалить.
        badge = "L#{item.a0 + 1}–#{item.a1 + 1}"
        painter.text(Egui::Pos2.new(rect.left + 2.0, rect.top + 16.0), badge,
          BODY_FONT, Egui::Color32.rgba(0x7a, 0xb8, 0xff, 220),
          family: "monospace")
        if item.outdated
          badge_w = ui.ctx.fonts_for("monospace").measure(badge, BODY_FONT).x
          painter.text(Egui::Pos2.new(rect.left + 8.0 + badge_w, rect.top + 16.0),
            " #{t("review.outdated")}", BODY_FONT,
            Egui::Color32.rgba(0xe0, 0xb0, 0x40, 220), family: "monospace")
        end

        # Кнопки шапки справа: копировать / удалить. Позиционированные
        # child_ui — без layout-строк (add_space в API нет).
        icon_button(ui, wid.child(2), "rev-copy",
          Egui::Rect.from_min_size(
            Egui::Pos2.new(rect.right - 76.0, rect.top + 2.0),
            Egui::Vec2.new(34.0, HEADER_H - 4.0)),
          Egui::Icon.from_file(:lucide, :clipboard_copy, tint: ICON_TINT)) do
          if (c = item.comment) && (cb = @on_copy)
            cb.call(c)
          end
        end
        icon_button(ui, wid.child(6), "rev-del",
          Egui::Rect.from_min_size(
            Egui::Pos2.new(rect.right - 38.0, rect.top + 2.0),
            Egui::Vec2.new(34.0, HEADER_H - 4.0)),
          Egui::Icon.from_file(:lucide, :trash, tint: ICON_TINT)) do
          if (c = item.comment) && (cb = @on_delete)
            cb.call(c)
          elsif item.draft
            cancel_edit # черновик удаляется без модалки
          end
        end

        body = Egui::Rect.from_min_size(
          Egui::Pos2.new(rect.left + 2.0, rect.top + HEADER_H),
          Egui::Vec2.new(rect.width - 4.0, rect.height - HEADER_H))
        if editing
          draw_edit_body(ui, g, item, body, wid)
        else
          draw_view_body(ui, g, item, body, wid, painter)
        end
      end

      private def draw_view_body(ui : Egui::Ui, g : Geom, item : Item,
                                 rect : Egui::Rect, wid : Egui::Id,
                                 painter : Egui::Painter) : Nil
        fonts = ui.ctx.fonts_for("monospace")
        line_h = BODY_FONT * Egui::Fonts::LINE_H_FACTOR
        lines = wrap(item.body, fonts, rect.width)
        color = item.outdated ? TEXT_DIM : Egui::Color32.rgba(240, 240, 240, 235)
        lines.each_with_index do |line, i|
          y = rect.top + 4.0 + i.to_f64 * line_h
          break if y > rect.max.y - line_h
          painter.text(Egui::Pos2.new(rect.left, y), line, BODY_FONT, color,
            family: "monospace")
        end
        # Двойной клик по телу — редактирование.
        resp = ui.interact(rect, wid.child(3), Egui::Sense::Click)
        if resp.double_clicked? && (c = item.comment)
          enter_edit(item.id, c.body!.to_s)
        end
      end

      private def draw_edit_body(ui : Egui::Ui, g : Geom, item : Item,
                                 rect : Egui::Rect, wid : Egui::Id) : Nil
        line_h = BODY_FONT * Egui::Fonts::LINE_H_FACTOR
        area = Egui::Rect.from_min_size(
          Egui::Pos2.new(rect.left, rect.top + 2.0),
          Egui::Vec2.new(rect.width,
            EDIT_ROWS * line_h + 4.0))
        aui = ui.child_ui(area, wid.child(4))
        with_small_font(aui) do |a|
          a.textarea(@edit_text, rows: EDIT_ROWS, frame: false) { |txt|
            @edit_text = txt
          }
        end

        # Низ блока: заглушка микрофона слева, крестик и галочка-
        # подтверждение справа.
        footer = Egui::Rect.from_min_size(
          Egui::Pos2.new(rect.left, rect.bottom - FOOTER_H + 2.0),
          Egui::Vec2.new(rect.width, FOOTER_H))
        # Голосовой ввод — в планах; кнопка-заглушка.
        icon_button(ui, wid.child(5), "rev-mic",
          Egui::Rect.from_min_size(
            Egui::Pos2.new(footer.left, footer.top + 2.0),
            Egui::Vec2.new(34.0, FOOTER_H - 6.0)),
          Egui::Icon.from_file(:lucide, :mic, tint: ICON_TINT)) do
          (cb = @on_voice_stub) && cb.call
        end
        icon_button(ui, wid.child(7), "rev-cancel",
          Egui::Rect.from_min_size(
            Egui::Pos2.new(footer.right - 76.0, footer.top + 2.0),
            Egui::Vec2.new(34.0, FOOTER_H - 6.0)),
          Egui::Icon.from_file(:lucide, :x, tint: ICON_TINT)) do
          if item.draft
            cancel_edit
          elsif (c = item.comment) && (cb = @on_delete)
            cb.call(c) # удаление с модалкой — как у сохранённого
          end
        end
        icon_button(ui, wid.child(8), "rev-save",
          Egui::Rect.from_min_size(
            Egui::Pos2.new(footer.right - 38.0, footer.top + 2.0),
            Egui::Vec2.new(34.0, FOOTER_H - 6.0)),
          Egui::Icon.from_file(:lucide, :check, tint: ICON_TINT)) do
          save_edit(item)
        end
      end

      # Маленькая кнопка-иконка (lucide, см. egui-cr Icon.from_file) в
      # позиционированном child_ui — эмодзи-глифы в моно-шрифтах
      # отсутствуют, иконки резолвятся из набора фреймворка. Svg
      # строится на месте вызова: from_file — МАКРОС, имя иконки должно
      # быть литералом.
      private def icon_button(ui : Egui::Ui, id : Egui::Id, name : String,
                              rect : Egui::Rect, svg : Egui::Svg, &) : Nil
        bui = ui.child_ui(rect, id)
        with_small_font(bui) do |b|
          w = Egui::Button.new("", id: name).icon(svg)
          if b.add(w).clicked?
            yield
          end
        end
      end

      private def enter_edit(id : Int64, text : String) : Nil
        @editing_id = id
        @edit_text = text
      end

      private def save_edit(item : Item) : Nil
        body = @edit_text
        if item.draft
          if (cb = @on_save_draft) && cb.call(body)
            cancel_edit
          end
        else
          if (c = item.comment) && (cb = @on_update) && cb.call(c, body)
            @editing_id = nil
            @edit_text = ""
          end
        end
      end

      # Перенос по словам под ширину виджета; не больше MAX_BODY_LINES
      # строк (последняя получает «…»).
      private def wrap(text : String, fonts : Egui::Fonts,
                       width : Float64) : Array(String)
        return [""] if text.empty?
        out = [] of String
        text.split('\n').each do |para|
          line = ""
          para.split(' ').each do |word|
            candidate = line.empty? ? word : "#{line} #{word}"
            if fonts.measure(candidate, BODY_FONT).x > width && !line.empty?
              out << line
              line = word
            else
              line = candidate
            end
          end
          out << line
        end
        if out.size > MAX_BODY_LINES
          out = out.first(MAX_BODY_LINES)
          out << "..."
        end
        out
      end

      private def with_small_font(ui : Egui::Ui, &)
        old = ui.ctx.style.font_size
        ui.ctx.style.font_size = BODY_FONT
        begin
          yield ui
        ensure
          ui.ctx.style.font_size = old
        end
      end

      private def t(key : String) : String
        @i18n.t(key)
      end
    end
  end
end
