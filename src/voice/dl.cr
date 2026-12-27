# kodkod voice — dlopen helper: the voice subsystem's native libraries
# (libgigastt_ffi for STT, libsqlite3 for the recording queue) load at
# RUNTIME, never at link time, so builds without them stay valid and
# the Voice page degrades to "unavailable" instead of failing to boot.
#
# Search order (first hit wins): explicit ENV override, the directory
# holding the running binary ($ORIGIN — portable installs keep the lib
# next to kodkod), the repo's ext/ (dev builds), then the bare soname
# through the system loader (LD_LIBRARY_PATH / default paths).
#
# Windows has no dlfcn: LoadLibraryExW/GetProcAddress carry the same
# contract (the voice libs are plain cdecl DLLs). The W entry point is
# mandatory: the A one takes an ANSI path, and a UTF-8 profile dir
# (C:\Users\<non-ascii>\...) under a legacy code page resolves to
# nothing — both for explicit paths and for the bare-soname search,
# whose "application directory" is derived through the ANSI API too.

{% if flag?(:windows) %}
  lib LibDl
    fun load_library = LoadLibraryExW(file_name : UInt16*, h_file : Void*, flags : UInt32) : Void*
    fun get_proc_address = GetProcAddress(h_module : Void*, proc_name : UInt8*) : Void*
  end
{% else %}
  lib LibDl
    fun dlopen = dlopen(filename : UInt8*, flag : Int32) : Void*
    fun dlsym = dlsym(handle : Void*, symbol : UInt8*) : Void*
    fun dlerror = dlerror : UInt8*
  end
{% end %}

module Kodkod
  module Voice
    module Dl
      RTLD_NOW   = 2
      RTLD_LOCAL = 0

      # Candidate absolute paths for `soname` (nil entries skipped).
      def self.candidates(soname : String) : Array(String)
        [ENV["KODKOD_VOICE_#{soname.gsub(/[^A-Za-z0-9]/, "_").upcase}"]?,
         exe_dir.try { |d| File.join(d, soname) },
         dev_ext(soname)].compact
      end

      private def self.exe_dir : String?
        (exe = Process.executable_path) ? File.dirname(exe) : nil
      rescue
        nil
      end

      # The dev layout: kodkod repo checkout with ext/ beside src/.
      private def self.dev_ext(soname : String) : String?
        here = File.dirname(File.dirname(__DIR__)) # src/voice → repo
        path = File.join(here, "ext", soname)
        File.exists?(path) ? path : nil
      end

      # Open the library: explicit candidates first, then the bare
      # soname via the system search. nil when nothing loads.
      def self.open(sonames : Array(String)) : Void*?
        sonames.each do |soname|
          candidates(soname).each do |path|
            next unless path && File.exists?(path)
            if (h = raw_open(path))
              return h
            end
          end
          if (h = raw_open(soname))
            return h
          end
        end
        nil
      end

      private def self.raw_open(path : String) : Void*?
        {% if flag?(:windows) %}
          handle = LibDl.load_library(Crystal::System.to_wstr(path), nil, 0_u32)
          handle.null? ? nil : handle
        {% else %}
          LibDl.dlerror # clear the sticky error
          handle = LibDl.dlopen(path.to_unsafe, RTLD_NOW | RTLD_LOCAL)
          if handle.null?
            LibDl.dlerror
            nil
          else
            handle
          end
        {% end %}
      end

      # Look up a symbol; nil when absent. The handle stays owned by
      # the caller (never dlclose'd — the libs live for the process
      # lifetime).
      def self.sym(handle : Void*, name : String) : Void*?
        ptr = {% if flag?(:windows) %}
                LibDl.get_proc_address(handle, name.to_unsafe)
              {% else %}
                LibDl.dlsym(handle, name.to_unsafe)
              {% end %}
        ptr.null? ? nil : ptr
      end
    end
  end
end
