# Замер скорости подсветки синтаксиса (Kodkod::Syntax — порт highlight.js).
#
#   crystal build --release -o .build/bench_syntax bench_syntax.cr
#   .build/bench_syntax ~/quick-sync/src/ui/app.cr
#   .build/bench_syntax ~/quick-sync/src/ui/app.cr --loop 10   # для sample(1)
#
# Печатает: компиляцию грамматики, время подсветки полного файла,
# масштабирование (1x/2x/4x — проверка на квадратичную сложность)
# и число токенов.

require "highlight_cr"
require "./src/syntax"

def measure(label, &)
  t0 = Time.monotonic
  result = yield
  t1 = Time.monotonic
  {label, (t1 - t0).total_milliseconds, result}
end

file = ARGV[0]? || "/Users/oleg/quick-sync/src/ui/app.cr"
code = File.read(file)
lines = code.count('\n') + 1
puts "file: #{file}"
puts "size: #{code.bytesize} bytes, #{lines} lines"

# 1) разовая компиляция грамматики crystal
_, ms, _ = measure("compile") { Kodkod::Syntax.ensure_compiled("crystal") }
puts sprintf("compile grammar:  %8.1f ms", ms)

# 2) подсветка полного файла — 3 прогона, мин/медиана
runs = [] of Float64
tokens = 0
3.times do
  _, ms, tok = measure("highlight") { Kodkod::Syntax.highlight(code, "crystal") }
  runs << ms
  tokens = tok.try(&.size) || 0
end
runs.sort!
puts sprintf("highlight 1x:     %8.1f ms (median), %8.1f ms (min), tokens: %d",
  runs[1], runs[0], tokens)
puts sprintf("                 throughput: %.1f MB/s, %.0f k lines/s",
  code.bytesize / runs[1] / 1000.0, (lines / 1000.0) / (runs[1] / 1000.0))

# 3) масштабирование: дублируем файл 2x и 4x
[2, 4].each do |mult|
  big = ([code] of String).concat(Array.new(mult - 1) { code }).join('\n')
  runs_m = [] of Float64
  3.times do
    _, ms, _ = measure("highlight") { Kodkod::Syntax.highlight(big, "crystal") }
    runs_m << ms
  end
  runs_m.sort!
  puts sprintf("highlight %dx:     %8.1f ms (median) — %d lines, рост x%.2f при росте ввода x%d",
    mult, runs_m[1], lines * mult, runs_m[1] / runs[1], mult)
end

# 4) режим для профилировщика: крутить подсветку N секунд
if loop_s = (ARGV.find { |a| a.starts_with?("--loop=") }.try &.sub("--loop=", "").to_f64)
  puts "looping #{loop_s}s for profiler..."
  t_end = Time.monotonic + loop_s.seconds
  n = 0
  while Time.monotonic < t_end
    Kodkod::Syntax.highlight(code, "crystal")
    n += 1
  end
  puts "loop done: #{n} runs"
end
