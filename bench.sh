#!/bin/bash
# Compare Lean 4 with slean, and Apple clang with ftlc as the C backend for Lean 4.
#
#   ./bench.sh setup     install slean, fetch pinned sources, patch them, generate C (once, ~1 min)
#   ./bench.sh run [--compile-reps N] [--run-reps N]
#                        measure compile and run times (~3 min)
#
# See README.md for what is measured and what each configuration is.
set -euo pipefail
export LC_ALL=C LEAN_CC=/usr/bin/clang

ROOT=$(cd "$(dirname "$0")" && pwd)
BUILD=$ROOT/build RESULTS=$ROOT/results
SRC=$BUILD/src                # patched sources, shared by both compilers
RT=$SRC/lean4/src
GEN=$BUILD/gen
CLANG=/usr/bin/clang CLANGXX=/usr/bin/clang++
FTLC=$(command -v ftlc || echo "$HOME/.ftlc/bin/ftlc")
JOBS=$(sysctl -n hw.ncpu)

LEAN_TAG=v4.35.0 MIMALLOC_TAG=v3.4.5 LIBUV_TAG=v1.48.0
PROGRAMS=(Fib BinaryTrees Sieve MatMul)
ARGS=(40 20 40000000 500)
CONFIGS=(lean slean clang-stock clang-source ftlc-source)
SLEAN_TOOLCHAIN=vjeux/slean:v4.35.0-slean.1.26.0   # must be a build of the same Lean version

exec 3>&2                     # the real stderr, still reachable inside `timed`
die() { echo "$*" >&3; exit 1; }

# Run a command quietly; on failure show the end of its output and stop.
# Feed it from a file, not a pipe: `exit` in a pipeline only leaves the subshell.
sh_() {
    "$@" >"$BUILD/log" 2>&1 || die "command failed: $(printf '%s ' "$@" | head -c 400)
$(tail -c 3000 "$BUILD/log")"
}

# Print one command line, quoted for xargs. No trailing blank: xargs would join the next line.
line() { printf " '%s'" "$@"; echo; }

fresh() { rm -rf "$1"; mkdir -p "$1"; }

cd "$ROOT"
PREFIX=$(lean --print-prefix)
LEAN=$PREFIX/bin/lean
SLEAN_PREFIX=${ELAN_HOME:-$HOME/.elan}/toolchains/$(sed 's|/|--|; s|:|---|' <<<"$SLEAN_TOOLCHAIN")

# ---------------------------------------------------------------- setup

# ftlc 0.4.25 crashes on chains of `static const` Lean objects; make them non-const.
unconst() { sed 's/^static const lean_/static lean_/' "$1"; }

clone() { # name url tag dirs...
    local name=$1 url=$2 tag=$3; shift 3
    git clone -q -c advice.detachedHead=false --depth 1 --filter=blob:none --sparse \
        --branch "$tag" "$url" "$SRC/$name" &&
        git -C "$SRC/$name" sparse-checkout set "$@"
}

setup() {
    local head lib=$PREFIX/src/lean pids=() pid f
    [[ -x $SLEAN_PREFIX/bin/lake ]] || elan toolchain install "$SLEAN_TOOLCHAIN"
    fresh "$SRC"
    echo "fetching pinned sources..."
    clone lean4 https://github.com/leanprover/lean4 $LEAN_TAG src/runtime src/util src/include & pids+=($!)
    clone mimalloc https://github.com/microsoft/mimalloc $MIMALLOC_TAG include src & pids+=($!)
    clone libuv https://github.com/libuv/libuv $LIBUV_TAG include & pids+=($!)
    for pid in "${pids[@]}"; do wait "$pid" || die "clone failed"; done
    head=$(git -C "$SRC/lean4" rev-parse HEAD)
    [[ $("$LEAN" --version) == *"$head"* ]] || die "lean4 source $head does not match the installed toolchain"

    echo "patching..."
    echo "#define LEAN_GITHASH \"$head\"" >"$RT/githash.h"
    sh_ git -C "$SRC/lean4" apply "$ROOT/patches/lean4.patch"
    sh_ git -C "$SRC/mimalloc" apply "$ROOT/patches/mimalloc.patch"

    echo "generating C for Lean's Init library..."
    mkdir "$SRC/init" "$SRC/init-raw"
    cd "$lib"
    find Init Init.lean -name '*.lean' | while read -r f; do
        local stem=${f%.lean}
        line -R "$lib" -c "$SRC/init-raw/${stem//\//.}.c" "$lib/$f"
    done >"$BUILD/init.list"
    sh_ xargs -L1 -P "$((JOBS > 3 ? JOBS - 2 : 1))" "$LEAN" <"$BUILD/init.list"
    cd "$ROOT"
    for f in "$SRC"/init-raw/*.c; do unconst "$f" >"$SRC/init/${f##*/}"; done
    rm -r "$SRC/init-raw"
    list_sources
    echo "$head" >"$SRC/READY"
    echo "ready: ${#INIT_C[@]} Init modules, ${#RUNTIME[@]} runtime files"
}

# ---------------------------------------------------------------- builds

C_FLAGS=(-w -O3 -DNDEBUG -ffp-contract=off "-I$PREFIX/include" "-I$SRC/libuv/include")
CXX_FLAGS=(-w -O3 -std=c++20 -DNDEBUG -ffp-contract=off -DLEAN_EXPORTING
    -DLEAN_MULTI_THREAD -DLEAN_MMAP '-DLEAN_BUILD_TYPE="Release"'
    "-I$PREFIX/include" "-I$RT" "-I$SRC/libuv/include"
    "-I$SRC/mimalloc/include" "-I$SRC/mimalloc/src")
SECTIONS=(-ffunction-sections -fdata-sections)

list_sources() {
    local f
    INIT_C=("$SRC"/init/*.c) RUNTIME=()
    for f in "$RT"/runtime/*.cpp; do
        [[ $f == */openssl.cpp ]] || RUNTIME+=("$f")
    done
}

# Write the compile commands ahead of time, so that writing them is not measured.
write_command_lists() {
    local f stem extra
    : >"$BUILD/clang.list"; : >"$BUILD/ftlc.list"
    for f in "${RUNTIME[@]}"; do
        stem=$(basename "$f" .cpp)
        extra=(-DNDEBUG)      # a harmless repeat: bash 3.2 rejects empty arrays under `set -u`
        case $stem in
            mimalloc) extra=(-include pthread.h -DMI_SHARED_LIB -DMI_SHARED_LIB_EXPORT
                             -DMI_MAX_ALIGN_SIZE=8 -DMI_SECURE=0) ;;
            libuv) extra=(-DLEAN_EMSCRIPTEN) ;;  # selects Lean's own no-libuv branch
        esac
        line --driver-mode=g++ "${CXX_FLAGS[@]}" "${extra[@]}" "${SECTIONS[@]}" \
            -c "$f" -o "$BUILD/obj-clang/rt.$stem.o" >>"$BUILD/clang.list"
        line "${CXX_FLAGS[@]}" "${extra[@]}" -c "$f" -o "$BUILD/obj-ftlc/$stem.o" >>"$BUILD/ftlc.list"
    done
    for f in "${INIT_C[@]}" "$ROOT/support/uv_stubs.c"; do
        line "${C_FLAGS[@]}" "${SECTIONS[@]}" -c "$f" -o "$BUILD/obj-clang/$(basename "$f" .c).o"
    done >>"$BUILD/clang.list"
    # clang-source is timed on the first program only; the others replace main.o.
    line "${C_FLAGS[@]}" "${SECTIONS[@]}" -c "$GEN/${PROGRAMS[0]}.patched.c" \
        -o "$BUILD/obj-clang/main.o" >>"$BUILD/clang.list"
}

gen_c() { (cd programs && sh_ "$LEAN" -R "$ROOT/programs" -c "$GEN/$1.c" "$ROOT/programs/$1.lean"); }

# Everyday Lean: one C file, linked against the toolchain's prebuilt archives.
clang_stock() {
    sh_ "$PREFIX/bin/leanc" -O3 -DNDEBUG "-L$PREFIX/lib" -o "$BUILD/bin/$1-clang-stock" "$GEN/$1.c"
}

# Lean source to executable with `lake build`, from nothing, as a user would do it.
# Each toolchain uses its default C compiler: the bundled clang for Lean, the host's for slean
# (which only links with it). Stock Lake cannot link with Apple clang.
lean_lake() { rm -rf "$BUILD/lake-lean/.lake"; (cd "$BUILD/lake-lean" && sh_ env -u LEAN_CC "$PREFIX/bin/lake" build "$1"); }
slean_lake() { rm -rf "$BUILD/lake-slean/.lake"; (cd "$BUILD/lake-slean" && sh_ "$SLEAN_PREFIX/bin/lake" build "$1"); }

make_lake_projects() {
    local c p
    for c in lean slean; do
        fresh "$BUILD/lake-$c"
        cp "$ROOT"/programs/*.lean "$BUILD/lake-$c"
        { echo 'name = "bench"'
          for p in "${PROGRAMS[@]}"; do printf '[[lean_exe]]\nname = "%s"\n' "$p"; done
        } >"$BUILD/lake-$c/lakefile.toml"
    done
}

clang_main() { sh_ "$CLANG" "${C_FLAGS[@]}" "${SECTIONS[@]}" -c "$GEN/$1.patched.c" -o "$BUILD/obj-clang/main.o"; }

clang_link() { sh_ "$CLANGXX" -Wl,-dead_strip -o "$BUILD/bin/$1-clang-source" "$BUILD"/obj-clang/*.o; }

# Clean build of the first program, Init and the runtime, one clang per core.
clang_source() {
    fresh "$BUILD/obj-clang"
    sh_ xargs -L1 -P "$JOBS" "$CLANG" <"$BUILD/clang.list"
    clang_link "$1"
}

# Clean whole-program build. `ftlc -c` only records a file; the last command compiles.
ftlc_source() {
    fresh "$BUILD/obj-ftlc"
    sh_ xargs -L1 -P "$JOBS" "$FTLC" <"$BUILD/ftlc.list"
    sh_ "$FTLC" --cache=off "${C_FLAGS[@]}" -o "$BUILD/bin/$1-ftlc-source" "$GEN/$1.patched.c" \
        "$ROOT/support/uv_stubs.c" "${INIT_C[@]}" "$BUILD"/obj-ftlc/*.o
}

# ---------------------------------------------------------------- measuring

SAMPLES=$BUILD/samples.tsv    # kind, configuration, program, wall seconds, CPU seconds

# timed kind config program command...: append one sample. CPU covers all child processes.
timed() {
    local kind=$1 config=$2 prog=$3 wall user sys TIMEFORMAT='%3R %3U %3S'; shift 3
    { time "$@" 2>&3; } 2>"$BUILD/time"
    read -r wall user sys <"$BUILD/time"
    awk -v OFS='\t' -v k="$kind" -v c="$config" -v p="$prog" -v w="$wall" -v u="$user" -v s="$sys" \
        'BEGIN { print k, c, p, w, sprintf("%.3f", u + s) }' >>"$SAMPLES"
}

run_bench() {
    local compile_reps=2 run_reps=7 load p c i j k n out first
    while (($#)); do
        [[ $# -ge 2 && $2 =~ ^[1-9][0-9]*$ ]] || die "usage: ./bench.sh run [--compile-reps N] [--run-reps N]"
        case $1 in
            --compile-reps) compile_reps=$2 ;;
            --run-reps) run_reps=$2 ;;
            *) die "unknown option: $1" ;;
        esac
        shift 2
    done
    [[ -f $SRC/READY && -x $SLEAN_PREFIX/bin/lake ]] || die "run ./bench.sh setup first"
    [[ $("$SLEAN_PREFIX/bin/lean" --githash) == "$("$LEAN" --githash)" ]] || die "slean and Lean are not the same Lean version"
    mkdir -p "$BUILD/bin" "$RESULTS"
    fresh "$GEN"
    : >"$SAMPLES"
    list_sources
    write_command_lists
    make_lake_projects
    load=$(sysctl -n vm.loadavg | awk '{ print $2 }')

    echo "compiling..."
    for p in "${PROGRAMS[@]}"; do
        for ((i = 0; i < compile_reps; i++)); do timed compile lean-to-c "$p" gen_c "$p"; done
        unconst "$GEN/$p.c" >"$GEN/$p.patched.c"
        clang_stock "$p"      # warm the file cache
        for ((i = 0; i <= compile_reps; i++)); do timed compile clang-stock "$p" clang_stock "$p"; done
    done
    for p in "${PROGRAMS[@]}"; do
        lean_lake "$p"; slean_lake "$p"     # warm the file cache
        for ((i = 0; i < run_reps; i++)); do
            timed compile lean "$p" lean_lake "$p"
            timed compile slean "$p" slean_lake "$p"
        done
        for c in lean slean; do cp "$BUILD/lake-$c/.lake/build/bin/$p" "$BUILD/bin/$p-$c"; done
    done
    first=${PROGRAMS[0]}
    ftlc_source "$first"      # warm the file cache
    for ((i = 0; i < compile_reps; i++)); do
        for p in "${PROGRAMS[@]}"; do timed compile ftlc-source "$p" ftlc_source "$p"; done
        # Over 99% of a clean clang build is shared by all programs, so one program is enough.
        timed compile clang-source "$first" clang_source "$first"
    done
    for p in "${PROGRAMS[@]:1}"; do clang_main "$p"; clang_link "$p"; done

    echo "running..."
    for k in "${!PROGRAMS[@]}"; do
        p=${PROGRAMS[k]} n=${ARGS[k]}
        for c in "${CONFIGS[@]}"; do   # untimed: first launch is slow on macOS
            sh_ "$BUILD/bin/$p-$c" "$n"
            cp "$BUILD/log" "$BUILD/out-$c"
            cmp -s "$BUILD/out-$c" "$BUILD/out-${CONFIGS[0]}" ||
                die "$p: output of $c differs from ${CONFIGS[0]}; see $BUILD/out-*"
        done
        for ((i = 0; i < run_reps; i++)); do
            for j in "${!CONFIGS[@]}"; do
                c=${CONFIGS[(i + j) % ${#CONFIGS[@]}]}
                timed run "$c" "$p" sh_ "$BUILD/bin/$p-$c" "$n"
            done
        done
    done

    for p in "${PROGRAMS[@]}"; do
        for c in "${CONFIGS[@]}"; do
            printf 'size\t%s\t%s\t%s\t0\n' "$c" "$p" "$(stat -f %z "$BUILD/bin/$p-$c")"
        done
    done >>"$SAMPLES"

    local machine macos lean_v clang_v ftlc_v slean_v
    slean_v="$("$SLEAN_PREFIX/bin/lean" --slean-version | sed -n 1p)"
    machine=$(sysctl -n machdep.cpu.brand_string) macos=$(sw_vers -productVersion)
    lean_v=$("$LEAN" --version)
    clang_v=$("$CLANG" --version | sed -n 1p) ftlc_v=$("$FTLC" --version 2>/dev/null | sed -n 1p)
    write_json >"$RESULTS/latest.json"
    report >"$RESULTS/latest.md"
    echo
    cat "$RESULTS/latest.md"
}

write_json() {
    jq -Rn --arg machine "$machine" --argjson cores "$JOBS" --arg macos "$macos" --argjson load "$load" \
        --arg lean "$lean_v" --arg slean "$slean_v" --arg clang "$clang_v" --arg ftlc "$ftlc_v" \
        --arg progs "${PROGRAMS[*]}" --arg args "${ARGS[*]}" --arg configs "${CONFIGS[*]}" '
        [inputs | split("\t") | {k: .[0], c: .[1], p: .[2], w: (.[3] | tonumber), u: (.[4] | tonumber)}] as $s
        | ($progs | split(" ")) as $p | ($args | split(" ")) as $a | ($configs | split(" ")) as $c
        | def table($kind; $cs; f): reduce $cs[] as $x ({}; .[$x] = (reduce $p[] as $y ({};
              .[$y] = ([$s[] | select(.k == $kind and .c == $x and .p == $y)] | f))));
        {machine: $machine, cores: $cores, macos: $macos, load_before: $load,
         lean: $lean, slean: $slean, clang: $clang, ftlc: $ftlc,
         args: ([range($p | length) | {key: $p[.], value: $a[.]}] | from_entries),
         compile: table("compile"; ["lean-to-c"] + $c; map([.w, .u])),
         run: table("run"; $c; map([.w, .u])),
         size: table("size"; $c; .[0].w)}' "$SAMPLES"
}

# cell kind config program|- column: "median (min-max)"
cell() {
    awk -F'\t' -v k="$1" -v c="$2" -v p="$3" -v col="$4" \
        '$1 == k && $2 == c && (p == "-" || $3 == p) { print $col }' "$SAMPLES" | sort -n |
        awk '{ x[NR] = $1 }
             END { m = (x[int((NR + 1) / 2)] + x[int(NR / 2) + 1]) / 2
                   printf "%.3f (%.3f-%.3f)", m, x[1], x[NR] }'
}

compile_row() { # label config
    echo "| $1 | $(cell compile "$2" - 4) | $(cell compile "$2" - 5) |" \
        "$(awk -F'\t' -v c="$2" '$1 == "compile" && $2 == c' "$SAMPLES" | wc -l | tr -d ' ') |"
}

config_header() {
    printf '| program |'; printf ' %s |' "${CONFIGS[@]}"; echo
    printf '|---|'; printf -- '---|%.0s' "${CONFIGS[@]}"; echo
}

report() {
    local k p c
    echo "$lean_v"
    echo "$slean_v"
    echo "$clang_v"
    echo "$ftlc_v"
    echo "$machine, $JOBS cores, macOS $macos, load before run $load"
    printf '\nSeconds: median (min-max). All outputs matched across configurations.\n'
    printf '\n## Lean and slean side by side (wall)\n\n'
    echo "Compile is a clean \`lake build\` of one program, from .lean source to executable."
    echo
    echo "| program | 1. Lean compile | 2. slean compile | 3. Lean run | 4. slean run |"
    echo "|---|---|---|---|---|"
    for k in "${!PROGRAMS[@]}"; do
        p=${PROGRAMS[k]}
        echo "| $p ${ARGS[k]} | $(cell compile lean "$p" 4) | $(cell compile slean "$p" 4) |" \
            "$(cell run lean "$p" 4) | $(cell run slean "$p" 4) |"
    done
    printf '\n## Compile, per program\n\n'
    echo "| step | wall | CPU, all cores | samples |"
    echo "|---|---|---|---|"
    compile_row "Lean to C (same for clang and ftlc)" lean-to-c
    compile_row "lean: source to executable, lake build" lean
    compile_row "slean: source to executable, lake build" slean
    compile_row "clang-stock: C to executable" clang-stock
    compile_row "clang-source: clean build" clang-source
    compile_row "ftlc-source: clean build" ftlc-source
    printf '\n## Run (wall)\n\n'
    config_header
    for k in "${!PROGRAMS[@]}"; do
        printf '| %s %s |' "${PROGRAMS[k]}" "${ARGS[k]}"
        for c in "${CONFIGS[@]}"; do printf ' %s |' "$(cell run "$c" "${PROGRAMS[k]}" 4)"; done
        echo
    done
    printf '\n## Executable size (bytes)\n\n'
    config_header
    for p in "${PROGRAMS[@]}"; do
        printf '| %s |' "$p"
        for c in "${CONFIGS[@]}"; do
            printf ' %s |' "$(stat -f %z "$BUILD/bin/$p-$c" | sed -E -e ':a' -e 's/^([0-9]+)([0-9]{3})/\1,\2/;ta')"
        done
        echo
    done
}

case ${1-} in
    setup) setup ;;
    run) shift; run_bench "$@" ;;
    *) die "usage: ./bench.sh setup | run [--compile-reps N] [--run-reps N]" ;;
esac
