# Shared single schema source of truth for chirps_axum_dsl (SQLite WAL & MySQL 8.4).
# Parsed statically via Prism by AxumDsl::Db::SchemaRb — never evaluated as Ruby.

ActiveRecord::Schema[8.1].define(version: 1) do
  create_table "authors", id: :bigint, force: :cascade do |t|
    t.string "username", limit: 255, null: false
    t.string "created_at", limit: 32, null: false
    t.string "updated_at", limit: 32, null: false
  end

  create_table "chirps", id: :bigint, force: :cascade do |t|
    t.text "text", null: false
    t.bigint "author_id", null: false
    t.string "created_at", limit: 32, null: false
    t.string "updated_at", limit: 32, null: false
    t.index ["author_id"], name: "index_chirps_on_author_id"
  end

  add_foreign_key "chirps", "authors"
end
