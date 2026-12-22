# kodkod review — AR-модель комментария ревью. Атрибуты генерируются
# из db/schema.yml ({{ run }} в active_record_cr, см. src/review/db.cr).
#
# Диапазон строк line_start..line_end — 0-based, включительно; в одной
# области файла (пересекающиеся диапазоны) не может быть двух
# комментариев — сервис это гарантирует. anchor_text — текст диапазона
# на момент сохранения: ре-анкоринг после изменения файла ищет его в
# новом содержимом (см. Service#sync).

require "active_record_cr"

class ReviewComment < ActiveRecord::Base
  validates :file_path, presence: true
  validates :body, presence: true

  # Колонки NOT NULL c дефолтами — bang-геттеры шарда всегда на месте
  # (nil бывает только у несохранённой записи, которую UI не строит).

  # {start, end} диапазон строк (0-based, включительно).
  def line_range : {Int32, Int32}
    {line_start!.to_i32, line_end!.to_i32}
  end

  # Пересекается ли диапазон с [b0, b1] (включительно; соседние
  # диапазоны НЕ пересекаются: 5..5 и 6..6 — разные области).
  def overlaps?(b0 : Int32, b1 : Int32) : Bool
    line_start! <= b1 && b0 <= line_end!
  end
end
