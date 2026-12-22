# kodkod review — exml-виджеты ревью (страница Show Review):
# review_card — КАРТОЧКА комментария: бейдж строк и чип «устарел» в
# шапке, тёмная панель кода области с подсветкой синтаксиса, номерами
# строк и gutter-ом, текст замечания под ней. Карточки повторяет
# <repeat> страницы (assets/exml/review_page.exml), строки публикует
# ReviewPage (src/review/page.cr); рисовку, которую не выражает
# фиксированный словарь разметки, делает кастомный виджет (сахар
# `widget` — тот же приём, что у voice-strip).
#
# Клик по карточке: виджет кладёт путь/строку в КОРНЕВОЙ стор и
# стреляет review_open; обрабатывает ReviewPage#open_row (page.cr).

require "../syntax"

widget :review_card do |node, ui, ctx, rt, renderer|
  badge = rt.interpolate(node.attrs["badge"]? || "")
  outdated = !rt.interpolate(node.attrs["outdated"]? || "").empty?
  body = rt.interpolate(node.attrs["body"]? || "")
  code = rt.interpolate(node.attrs["code"]? || "")
  lang = rt.interpolate(node.attrs["lang"]? || "")
  path = rt.interpolate(node.attrs["path"]? || "")
  line = rt.interpolate(node.attrs["line"]? || "0").to_i? || 0
  start_line = rt.interpolate(node.attrs["start"]? || "1").to_i? || 1
  on_click = node.attrs["on_click"]?

  v = ui.style.visuals
  size = Kodkod::ReviewCardStyle::FONT
  line_h = size * Egui::Fonts::LINE_H_FACTOR
  mono = ctx.fonts_for("monospace")
  ui_font = ui.style.font_size
  body_fonts = ctx.fonts_for(ui.style.font_family)

  # Геометрия: шапка (бейдж-чипы), панель кода (строки с gutter-ом),
  # тело (перенос по словам) — всё под ширину контейнера.
  width = ui.available_width
  pad = Kodkod::ReviewCardStyle::PAD
  gutter_w = {(start_line + {code.lines.size, 50}.min).to_s.size, 3}.max *
             mono.measure("0", size).x + 12.0

  code_lines = code.lines
  extra = 0
  if code_lines.size > Kodkod::ReviewCardStyle::MAX_CODE_LINES
    extra = code_lines.size - Kodkod::ReviewCardStyle::MAX_CODE_LINES
    code_lines = code_lines.first(Kodkod::ReviewCardStyle::MAX_CODE_LINES)
  end
  # Подсветка синтаксиса: токены области, разрезанные по строкам —
  # {текст, scope}-раны на строку (nil = язык неизвестен,plain).
  syntax = Kodkod::ReviewCardStyle.syntax_lines(code, lang)
  if syntax && extra > 0
    syntax = syntax.first(Kodkod::ReviewCardStyle::MAX_CODE_LINES)
  end
  body_lines = Kodkod::ReviewCardStyle.wrap(
    body, body_fonts, ui_font, width - pad * 2.0)

  header_h = Kodkod::ReviewCardStyle::HEADER_H
  code_h = code_lines.empty? ? 0.0 :
    code_lines.size * line_h + Kodkod::ReviewCardStyle::CODE_PAD * 2.0 +
    (extra > 0 ? line_h : 0.0)
  body_h = body_lines.empty? ? 0.0 :
    body_lines.size * ui_font * Egui::Fonts::LINE_H_FACTOR + 6.0
  h = pad + header_h + (code_h > 0.0 ? code_h + 6.0 : 0.0) +
      body_h + pad

  rect = ui.allocate_at_least(Egui::Vec2.new(width, h))
  resp = ui.interact(rect, Egui::Id.from(node.path), Egui::Sense::Click)
  ui.ctx.set_cursor_icon(Egui::CursorIcon::Pointer) if resp.hovered?

  painter = ui.painter
  # Карточка: едва приподнятый фон + тонкая рамка, скругление.
  card_bg = v.window_fill.lerp(v.text_color, v.dark ? 0.08 : 0.06)
  painter.rect(rect, 8.0, card_bg, v.separator_color, 1.0)

  y = rect.top + pad

  # Шапка: бейдж строк (линковый цвет) + янтарный чип «устарел».
  badge_color = outdated ? v.fade_color(v.text_color, 0.5) : v.hyperlink_color
  badge_w = mono.measure(badge, size).x
  painter.text(Egui::Pos2.new(rect.left + pad, y + header_h / 2.0), badge,
    size, badge_color, family: "monospace")
  if outdated
    chip = rt.interpolate(node.attrs["outdated_text"]? || "outdated")
    chip_w = body_fonts.measure(chip, size).x
    x = rect.left + pad + badge_w + 10.0
    chip_rect = Egui::Rect.from_min_size(
      Egui::Pos2.new(x, y + (header_h - 16.0) / 2.0),
      Egui::Vec2.new(chip_w + 12.0, 16.0))
    painter.rect(chip_rect, 8.0,
      Kodkod::ReviewCardStyle.translucent(Egui::Color32.rgb(0xe0, 0xb0, 0x40), 0.25))
    painter.text(Egui::Pos2.new(x + 6.0, chip_rect.center.y), chip, size,
      Egui::Color32.rgb(0xe0, 0xb0, 0x40), family: ui.style.font_family)
  end
  y += header_h

  # Панель кода: темнее карточки, inset-скругление, gutter с номерами
  # строк (тусклые, выровнены вправо), код — моно, подсвеченный.
  if code_h > 0.0
    code_rect = Egui::Rect.from_min_size(
      Egui::Pos2.new(rect.left + pad, y),
      Egui::Vec2.new(width - pad * 2.0, code_h))
    code_bg = v.window_fill.lerp(Egui::Color32.rgb(0, 0, 0),
      v.dark ? 0.30 : 0.06)
    painter.rect(code_rect, 6.0, code_bg)
    cy = code_rect.top + Kodkod::ReviewCardStyle::CODE_PAD
    num_color = v.fade_color(v.text_color, 0.45)
    code_lines.each_with_index do |_line, i|
      num = (start_line + i).to_s
      nx = code_rect.left + gutter_w - 8.0 - mono.measure(num, size).x
      painter.text(Egui::Pos2.new(nx, cy + line_h / 2.0), num, size,
        num_color, family: "monospace")
      # Код: подсвеченные раны (токен → цвет по палитре), по x —
      # измеренные ширины ранов; без подсветки — строка одним цветом.
      runs = syntax.try(&.[i]?)
      if runs && !runs.empty?
        rx = code_rect.left + gutter_w
        runs.each do |text, scope|
          # Палитра может не знать scope (nil) — тогда дефолтный цвет.
          color = Kodkod::Syntax::Palette.color(scope, v.dark) || v.text_color
          painter.text(Egui::Pos2.new(rx, cy + line_h / 2.0), text, size,
            color, family: "monospace")
          rx += mono.measure(text, size).x
        end
      else
        painter.text(Egui::Pos2.new(code_rect.left + gutter_w,
          cy + line_h / 2.0), code_lines[i], size, v.text_color,
          family: "monospace")
      end
      cy += line_h
    end
    if extra > 0
      more = "… +#{extra}"
      painter.text(Egui::Pos2.new(code_rect.left + gutter_w, cy + line_h / 2.0),
        more, size, num_color, family: "monospace")
    end
    y += code_h + 6.0
  end

  # Тело замечания.
  body_color = outdated ? v.fade_color(v.text_color, 0.6) : v.text_color
  body_line_h = ui_font * Egui::Fonts::LINE_H_FACTOR
  body_lines.each do |line_text|
    painter.text(Egui::Pos2.new(rect.left + pad, y + body_line_h / 2.0),
      line_text, ui_font, body_color, family: ui.style.font_family)
    y += body_line_h
  end

  if resp.clicked? && on_click
    # Контекст строки — в КОРНЕВОЙ стор: всплытие fire перетирает «_i»
    # индексом строки repeat-а, карточке нужен свой путь.
    if (scope = rt.as?(Egui::Exml::ScopedRuntime)) && !path.empty?
      root = scope.root
      root.strings["review_click_path"] = path
      root.strings["review_click_line"] = line.to_s
    end
    rt.fire(rt.interpolate(on_click))
  end
end

# Геометрия/цвета/токенизация карточки — одним местом.
module Kodkod
  module ReviewCardStyle
    FONT           = 13.0
    PAD            = 10.0
    HEADER_H       = 26.0
    CODE_PAD       = 6.0
    MAX_CODE_LINES = 50

    # Разрезает токены области по строкам: массив ранов {текст, scope}
    # на строку кода. nil — язык неизвестен (plain-рендер). Мемо по
    # (code, lang): карточка рендерится каждый кадр, токенизация —
    # только при изменении кода; кэш с потолком, чтобы правки файла
    # не копили старые варианты бесконечно.
    MAX_TOKEN_CACHE = 128

    def self.syntax_lines(code : String,
                          lang : String?) : Array(Array(Tuple(String, String?)))?
      return nil if lang.nil? || lang.empty?
      return nil if Kodkod::Syntax[lang].nil?
      key = {code, lang}
      if (hit = @@token_cache[key]?)
        return hit
      end
      Kodkod::Syntax.ensure_compiled(lang)
      tokens = Kodkod::Syntax.highlight(code, lang) || return nil
      lines = [] of Array(Tuple(String, String?))
      cur = [] of Tuple(String, String?)
      seg = ""
      tokens.each do |tok|
        tok.text.each_char do |ch|
          if ch == '\n'
            cur << {seg, tok.scope} unless seg.empty?
            lines << cur
            cur = [] of Tuple(String, String?)
            seg = ""
          else
            seg += ch
          end
        end
        cur << {seg, tok.scope} unless seg.empty?
        seg = ""
      end
      lines << cur unless cur.empty?
      @@token_cache.clear if @@token_cache.size >= MAX_TOKEN_CACHE
      @@token_cache[key] = lines
      lines
    end

    @@token_cache = {} of Tuple(String, String) =>
      Array(Array(Tuple(String, String?)))

    def self.wrap(text : String, fonts : Egui::Fonts, font_size : Float64,
                  width : Float64) : Array(String)
      return [] of String if text.empty?
      out = [] of String
      text.split('\n').each do |para|
        line = ""
        para.split(' ').each do |word|
          candidate = line.empty? ? word : "#{line} #{word}"
          if fonts.measure(candidate, font_size).x > width && !line.empty?
            out << line
            line = word
          else
            line = candidate
          end
        end
        out << line
      end
      out
    end

    def self.translucent(c : Egui::Color32, alpha : Float64) : Egui::Color32
      Egui::Color32.rgba(c.r, c.g, c.b, (255.0 * alpha).round.to_u8)
    end
  end
end
