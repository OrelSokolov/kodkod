@echo off
setlocal
rem Fetch the SQLite3 DLL for the Windows (MSVC) build and leave a .def
rem for the import-library generation (the Rakefile runs
rem `lib /def:ext\sqlite3.def` inside the MSVC environment).
rem
rem Source: the official sqlite.org prebuilt x64 DLL (sqlite.org ships
rem immutable per-version archives; the SHA256 below was taken from the
rem downloaded zip). sqlite.org publishes SHA3-256 hashes; certutil has
rem no SHA3, so the pinned hashes here are plain SHA256. The DLL goes to
rem ext\sqlite3.dll (next to the other dlopen'd voice libs, and on the
rem /LIBPATH + CRYSTAL_LIBRARY_PATH the build uses), the .def to
rem ext\sqlite3.def for lib.exe. Both files are gitignored; reruns are
rem no-ops.
rem
rem NOTE: does NOT need the MSVC environment (curl/tar/certutil only) -
rem the .lib generation is a separate msvc() step in the Rakefile.

set "VER=3550000"
set "SQLITE_VERSION=3.55.0"
set "URL=https://www.sqlite.org/2026/sqlite-dll-win-x64-%VER%.zip"
set "ZIP_SHA256=7A33322371A02704554EACE07EEB93D05F424533BD58CA4208C982D944E5E046"
set "DLL_SHA256=1F6993A4EB45403B6BF7145A1F08193634AEA21B69B84EE8CE5CE2861E7AC94D"
set "DEF_SHA256=4FD9C79CE52498BC69A2C588680888ECE2DFF33D47A949416DA34148C660B6B5"

rem project root = parent of this script's directory
cd /d "%~dp0.."

if exist "ext\sqlite3.dll" if exist "ext\sqlite3.def" (
  echo sqlite3 %SQLITE_VERSION% already present, nothing to do
  exit /b 0
)

where curl >nul 2>nul
if errorlevel 1 (
  echo error: curl not found - needs Windows 10+ 1>&2
  exit /b 1
)
where tar >nul 2>nul
if errorlevel 1 (
  echo error: tar not found - needs Windows 10+ 1>&2
  exit /b 1
)

if not exist ext mkdir ext

echo fetching sqlite3 %SQLITE_VERSION% x64 dll ...
set "ZIP=%TEMP%\sqlite-dll-win-x64-%VER%.zip"
curl -fsSL -o "%ZIP%" "%URL%" || goto :fail

call :check "%ZIP%" %ZIP_SHA256% || goto :fail

rem bsdtar auto-detects the zip; sqlite3.dll + sqlite3.def land in ext\
tar -xf "%ZIP%" -C ext || goto :fail
del "%ZIP%" >nul 2>nul

call :check "ext\sqlite3.dll" %DLL_SHA256% || goto :fail
call :check "ext\sqlite3.def" %DEF_SHA256% || goto :fail

echo sqlite3 %SQLITE_VERSION%: ext\sqlite3.dll + ext\sqlite3.def ready
exit /b 0

:check
rem %1 = file, %2 = expected sha256 (certutil ships with Windows)
set "GOT="
for /f "skip=1 tokens=1" %%h in ('certutil -hashfile "%~1" SHA256') do (
  if not defined GOT set "GOT=%%h"
)
if /i not "%GOT%"=="%~2" (
  echo error: sha256 mismatch for %~1 1>&2
  exit /b 1
)
exit /b 0

:fail
echo error: download failed 1>&2
exit /b 1
