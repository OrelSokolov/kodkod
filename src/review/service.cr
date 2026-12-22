# kodkod review — сервисный слой: FNV-хэш файла, CRUD комментариев,
# ре-анкоринг при изменении файла и сборка LLM-промптов (по комментарию
# и пофайловый отчёт). Подключение к БД — src/review/db.cr (app
# вызывает DB.connect! + DB.migrate на старте), здесь только запросы.
#
# Кэш per-path: UI рендерит список каждый кадр, запрос в SQLite —
# только при инвализации (мутация или ре-анкоринг).

require "./model"
require "../rope"

module Kodkod
  module Review
    # FNV-1a 64 — хэш содержимого файла, hex-строка из 16 символов
    # (Int64-overflow не страшен: сравнение только на равенство).
    module Fnv
      FNV_OFFSET = 0xcbf29ce484222325_u64
      FNV_PRIME  = 0x00000100000001b3_u64

      def self.hash64(text : String) : UInt64
        h = FNV_OFFSET
        text.each_byte do |b|
          h ^= b.to_u64
          h &*= FNV_PRIME
        end
        h
      end

      def self.hex(text : String) : String
        "%016x" % hash64(text)
      end
    end

    class Service
      def initialize
        @cache = {} of String => Array(ReviewComment)
      end

      # Все комментарии файла, отсортированные по первой строке.
      def comments_for(path : String) : Array(ReviewComment)
        @cache[path] ||= ReviewComment.where(file_path: path)
          .order(:line_start).to_a
      end

      # Файлы, у которых есть комментарии (DISTINCT file_path,
      # отсортировано). С открытым проектом — только его файлы,
      # без — все (комментарии других проектов остаются в БД).
      def files_with_comments(folder : String? = nil) : Array(String)
        paths = ReviewComment.pluck(:file_path)
          .map(&.to_s).uniq.sort
        return paths unless folder
        prefix = "#{File.expand_path(folder)}/"
        paths.select(&.starts_with?(prefix))
      end

      def invalidate(path : String) : Nil
        @cache.delete(path)
      end

      # Занят ли диапазон [a0, a1] (или его часть) другим комментарием —
      # в одной области файла двух комментариев быть не может.
      def region_taken?(path : String, a0 : Int32, a1 : Int32,
                        except_id : Int64? = nil) : Bool
        comments_for(path).any? do |c|
          c.id != except_id && c.overlaps?(a0, a1)
        end
      end

      # Создать комментарий; nil (и статусная строка объяснит), если
      # область уже занята или текст пустой.
      def add(path : String, file_hash : String, line_start : Int32,
              line_end : Int32, anchor_text : String,
              body : String) : ReviewComment?
        return nil if body.strip.empty?
        return nil if region_taken?(path, line_start, line_end)
        c = ReviewComment.new(file_path: path, file_hash: file_hash,
          line_start: line_start.to_i64, line_end: line_end.to_i64,
          anchor_text: anchor_text, body: body, outdated: false)
        return nil unless c.save
        invalidate(path)
        c
      end

      def update_body(c : ReviewComment, body : String) : Bool
        return false if body.strip.empty?
        c.body = body
        ok = c.save
        invalidate(c.file_path!) if ok
        ok
      end

      def delete(c : ReviewComment) : Nil
        path = c.file_path!
        c.destroy
        invalidate(path)
      end

      # Ре-анкоринг под ТЕКУЩЕЕ содержимое (в памяти редактора — covers
      # и правки агента на диске после reload, и локальные правки).
      # Комментарий с совпадающим file_hash стоит на месте; с другим —
      # ищем anchor_text в новом тексте: нашли ОДИН раз → переезжает на
      # новые строки, нет/несколько → помечается устаревшим.
      # Возвращает число переехавших/устаревших (0 = без изменений).
      def sync(path : String, rope : Rope) : Int32
        text = rope.to_s
        current = Fnv.hex(text)
        last_line = {rope.line_count - 1, 0}.max
        moved = 0
        comments_for(path).each do |c|
          a0, a1 = c.line_range
          a0 = a0.clamp(0, last_line)
          a1 = a1.clamp(a0, last_line)
          if c.file_hash! == current
            if c.outdated? || a0 != c.line_start! || a1 != c.line_end!
              c.outdated = false
              c.line_start = a0.to_i64
              c.line_end = a1.to_i64
              c.save
              moved += 1
            end
            next
          end
          anchor = c.anchor_text!
          hits = occurrences(text, anchor)
          if hits.size == 1
            off = hits.first
            l0 = rope.line_of(off)
            l1 = rope.line_of({off + anchor.size - 1, off}.max)
            c.line_start = l0.to_i64
            c.line_end = l1.to_i64
            c.file_hash = current
            c.outdated = false
            c.save
            moved += 1
          elsif !c.outdated?
            c.outdated = true
            c.line_start = a0.to_i64
            c.line_end = a1.to_i64
            c.save
            moved += 1
          else
            c.line_start = a0.to_i64
            c.line_end = a1.to_i64
            c.save if c.changed?
          end
        end
        invalidate(path) if moved > 0
        moved
      end

      # Все вхождения подстроки (offset-ы начала; пустая needle → []).
      private def occurrences(text : String, needle : String) : Array(Int32)
        return [] of Int32 if needle.empty?
        hits = [] of Int32
        from = 0
        while (i = text.index(needle, from))
          hits << i
          from = i + 1
        end
        hits
      end

      # --- LLM-промпты ------------------------------------------------

      # Промпт по одному комментарию: файл, строки, код области,
      # текст замечания — готов к вставке в чат с агентом.
      def comment_prompt(c : ReviewComment, rel_path : String,
                         rope : Rope? = nil, lang : String? = nil) : String
        String.build do |io|
          io << "File: #{rel_path}\n"
          a0, a1 = c.line_range
          io << "Lines #{a0 + 1}–#{a1 + 1}\n"
          if rope && !c.outdated?
            last = {rope.line_count - 1, 0}.max
            io << "```#{lang}\n"
            a0.clamp(0, last).upto(a1.clamp(0, last)) do |li|
              io << rope.line_text(li) << '\n'
            end
            io << "```\n"
          end
          io << "Review comment: " << c.body!
        end
      end

      # Пофайловый отчёт: все комментарии одним промптом.
      def file_report_prompt(path : String, rel_path : String,
                             rope : Rope? = nil,
                             lang : String? = nil) : String
        comments = comments_for(path)
        return "" if comments.empty?
        String.build do |io|
          io << "Code review report — file #{rel_path} " \
                "(#{comments.size} comment(s))\n"
          comments.each_with_index do |c, i|
            io << "\n## Comment #{i + 1}\n"
            io << comment_prompt(c, rel_path, rope, lang)
            io << '\n'
          end
          io << "\nFix all comments listed above."
        end
      end
    end
  end
end
