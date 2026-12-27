# kodkod review — подключение к БД через active_record.cr (SQLite по
# умолчанию, DATABASE_URL переключает на PostgreSQL). Миграции —
# конвенция Rails: db/migrate/NNNNNNNNNNNNNN_name.cr подхватывается
# автоматически на этапе компиляции; применяются недостающие при
# старте приложения (повторный запуск ничего не делает).
#
# db/schema.yml — вход codegen-а моделей ({{ run(...) }} в
# active_record_cr читает его при сборке): обновляется мигратором
# только при `crystal run scripts/migrate.cr` (dev-флоу), runtime
# никогда ничего не дампит.

require "active_record_cr"
require "egui-cr/egui"
require "file_utils"
require "../../db/migrate/*"

module Kodkod
  module Review
    module DB
      # Конвенция Rails: db/migrate/NNNNNNNNNNNNNN_name.cr подхватывается
      # автоматически — версия из числового префикса имени файла, класс
      # из CamelCase остатка (файл объявляет класс сам). Новый файл
      # достаточно положить в папку — руками ничего не регистрировать.
      MIGRATIONS = build_migrations

      # Листинг — через `run`-скрипт (scripts/list_migrations.cr), не через
      # shell-`ls`: сборка не должна зависеть от shell хоста (на Windows
      # ls нет); ведущая точка — путь относительно этого файла.
      private def self.build_migrations : Array(ActiveRecord::Migration)
        list = [] of ActiveRecord::Migration
        {% begin %}
          {% versions = [] of Nil %}
          {% for file in run("./../../scripts/list_migrations.cr").lines %}
            {% raise "db/migrate/#{file}: ожидался файл NNNNNNNNNNNNNNN_name.cr" unless file.ends_with?(".cr") %}
            {% parts = file.split(".")[0].split("_") %}
            {% raise "db/migrate/#{file}: имя файла должно быть NNNNNNNNNNNNNNN_name" unless parts.size > 1 %}
            {% raise "db/migrate/#{file}: префикс имени не число: #{parts[0]}" unless parts[0] =~ /^\d+$/ %}
            {% raise "db/migrate/#{file}: версия #{parts[0]} уже занята другим файлом" if versions.includes?(parts[0]) %}
            {% versions << parts[0] %}
            list << {{ parts[1..].map(&.capitalize).join("").id }}.new(version: {{ parts[0].id }}_i64)
          {% end %}
        {% end %}
        list
      end

      # Каталог данных ревью (KODKOD_REVIEW_DATA перекрывает — спеки и
      # dev-запуски не трогают пользовательский каталог).
      def self.data_dir : String
        ENV["KODKOD_REVIEW_DATA"]? ||
          File.join(Egui::SystemPorts::UserDirs.data, "kodkod", "review")
      end

      def self.url : String
        ENV["DATABASE_URL"]? ||
          "sqlite3://#{File.join(data_dir, "review.sqlite3")}"
      end

      def self.connect! : Nil
        if url.starts_with?("sqlite3://")
          FileUtils.mkdir_p(File.dirname(url.sub("sqlite3://", "")))
        end
        ActiveRecord::Base.establish_connection(url)
      end

      # Применяет недостающие миграции; возвращает число применённых
      # (0 = база уже актуальна). `dump: true` обновляет db/schema.yml
      # (вход codegen-а моделей — только dev-скрипт, не runtime).
      def self.migrate(direction : Symbol = :up, dump : Bool = false) : Int32
        connect!
        before = count_versions
        ActiveRecord::Migrator.new(direction, MIGRATIONS).migrate
        after = count_versions
        applied = direction == :up ? (after - before) : (before - after)
        dump_schema if dump && applied > 0
        applied
      end

      def self.dump_schema : Nil
        FileUtils.mkdir_p("db")
        path = File.join("db", "schema.yml")
        ActiveRecord::SchemaDumper.dump_to_file(path)
        puts "kodkod review: dumped #{path} (model codegen input)"
      end

      private def self.count_versions : Int32
        v = ActiveRecord::Base.connection.query_one?(
          %(SELECT COUNT(*) FROM "schema_migrations"), as: Int64)
        v.try(&.to_i) || 0
      rescue ex
        0 # таблицы ещё нет — база свежая
      end
    end
  end
end
