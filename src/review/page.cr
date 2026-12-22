# kodkod review — контент-область страницы ревью (Show Review,
# main/review) — exml-КОМПОНЕНТ: разметка assets/exml/review_page.exml
# (<repeat> по rt.rows["review_comments"]) рендерит КАРТОЧКИ
# комментариев выбранного файла (виджет review_card —
# src/review/block_component.cr); файл выбирает ReviewSidebar (ниже в
# этом файле). Шапки с именем файла нет: имя уже показано в сайдбаре.
#
# Строки для <repeat> публикуются в #update каждый кадр. Код областей
# читается С ДИСКА с мемо-кэшем по (path, mtime) — перечитывается
# только при изменении файла; строки склеиваются '\n' (панель кода
# рисует их построчно). Клик по карточке стреляет действием
# review_open: карточка кладёт путь/строку в КОРНЕВОЙ стор (всплытие
# fire перетирает «_i»), handler читает их и зовёт колбэк app-а
# (открыть файл на строке в редакторе).

require "./service"
require "./block_component"
require "../i18n"
require "set"
require "../file_tree"

module Kodkod
  module Review
    class ReviewPage < Egui::Exml::Component
      exml "assets/exml/review_page.exml"

      def template_path : String?
        File.expand_path("../../assets/exml/review_page.exml", __DIR__)
      end

      def initialize(@service : Service, @i18n : I18n)
        @code = {} of String => {String?, Time}
      end

      # Клик по карточке: открыть файл на строке.
      property on_open : (String, Int32 ->)? = nil
      # Файл, выбранный в сайдбаре: контент-область показывает ревью
      # только его (app обновляет).
      property selected : String? = nil
      # Папка проекта (пустая строка = без папки) — app обновляет.
      property folder : String? = nil
      # Язык подсветки по пути файла (app: lang_for).
      property lang_for : (String -> String?)? = nil
      # Локализованная строка «пусто».
      property empty_text : String = ""

      def setup(rt : Egui::Exml::Runtime) : Nil
        rt.actions["review_open"] = ->open_row
      end

      def update(ctx : Egui::Context, rt : Egui::Exml::Runtime) : Nil
        files = @service.files_with_comments(folder)
        # Карточки ВЫБРАННОГО файла (клик в сайдбаре), не весь список:
        # файл без комментариев в список не попадает — «пусто».
        rows = if (path = selected) && files.includes?(path)
          @service.comments_for(path).map do |c|
            a0, a1 = c.line_range
            outdated = c.outdated?
            {
              "key"      => c.id.to_s,
              "path"     => path,
              "line"     => a0.to_s,
              "start"    => (a0 + 1).to_s,
              "badge"    => "L#{a0 + 1}–#{a1 + 1}",
              "outdated" => outdated ? "1" : "",
              "body"     => c.body.to_s,
              "code"     => outdated ? "" : region_text(path, a0, a1),
              "lang"     => @lang_for.try(&.call(path)) || "",
            }
          end
        else
          [] of Hash(String, String)
        end
        rt.rows["review_comments"] = rows
        rt.strings["empty"] = empty_text
        rt.strings["outdated_text"] = @i18n.t("review.outdated")
        rt.bools["is_empty"] = rows.empty?
      end

      # Действие клика по карточке: она кладёт путь/строку в КОРНЕВОЙ
      # стор (review_card пишет их до fire — «_i» всплытием перетирается),
      # здесь читаем и чистим в КОРНЕ (локальная запись затенила бы
      # корневую).
      private def open_row : Nil
        rt = @rt
        return unless rt && (cb = @on_open)
        path = rt.string("review_click_path")
        return if path.empty?
        line = rt.string("review_click_line").to_i? || 0
        if (scope = rt.as?(Egui::Exml::ScopedRuntime))
          root = scope.root
          root.strings["review_click_path"] = ""
        end
        cb.call(path, line)
      end

      # Код области со строк '\n': мемо по (path, mtime); строки за
      # пределами файла (файл укоротился) молча обрезаются.
      private def region_text(path : String, a0 : Int32, a1 : Int32) : String
        mtime = File.info?(path).try(&.modification_time)
        return "" unless mtime
        text = if (hit = @code[path]?) && hit[1] == mtime
          hit[0]
        else
          fresh = begin
            File.read(path)
          rescue File::Error | IO::Error
            nil
          end
          @code[path] = {fresh, mtime}
          fresh
        end
        return "" unless text
        lines = text.lines
        last = {lines.size - 1, 0}.max
        a0.clamp(0, last).upto(a1.clamp(0, last))
          .map { |li| lines[li] }.join('\n')
      end
    end

    # Сайдбар страницы ревью: дерево проекта (FileTree) под фильтром
    # «файлы с комментариями» — набор путей приходит AR-запросом
    # (Service#files_with_comments). Файлы без комментариев и папки без
    # них не рендерятся, у файла справа — счётчик комментариев (бейдж).
    # Клик/Enter ВЫБИРАЮТ файл: контент-область страницы показывает
    # ревью только него; перехода в редактор нет (это делает клик по
    # карточке в контент-области).
    class ReviewSidebar
      def initialize(@i18n : I18n)
      end

      # Клик по файлу: выбрать его для показа в контент-области.
      property on_select : (String ->)? = nil
      # Выбранный файл (подсветка в дереве) — app обновляет каждый кадр.
      property active : String? = nil
      # Локализованная строка «пусто».
      property empty_text : String = ""

      # Курсор дерева — состояние виджета (см. cursor:/on_cursor: в
      # file_tree.cr); репейнт приходят его же клики/стрелки.
      @cursor : String = ""

      def render(ui : Egui::Ui, service : Service, folder : String?) : Nil
        files = service.files_with_comments(folder)
        if files.empty?
          ui.label(empty_text)
          return
        end
        # Фильтр из AR-запроса: файлы с комментариями + их предки-папки
        # (без предков дерево не спустится к файлу).
        file_set = files.to_set
        dir_set = Set(String).new
        files.each do |path|
          dir = File.dirname(path)
          until dir == "/" || dir_set.includes?(dir)
            dir_set << dir
            dir = File.dirname(dir)
          end
        end
        counts = {} of String => Int32
        files.each do |path|
          counts[path] = service.comments_for(path).size
        end
        root = folder ? File.expand_path(folder) : common_root(files)
        ui.file_tree("review", root,
          active: @active,
          cursor: @cursor,
          chevrons: false,
          filter: ->(path : String, is_dir : Bool) {
            is_dir ? dir_set.includes?(path) : file_set.includes?(path)
          },
          badge: ->(path : String) { counts[path]?.try(&.to_s) || "" },
          on_cursor: ->(path : String) {
            @cursor = path
            nil
          }) do |path|
          @on_select.try(&.call(path))
        end
      end

      # Общий предок всех путей — корень дерева, когда папка проекта
      # не открыта (комментарии могут прийти из разных мест).
      private def common_root(files : Array(String)) : String
        root = File.dirname(files.first)
        files.each do |path|
          dir = File.dirname(path)
          until dir == root || root == "/" || dir.starts_with?("#{root}/")
            root = File.dirname(root)
          end
        end
        root
      end
    end
  end
end
