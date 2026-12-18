# Микро-тест: какой способ вызова Regex#match избегает UTF-валидации
# (валидация видна как ~10x замедление на большом субъекте).

require "highlight_cr"

subject = ("x = \"hello world\" # комментарий\n" * 7000) # ~200 КБ
src = "\"|'|#|\\b(end|def|class)\\b"                      # типичный endRe

re_jit = Regex.new(Highlight::JSRegex.translate(src),
  Regex::Options::MULTILINE | Regex::Options::MATCH_INVALID_UTF)

def bench(label, n, &)
  # прогрев
  10.times { yield }
  t0 = Time.monotonic
  r = nil
  n.times { r = yield }
  dt = (Time.monotonic - t0).total_milliseconds
  puts sprintf("%-46s %10.2f ms  (%s)", "#{label}:", dt, r.inspect[0, 40])
end

N = 2_000
bench "match(), MULTILINE|MATCH_INVALID_UTF", N do
  re_jit.match(subject)
end
bench "match(options: ANCHORED)", N do
  re_jit.match(subject, options: Regex::MatchOptions::ANCHORED)
end
bench "match(options: NO_UTF_CHECK)", N do
  re_jit.match(subject, options: Regex::MatchOptions::NO_UTF_CHECK)
end

re_plain = Regex.new(Highlight::JSRegex.translate(src), Regex::Options::MULTILINE)
bench "match() без MATCH_INVALID_UTF (как до фикса)", N do
  re_plain.match(subject)
end
