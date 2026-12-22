# Ревью-комментарии: один автор, комментарий к диапазону строк файла.
# file_hash — FNV-1a 64 (hex) содержимого файла на момент сохранения
# комментария; при несовпадении ре-анкорим по anchor_text (текст
# диапазона), не нашли — помечаем устаревшим (outdated). Диапазоны
# строк 0-based включительно; пересечение диапазонов запрещено
# (проверяется сервисом, уникального индекса не хватает для этого).
class CreateReviewComments < ActiveRecord::Migration
  def change
    create_table :review_comments do |t|
      t.string :file_path, null: false
      t.string :file_hash, null: false, default: ""
      t.integer :line_start, null: false, default: 0
      t.integer :line_end, null: false, default: 0
      t.text :anchor_text, null: false, default: ""
      t.text :body, null: false, default: ""
      t.boolean :outdated, null: false, default: false
      t.timestamps
    end
    add_index :review_comments, :file_path
  end
end
