#!/usr/bin/env bash
#
# mayhem/build.sh — build Wine's native host tools (winedump, widl, wrc, wmc, winebuild) as fuzz targets.
#
# Wine's git tree has no generated configure (autogen.sh would rewrite tracked files), and these
# tools are self-contained C programs, so they are compiled directly from tools/<tool>/ the way
# tools/makedep.c would (flex -o x.yy.c, bison -o x.tab.c --defines), with a minimal config.h.
#
#  * Fuzz build: afl-clang-fast + $SANITIZER_FLAGS + $DEBUG_FLAGS (ASan+UBSan halting, DWARF 3)
#    -> /mayhem/mayhem/out/fuzz/<tool>   (Mayhemfile `afl: true` targets; each is its own reproducer)
#  * Test build: plain $CC with the project's normal flags -> /mayhem/mayhem/out/test/<tool>
#    (run by mayhem/test.sh).
# Everything is generated under mayhem/out/ (gitignored), so a re-run or a `git clean -ffdX`-ed tree
# rebuilds from committed sources only. No network.
set -euo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${CC:=clang}"
: "${MAYHEM_JOBS:=$(nproc)}"
: "${COVERAGE_FLAGS=}"
: "${SRC:=/mayhem}"
: "${AFL_CC:=afl-clang-fast}"
export AFL_QUIET=1

cd "$SRC"
OUT="$SRC/mayhem/out"
mkdir -p "$OUT/inc"
cat > "$OUT/inc/config.h" <<'H'
#define __WINE_CONFIG_H
#define _GNU_SOURCE 1
#define PACKAGE_VERSION "11.0"
#define PACKAGE_STRING "Wine 11.0"
#define HAVE_SIGPROCMASK 1
H

DEFS=(-D__WINESRC__ -DWINE_UNIX_LIB -D_FILE_OFFSET_BITS=64 -DEXEEXT='""'
      -DBINDIR='"/usr/local/bin"' -DDATADIR='"/usr/local/share"'
      -DINCLUDEDIR='"/usr/local/include"' -DLIBDIR='"/usr/local/lib"')

# The tools find their data relative to their own directory (tools.h build_relative_path: BINDIR ->
# DATADIR/INCLUDEDIR), i.e. $OUT/<variant>/../share/wine/nls and ../include/wine/{windows,msvcrt}.
# Point those at the tree's own nls/ and include/ with relative symlinks, so the oracle (test.sh) runs
# the test build without -I/--nls-dir and the tree stays relocatable. The Mayhemfiles do NOT rely on
# this exe-relative lookup (it fails when the fuzzer runs a copy of the binary from elsewhere): they
# pass --nls-dir=/mayhem/nls and -I/mayhem/include{,/msvcrt} explicitly.
mkdir -p "$OUT/share/wine" "$OUT/include/wine"
ln -sfn ../../../../nls "$OUT/share/wine/nls"
ln -sfn ../../../../include "$OUT/include/wine/windows"
ln -sfn ../../../../include/msvcrt "$OUT/include/wine/msvcrt"

# Generate the flex/bison sources for one tool into $OUT/gen/<tool>.
gen() {
  local tool=$1; shift
  local g="$OUT/gen/$tool"; mkdir -p "$g"
  local f b
  for f in "$@"; do
    b=$(basename "${f%.*}")
    case "$f" in
      *.y) bison -o "$g/$b.tab.c" --defines="$g/$b.tab.h" "$SRC/$f" ;;
      *.l) flex -o"$g/$b.yy.c" "$SRC/$f" ;;
    esac
  done
}
gen widl tools/widl/parser.l tools/widl/parser.y tools/wrc/ppl.l tools/wrc/ppy.y
gen wrc  tools/wrc/parser.l tools/wrc/parser.y tools/wrc/ppl.l tools/wrc/ppy.y
gen wmc  tools/wmc/mcy.y

# The tool's C sources, as listed in tools/<tool>/Makefile.in, plus its generated parser sources.
srcs() {
  local g="$OUT/gen/$1"
  case $1 in
    winedump) ls "$SRC"/tools/winedump/*.c ;;
    widl) printf '%s\n' "$SRC"/tools/widl/{attribute,client,expr,hash,header,metadata,proxy,register,server,typegen,typelib,typetree,utils,widl,write_msft,write_sltg}.c \
            "$SRC/tools/wrc/wpp.c" "$g"/*.c ;;
    wrc)  printf '%s\n' "$SRC"/tools/wrc/{genres,newstruc,po,utils,wpp,wrc}.c "$g"/*.c ;;
    wmc)  printf '%s\n' "$SRC"/tools/wmc/{lang,mcl,po,utils,wmc,write}.c "$g"/*.c ;;
    winebuild) printf '%s\n' "$SRC"/tools/winebuild/{import,main,parser,relay,res16,res32,spec16,spec32,utils}.c ;;
  esac
}

# build_tool <variant> <tool> <cc> <cflags...>: compile + link $OUT/<variant>/<tool>
build_tool() {
  local variant=$1 tool=$2 cc=$3; shift 3
  local obj="$OUT/obj/$variant/$tool" s o objs=() n=0
  local incs=(-I"$OUT/gen/$tool" -I"$SRC/tools/$tool" -I"$SRC/tools/wrc" -I"$OUT/inc" -I"$SRC/include" -I"$SRC/tools")
  mkdir -p "$obj" "$OUT/$variant"
  while read -r s; do
    o="$obj/$(basename "${s%.c}").o"; objs+=("$o")
    "$cc" "$@" "${DEFS[@]}" "${incs[@]}" -c "$s" -o "$o" &
    n=$((n + 1)); if [ "$n" -ge "$MAYHEM_JOBS" ]; then wait -n; n=$((n - 1)); fi
  done < <(srcs "$tool")
  while [ "$n" -gt 0 ]; do wait -n; n=$((n - 1)); done
  "$cc" "$@" -o "$OUT/$variant/$tool" "${objs[@]}" ${LINK_EXTRA:-} -lm
}

# 1) Fuzz build: AFL-instrumented, ASan+UBSan (halting), DWARF 3, LeakSanitizer off at build time.
mkdir -p "$OUT/obj"
FUZZ_FLAGS=(-O1 $SANITIZER_FLAGS $DEBUG_FLAGS -fno-strict-aliasing -Wno-everything)
"$AFL_CC" "${FUZZ_FLAGS[@]}" -c "$SRC/mayhem/lsan_off.c" -o "$OUT/obj/lsan_off.o"
# UBSan checks that fire on (nearly) every VALID input are relaxed per tool, one named check at a
# time; ASan and every other UBSan check stay halting:
#  * winedump: alignment (it reads PE/PDB/TLB/LIB structures in place from the mmapped file at their
#    on-disk, often unaligned, offsets: pe.c:900, pdb.c:1344, tlb.c:165, lib.c:190) and
#    pointer-overflow (null + 0 offsets, pe.c:4476, on an ordinary 32-bit DLL).
#  * widl: shift-base (write_msft.c:1617 shifts a flags int into the sign bit for every typelib with
#    an enum/attribute in it) and nonnull-attribute (proxy.c:882 qsort(NULL, 0, ...)).
#  * wmc: shift-base (mcy.y builds every message id as `severity << 30` on an int).
relax() {
  case $1 in
    winedump) echo "-fno-sanitize=alignment,pointer-overflow" ;;
    widl)     echo "-fno-sanitize=shift-base,nonnull-attribute" ;;
    wrc)      echo "" ;;
    wmc)      echo "-fno-sanitize=shift-base" ;;
    winebuild) echo "" ;;
  esac
}
for tool in winedump widl wrc wmc winebuild; do
  LINK_EXTRA="$OUT/obj/lsan_off.o" build_tool fuzz "$tool" "$AFL_CC" "${FUZZ_FLAGS[@]}" $(relax "$tool")
done

# winedump-sym: the same winedump objects, with main() renamed and driven by mayhem/winedump_sym.c.
symobj="$OUT/obj/fuzz/winedump-sym"; mkdir -p "$symobj"
"$AFL_CC" "${FUZZ_FLAGS[@]}" "${DEFS[@]}" -I"$SRC/tools/winedump" -I"$OUT/inc" -I"$SRC/include" -I"$SRC/tools" \
  $(relax winedump) -Dmain=winedump_cli_main -c "$SRC/tools/winedump/main.c" -o "$symobj/main.o"
"$AFL_CC" "${FUZZ_FLAGS[@]}" -c "$SRC/mayhem/winedump_sym.c" -o "$symobj/winedump_sym.o"
"$AFL_CC" "${FUZZ_FLAGS[@]}" $(relax winedump) -o "$OUT/fuzz/winedump-sym" "$symobj"/*.o \
  $(ls "$OUT"/obj/fuzz/winedump/*.o | grep -v '/main\.o$') "$OUT/obj/lsan_off.o" -lm

# 2) Test build: the project's normal flags, no sanitizers (functional oracle for mayhem/test.sh).
for tool in winedump widl wrc wmc winebuild; do
  build_tool test "$tool" "$CC" -O2 -fno-strict-aliasing -Wno-everything $COVERAGE_FLAGS
done
ls -l "$OUT"/fuzz "$OUT"/test
