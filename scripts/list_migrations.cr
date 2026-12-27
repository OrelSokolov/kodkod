# Compile-time listing for src/review/db.cr (`{{ run }}`): prints the
# migration file names, one per line. A script instead of a shell `ls` in
# the macro: the migration glob must not depend on the build host's shell
# (Windows has no ls), and `run` with a leading-dot path resolves relative
# to the requiring file on every platform.

# __DIR__ is relative when the script is run by hand from the project
# root (`crystal scripts/list_migrations.cr`) and absolute under the
# compiler's `run` — expand it first either way.
dir = File.expand_path("../db/migrate", File.expand_path(__DIR__))
Dir.children(dir)
  .select(&.ends_with?(".cr"))
  .sort!
  .each { |name| puts name }
