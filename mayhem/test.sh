#!/usr/bin/env bash
#
# mayhem/test.sh — known-answer tests for Wine's native host tools (built by mayhem/build.sh with
# the project's normal flags into mayhem/out/test/). Each case runs a tool on a committed input and
# asserts its exact output: demangled names, PE export table, generated header defines, the exact
# .res bytes, a generated typelib's structure. Emits a CTRF report; exit non-zero iff a case fails.
set -uo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
: "${MAYHEM_JOBS:=$(nproc)}"   # build parallelism; env-overridable, falls back to nproc (use -j"$MAYHEM_JOBS")
cd "$SRC"

# emit_ctrf <tool> <passed> <failed> [skipped] [pending] [other]
# Writes a CTRF report (file + stdout `CTRF {...}` marker) and returns non-zero iff failed>0.
emit_ctrf() {
  local tool="$1" passed="$2" failed="$3" skipped="${4:-0}" pending="${5:-0}" other="${6:-0}"
  local tests=$(( passed + failed + skipped + pending + other ))
  cat > "${CTRF_REPORT:-$SRC/ctrf-report.json}" <<JSON
{
  "results": {
    "tool": { "name": "$tool" },
    "summary": {
      "tests": $tests,
      "passed": $passed,
      "failed": $failed,
      "pending": $pending,
      "skipped": $skipped,
      "other": $other
    }
  }
}
JSON
  printf 'CTRF {"results":{"tool":{"name":"%s"},"summary":{"tests":%d,"passed":%d,"failed":%d,"pending":%d,"skipped":%d,"other":%d}}}\n' \
    "$tool" "$tests" "$passed" "$failed" "$pending" "$skipped" "$other"
  [ "$failed" -eq 0 ]
}

T="$SRC/mayhem/out/test"
M="$SRC/mayhem"
for b in winedump widl wrc wmc winebuild; do
  [ -x "$T/$b" ] || { echo "missing $T/$b — mayhem/build.sh did not build it" >&2; # winebuild: .spec parser, .def writer (exact export ordinals) and the spec32 assembly writer
cp "$M/winebuild/testsuite/comctl32.spec" input.spec
"$T/winebuild" --def -E input.spec -o out.def > /dev/null 2>&1
check winebuild-def-ordinal has out.def 'DPA_LoadStream @9 NONAME'
"$T/winebuild" --dll -E input.spec -o out.s > /dev/null 2>&1
check winebuild-spec32-export has out.s '.string "MakeDragList"'

emit_ctrf wine-tools 0 1; exit 1; }
done
W=$(mktemp -d "${TMPDIR:-/tmp}/winetest.XXXXXX"); trap 'rm -rf "$W"' EXIT
cd "$W"
passed=0 failed=0
check() {  # check <name> <command...>: the command must succeed
  local name=$1; shift
  if "$@" >/dev/null 2>&1; then passed=$((passed + 1)); echo "PASS $name"
  else failed=$((failed + 1)); echo "FAIL $name"; fi
}
eq() { [ "$1" = "$2" ]; }
has() { grep -qF -- "$2" "$1"; }

# winedump sym: MSVC C++ demangler (msmangle.c)
check demangle-simple eq "$("$T/winedump" sym '?foo@@YAHH@Z' 2>/dev/null)" 'int __cdecl foo(int)'
check demangle-template eq "$("$T/winedump" sym '?g@@YA?AV?$vec@M@std@@AAV12@P6AHH@Z@Z' 2>/dev/null)" \
  'class std::vec<float> __cdecl g(class std::vec<float> &,int (__cdecl*)(int))'
check demangle-static-member eq "$("$T/winedump" sym '?make@K@ns@@SAPEAU12@PEBD@Z' 2>/dev/null)" \
  'public: static struct ns::K * __ptr64 __cdecl ns::K::make(char const * __ptr64)'

# winedump dump: PE header + export table of a committed 64-bit DLL
"$T/winedump" dump -C -x "$M/winedump/testsuite/pe64.dll" > pe.txt 2>&1
check pe-machine has pe.txt 'Machine:                      8664 (AMD64)'
check pe-export-add has pe.txt '00001000     1  add'
check pe-export-getx has pe.txt '00001010     2  getx'

# wmc: message compiler header + binary message table
cp "$M/wmc/testsuite/mferror.mc" input.mc
"$T/wmc" -o out.rc input.mc > /dev/null 2>&1
check wmc-define has input.h "$(printf '#define MF_E_PLATFORM_NOT_INITIALIZED\t0xc00d36b0L')"
check wmc-msgtable-blocks eq "$(od -An -tx4 -N4 msg00001.bin 2>/dev/null | tr -d ' ')" 0000001c

# wrc: resource compiler, exact .res bytes for a committed .rc (strings, menu, accelerators, dialog,
# rcdata, versioninfo)
cp "$M/wrc/testsuite/full.rc" input.rc
"$T/wrc" -o out.res input.rc > /dev/null 2>&1
check wrc-res-bytes eq "$(sha256sum out.res 2>/dev/null | cut -d' ' -f1)" \
  52ecb0f3410138332e29a42809b2f868d8f5ce94b3aa227387c7bffe74b5ab64

# widl: header generation and MSFT typelib generation (read back with winedump)
cp "$M/widl/testsuite/unknwn.idl" unknwn.idl
"$T/widl" -h unknwn.idl > /dev/null 2>&1
check widl-header-guid has unknwn.h 'DEFINE_GUID(IID_IUnknown, 0x00000000, 0x0000, 0x0000, 0xc0,0x00, 0x00,0x00,0x00,0x00,0x00,0x46);'
cp "$M/widl/testsuite/stdole2.idl" stdole2.idl
"$T/widl" -t stdole2.idl > /dev/null 2>&1
"$T/winedump" dump stdole2.tlb > tlb.txt 2>&1
check widl-typelib-names has tlb.txt 'nametablecount = 168'

# winebuild: .spec parser, .def writer (exact export ordinals) and the spec32 assembly writer
cp "$M/winebuild/testsuite/comctl32.spec" input.spec
"$T/winebuild" --def -E input.spec -o out.def > /dev/null 2>&1
check winebuild-def-ordinal has out.def 'DPA_LoadStream @9 NONAME'
"$T/winebuild" --dll -E input.spec -o out.s > /dev/null 2>&1
check winebuild-spec32-export has out.s '.string "MakeDragList"'

emit_ctrf wine-tools "$passed" "$failed"
