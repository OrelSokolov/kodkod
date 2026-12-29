require "fileutils"
require "etc"

# kodkod builds on top of egui-cr as a (github) shard dependency. The
# native static library (sokol_app/gfx/gl + fontstash + nanosvg + pty
# shims) lives in the egui.cr checkout installed by shards — build it
# there if missing.
EGUI_DIR = File.expand_path(ENV.fetch("EGUI_DIR", File.expand_path("lib/egui-cr", __dir__)))
WINDOWS  = Gem.win_platform?
DARWIN   = RUBY_PLATFORM.include?("darwin")
NATIVE_LIB = WINDOWS ? "lib/egui_cr_sokol.lib" : "lib/libegui_cr_sokol.a"

# --- voice input native inputs (ext/) --------------------------------
#
# The mic-capture shim (rec_shim.c over the vendored miniaudio, ported
# from perevodilka) builds into a SHARED library dlopen'd at runtime
# (like libgigastt_ffi and libsqlite3 in src/voice/): plain
# `crystal spec`/`crystal build` never needs it at link time, and
# builds without it stay valid — voice input degrades gracefully.
EXT_DIR     = File.expand_path("ext", __dir__)
GIGASTT_DIR = File.expand_path(ENV.fetch("GIGASTT_DIR", "../gigastt"), __dir__)
REC_OBJ_EXT = WINDOWS ? ".obj" : ".o"
REC_SHARED  = File.join(EXT_DIR, WINDOWS ? "kodkod_rec.dll" : "libkodkod_rec.so")
REC_HEADERS = [File.join(EXT_DIR, "miniaudio", "miniaudio.h")]

# Run `script` (cl/lib) inside the MSVC x64 environment (the same
# helper as egui-cr's Rakefile — the shim must match Crystal's CRT).
def msvc(script)
  vswhere = "C:\\Program Files (x86)\\Microsoft Visual Studio\\Installer\\vswhere.exe"
  unless File.exist?(vswhere)
    raise "vswhere.exe not found — install Visual Studio 2022 (or its Build " \
          "Tools) with the \"Desktop development with C++\" workload"
  end
  vs = %x{"#{vswhere}" -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath}.strip
  raise "MSVC C++ tools not found (vswhere returned nothing)" if vs.empty?
  vcvars = File.join(vs, "VC", "Auxiliary", "Build", "vcvars64.bat")
  sh %Q{cmd /c ""#{vcvars}" >nul && #{script}"}
end

file File.join(EXT_DIR, "miniaudio_impl.c") => REC_HEADERS do
  File.write(File.join(EXT_DIR, "miniaudio_impl.c"),
    "#define MINIAUDIO_IMPLEMENTATION\n#include \"miniaudio.h\"\n")
end

%w[rec_shim miniaudio_impl].each do |src|
  obj = File.join(EXT_DIR, "#{src}#{REC_OBJ_EXT}")
  file obj => [File.join(EXT_DIR, "#{src}.c")] + REC_HEADERS do
    if WINDOWS
      # /experimental:c11atomics: rec_shim's <stdatomic.h> ring buffer
      # needs it — plain /std:c11 leaves MSVC's C11 atomics off
      # (vcruntime_c11_stdatomic.h #errors out).
      msvc("cl /nologo /O2 /MD /std:c11 /experimental:c11atomics /c " \
           "ext\\#{src}.c /Iext\\miniaudio /Fo#{obj.tr('/', '\\')}")
    else
      sh "cc -O2 -fPIC -I#{File.join(EXT_DIR, "miniaudio")} -c #{File.join(EXT_DIR, "#{src}.c")} -o #{obj}"
    end
  end
end

REC_OBJS = %w[rec_shim miniaudio_impl].map { |s| File.join(EXT_DIR, "#{s}#{REC_OBJ_EXT}") }
file REC_SHARED => REC_OBJS do
  if WINDOWS
    msvc("link /nologo /DLL /OUT:#{REC_SHARED.tr('/', '\\')} #{REC_OBJS.join(' ').tr('/', '\\')}")
  else
    # -lm & co: miniaudio needs sin/cos; the statically-linked Crystal
    # binary does not export libc symbols for a dlopen'd lib to bind
    # against, so the .so must carry its own DT_NEEDED for them.
    sh "cc -shared -o #{REC_SHARED} #{REC_OBJS.join(' ')} -lm -lpthread -ldl"
  end
end

desc "Build the mic-capture shim shared lib (ext/), and best-effort copy libgigastt_ffi.so into ext/"
task "build:rec" => [REC_SHARED] do
  ffi_src = File.join(GIGASTT_DIR, "target", "release",
                      WINDOWS ? "gigastt_ffi.dll" : "libgigastt_ffi.so")
  if File.exist?(ffi_src)
    FileUtils.cp(ffi_src, File.join(EXT_DIR, File.basename(ffi_src)))
  else
    puts "▶ libgigastt_ffi not found in #{GIGASTT_DIR} — voice STT will be unavailable (dlopen at runtime)"
  end
end


# --- vendored patches -------------------------------------------------
#
# The *.patch files at the repo root carry changes to shard checkouts
# in lib/ that upstream does not have yet. lib/ is gitignored — a
# fresh `shards install` (CI, a new clone) arrives WITHOUT them, so
# every build/spec task first runs deps:patch. Idempotent: a patch
# whose content is already in the checkout (applied earlier, or
# upstreamed since) is detected with `git apply --reverse --check`
# and skipped; one that no longer fits aborts loudly instead of
# silently producing the unpatched behavior.
#
# git apply must run from the repo root with --directory=lib/<shard>:
# inside the checkout subdirectory it silently ignores every target as
# "outside the current directory" (exit 0, nothing applied), and an
# ABSOLUTE --directory is rejected as an invalid path — the value has
# to be repo-root-relative.
PATCHES = {
  "egui-page-header-claim.patch"     => "lib/egui-cr",
  "highlight-cr-perf.patch"          => "lib/highlight_cr",
  "active-record-windows-usleep.patch" => "lib/active_record_cr",
}

desc "Apply the vendored lib/ patches (skips already-applied ones)"
task "deps:patch" do
  PATCHES.each do |patch, dir|
    full = File.expand_path(patch, __dir__)
    next unless File.exist?(full) # removed on purpose = upstreamed
    abort "shards install first — #{dir} is missing" unless
      File.directory?(File.expand_path(dir, __dir__))
    # Probe stderr is silenced: on an unpatched checkout the reverse
    # probe prints its own "patch does not apply" before the code
    # decides anything — noise on every fresh install.
    # --ignore-whitespace: a CRLF checkout (core.autocrlf on a Windows
    # host) must not turn the trailing CR of every line into a context
    # mismatch; the hunks' own text is what the probes are about.
    next if system("git", "apply", "--reverse", "--check", "--ignore-whitespace",
                   "--directory=#{dir}", full, chdir: __dir__,
                   err: File::NULL)
    if system("git", "apply", "--check", "--ignore-whitespace",
              "--directory=#{dir}", full, chdir: __dir__, err: File::NULL)
      system("git", "apply", "--ignore-whitespace", "--directory=#{dir}", full,
             chdir: __dir__) or abort("git apply #{patch} failed")
      puts "▶ applied #{patch} into #{dir}"
    else
      abort("#{patch} no longer fits the installed #{dir} — " \
            "upstream moved; rebase the patch")
    end
  end
end

# Review DB: the sqlite3 shard load-links sqlite3 (lib_sqlite3.cr:
# @[Link("sqlite3")], plus @[Link(dll: "sqlite3.dll")] on MSVC), but
# nothing on a stock Windows box carries sqlite3.lib — the final
# crystal build dies with "Cannot locate the .lib files" without it.
# scripts/fetch_sqlite3.bat pulls the pinned prebuilt DLL + .def from
# sqlite.org into ext/; lib.exe turns the .def into the import lib
# (needs the MSVC env — hence the msvc() wrapper). Unix/macOS link the
# system libsqlite3 and never run this.
SQLITE3_DLL = File.join(EXT_DIR, "sqlite3.dll")
SQLITE3_DEF = File.join(EXT_DIR, "sqlite3.def")
SQLITE3_LIB = File.join(EXT_DIR, "sqlite3.lib")

if WINDOWS
  # One download yields both files (the zip carries sqlite3.dll and
  # sqlite3.def together), so the fetch hangs on the .def and the .dll
  # rides on it. Rake refuses a prerequisite that has neither a task
  # nor a file on disk ("Don't know how to build task") — i.e. every
  # fresh clone, which is what CI is.
  file SQLITE3_DEF do
    sh "scripts\\fetch_sqlite3.bat"
  end
  file SQLITE3_DLL => SQLITE3_DEF
  file SQLITE3_LIB => [SQLITE3_DLL, SQLITE3_DEF] do
    msvc("lib /nologo /def:ext\\sqlite3.def /machine:x64 /out:ext\\sqlite3.lib")
  end
end

desc "Fetch sqlite3.dll + generate its import lib for the Windows link (no-op elsewhere)"
task "build:sqlite3" => (WINDOWS ? [SQLITE3_DLL, SQLITE3_LIB] : [])

# Load-time DLLs of the Windows binary, copied next to the exe so dev
# runs and the build/bin artifacts are self-contained. freetype is
# load-linked by egui-cr, but its @[Link] carries no dll: annotation,
# so crystal's copy_dlls cannot see it (the egui-cr fetch script drops
# the DLL into egui-cr's own bin/); sqlite3.dll is placed by copy_dlls
# too (CRYSTAL_LIBRARY_PATH in build_app) — mirrored here from the
# source of truth; kodkod_rec.dll is dlopen'd at runtime (Voice::Dl
# looks in the executable's directory first).
def copy_windows_runtime_dlls(dest)
  {
    File.join(EGUI_DIR, "bin", "freetype.dll") => "freetype.dll",
    SQLITE3_DLL                                => "sqlite3.dll",
    File.join(EXT_DIR, "kodkod_rec.dll")       => "kodkod_rec.dll"
  }.each do |src, name|
    FileUtils.cp(src, File.join(dest, name)) if File.exist?(src)
  end
end

desc "Ensure the egui-cr native library exists (runs its build:native once)"
task "build:native" do
  lib = File.join(EGUI_DIR, NATIVE_LIB)
  next if File.exist?(lib)
  puts "▶ native lib missing — building in #{EGUI_DIR}"
  system("rake", "build:native", chdir: EGUI_DIR) or
    abort("rake build:native failed in #{EGUI_DIR}")
end

def link_flags
  libdir = File.join(EGUI_DIR, "lib")
  flag = WINDOWS ? "/LIBPATH:#{libdir}" : "-L#{libdir}"
  # ext/: the fetched sqlite3 import lib (build:sqlite3). The MSVC
  # loader searches the /LIBPATHs + LIB for <name>.lib — freetype.lib
  # resolves via egui-cr's fetch into its lib/, sqlite3.lib needs this.
  flag = "#{flag} /LIBPATH:#{EXT_DIR}" if WINDOWS
  if DARWIN
    ft_libs = %x{pkg-config --libs-only-L freetype2 2>/dev/null}.strip
    ft_libs = "-L/opt/homebrew/lib" if ft_libs.empty?
    # AVFoundation/CoreMedia/CoreVideo: the sokol shim's camera + mic
    # sections reference them; IOKit — the WakeLock IOPMAssertion* calls.
    # Without the frameworks the final link dies on undefined symbols.
    # libpq: active_record_cr тянет pg-шард; homebrew ставит libpq в
    # versioned-каталог, не видимый линкеру по умолчанию.
    pq_libs = Dir["/opt/homebrew/opt/postgresql*/lib"].map { |d| "-L#{d}" }
    pq_libs << "-L/usr/local/opt/libpq/lib" if File.directory?("/usr/local/opt/libpq/lib")
    pq_libs = ["-L/opt/homebrew/lib/postgresql@18"] if pq_libs.empty?
    # Metal, не OpenGL: egui-cr на macOS теперь собирает sokol-шим с
    # бэкендом Metal по умолчанию (см. METAL.md) — линковка требует
    # -framework Metal (CAMetalLayer — QuartzCore, zero-copy видео —
    # CoreVideo).
    flag = "#{flag} #{ft_libs} #{pq_libs.join(" ")} -framework Cocoa -framework Metal " \
           "-framework QuartzCore -framework AVFoundation " \
           "-framework CoreMedia -framework CoreVideo -framework IOKit"
  elsif !WINDOWS
    # Crystal emits the @[Link] libs (-lGL -lX11 …) BEFORE -legui_cr_sokol,
    # and GNU ld is order-sensitive — the sokol shim's GL/X11 references
    # go unresolved (mold/lld tolerate it, CI's plain ld does not). Pass
    # the archive explicitly: it lands ahead of the whole -l group, and
    # the later -legui_cr_sokol rescans it to nothing.
    flag = "#{flag} #{File.join(EGUI_DIR, NATIVE_LIB)}"
  end
  flag
end

# Real ImageMagick detection: IM7 ships `magick`, legacy 6.x only ships
# `convert` — whose version banner must actually say "ImageMagick" before
# the command is trusted (a same-named foreign binary proves nothing).
# The PATH scan is pure Ruby: `command -v` is a POSIX builtin and would
# be a cmd.exe syntax error on Windows hosts.
def imagemagick_command
  @imagemagick_command ||= ["magick", "convert"].find do |cmd|
    exe = Gem.win_platform? ? "#{cmd}.exe" : cmd
    on_path = ENV["PATH"].split(File::PATH_SEPARATOR).any? do |dir|
      File.executable?(File.join(dir, exe))
    end
    on_path && %x{#{cmd} -version 2>&1}.to_s.scrub.match?(/ImageMagick/)
  end
end

# Render the SVG source once at a fixed density (4x the 96dpi natural
# size) so downscaling to the target sizes keeps crisp edges.
SVG_SOURCE = "assets/kodkod.svg"
SVG_RENDER = ["-background", "none", "-density", "384", SVG_SOURCE,
              "-gravity", "center"]

desc "Regenerate assets/kodkod.png and assets/kodkod.ico from the SVG source"
task :icons do
  magick = imagemagick_command
  abort "ImageMagick (magick/convert) is required to regenerate icons." unless magick
  abort "Source icon not found: #{SVG_SOURCE}" unless File.exist?(SVG_SOURCE)

  FileUtils.mkdir_p("assets")
  # Square raster icon (transparent padding keeps the 320:259 art ratio).
  sh "#{magick} #{SVG_RENDER.join(' ')} -resize 512x512 -extent 512x512 PNG32:assets/kodkod.png"
  # Multi-resolution Windows icon from the same render.
  sh "#{magick} #{SVG_RENDER.join(' ')} -resize 256x256 -extent 256x256 " \
     "-define icon:auto-resize=256,128,64,48,32,16 ICO:assets/kodkod.ico"

  # Window/caption icon rasters (straight RGBA8, 64×64): the art is
  # monochrome, baked in two tints — the caption slot follows the
  # theme (near-white art on the dark chrome and vice versa, see
  # KodkodApp#update); -colorize recolors the RGB channels while the
  # antialiased alpha edges stay as baked. Double quotes: single
  # quotes are not shell syntax on cmd.exe and magick would read
  # '#202020' as a filename.
  { "dark" => "#202020", "light" => "#E8E8E8" }.each do |tint, hex|
    sh "#{magick} #{SVG_RENDER.join(' ')} -resize 64x64 -extent 64x64 " \
       "-fill \"#{hex}\" -channel RGB -colorize 100 RGBA:assets/icon_#{tint}.rgba"
  end

  # The packaging icons (crosspack picks the .ico up as the MSI
  # Add/Remove-Programs icon — the sibling of package.icon).
  FileUtils.mkdir_p("build")
  FileUtils.cp("assets/kodkod.png", "build/appicon.png")
  FileUtils.cp("assets/kodkod.ico", "build/appicon.ico")
end

# Everything the crosspack matrix step needs in build/bin: the
# release binary (named per host) — the fans-out into builds/ is
# crosspack's business (see crosspack.yml).
def build_artifacts
  Rake::Task["icons"].invoke
  Rake::Task["build:release"].invoke
  FileUtils.mkdir_p("build/bin")
  exe = WINDOWS ? "kodkod.exe" : "kodkod"
  # crystal build -o bin/kodkod yields bin/kodkod.exe on Windows.
  src = WINDOWS ? %w[kodkod.exe kodkod].map { |n| "bin/#{n}" }
                           .find { |p| File.exist?(p) } : "bin/kodkod"
  src or abort("build produced no binary in bin/")
  FileUtils.cp(src, "build/bin/#{exe}")
  # The exe alone cannot start: the load-time DLLs ride along in
  # build/bin — the zip step packs build/bin/* and the MSI payload
  # lists them (see crosspack.yml payload).
  copy_windows_runtime_dlls("build/bin") if WINDOWS
end

namespace :artifacts do
  desc "Build all linux/amd64 artifacts into build/bin (release kodkod)"
  task :linux do
    build_artifacts
  end

  desc "Build all windows/amd64 artifacts into build/bin (release kodkod)"
  task :windows do
    build_artifacts
  end

  desc "Build all darwin/arm64 artifacts into build/bin (release kodkod)"
  task :macos do
    build_artifacts
  end
end

def build_app(opt_flags, label)
  FileUtils.mkdir_p("bin")
  # crystal's copy_dlls resolves each @[Link(dll:)] (sqlite3.dll — see
  # each_dll_path in the compiler's codegen/link.cr) against
  # CRYSTAL_LIBRARY_PATH, the compiler dir and PATH; ext/ is none of
  # them by default. Exporting it keeps the compiler from warning and
  # drops sqlite3.dll next to bin/kodkod.exe for dev runs. But the
  # variable REPLACES the compiler's own lib dir (CrystalLibraryPath:
  # `ENV["CRYSTAL_LIBRARY_PATH"] || Config.library_path` — gc.lib,
  # pcre2-8.lib, yaml.lib and iconv.lib live there, and the link dies
  # with "Cannot locate the .lib files" without them) while being a
  # ;-separated list: ext/ goes in front of whatever `crystal env`
  # resolves as the default.
  if WINDOWS
    base = %x{crystal env CRYSTAL_LIBRARY_PATH}.strip.split(File::PATH_SEPARATOR)
    ENV["CRYSTAL_LIBRARY_PATH"] = ([EXT_DIR] + base).reject(&:empty?).uniq.join(File::PATH_SEPARATOR)
  end
  puts "▶ crystal build kodkod (#{label})"
  cmd = "crystal build src/kodkod.cr -o bin/kodkod #{opt_flags}--link-flags \"#{link_flags}\""
  system(cmd) or abort("build failed")
  copy_windows_runtime_dlls("bin") if WINDOWS
end

desc "Build bin/kodkod without --release (fast iteration; OPT=-O3 for optimized)"
task "build:dev" => ["deps:patch", "build:native", "build:rec", "build:sqlite3"] do
  opt = ENV.fetch("OPT", "").strip
  build_app(opt.empty? ? "" : "#{opt} ", opt.empty? ? "dev" : "dev #{opt}")
end

desc "Build bin/kodkod with --release (shipped binary)"
task "build:release" => ["deps:patch", "build:native", "build:rec", "build:sqlite3"] do
  build_app("--release ", "release")
end

desc "Migrate the review DB (DATABASE_URL / KODKOD_REVIEW_DATA override) and refresh db/schema.yml"
task "db:migrate" do
  sh "crystal run scripts/migrate.cr"
end

desc "Run the spec suite (headless — no GPU needed). Passes the libpq -L flags active_record_cr needs (plain `crystal spec` lacks them on macOS)"
task :spec => ["deps:patch", "build:sqlite3"] do
  flags = ""
  if DARWIN
    pq = Dir["/opt/homebrew/opt/postgresql*/lib"].map { |d| "-L#{d}" }
    pq << "-L/usr/local/opt/libpq/lib" if File.directory?("/usr/local/opt/libpq/lib")
    flags = pq.join(" ")
  end
  sh "crystal spec #{flags.empty? ? "" : %(--link-flags "#{flags}")}"
end

task default: ["build:dev"]
