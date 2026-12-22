# CLI: crystal run scripts/migrate.cr — применяет миграции ревью-БД
# (DATABASE_URL / KODKOD_REVIEW_DATA перекрывают путь по умолчанию)
# и обновляет db/schema.yml — вход codegen-а моделей.
require "../src/review/db"

applied = Kodkod::Review::DB.migrate(:up, dump: true)
puts applied.zero? ? "review db: уже актуальна" : "review db: применено миграций: #{applied}"
