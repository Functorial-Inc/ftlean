#!/usr/bin/env python3
"""Compare Apple clang and ftlc as the C backend for Lean 4.

    ./bench.py setup     fetch pinned sources, patch them, generate C (once, ~1 min)
    ./bench.py run       measure compile and run times (~2 min)

See README.md for what is measured and why there are three configurations.
"""
import argparse, json, os, platform, re, resource, shutil, statistics, subprocess, sys, time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parent
BUILD, RESULTS = ROOT / "build", ROOT / "results"
SRC = BUILD / "src"            # patched sources, shared by both compilers
RT = SRC / "lean4" / "src"
CLANG, CLANGXX = "/usr/bin/clang", "/usr/bin/clang++"
FTLC = shutil.which("ftlc") or str(Path.home() / ".ftlc/bin/ftlc")
JOBS = os.cpu_count()

LEAN_TAG, MIMALLOC_TAG, LIBUV_TAG = "v4.35.0", "v3.4.5", "v1.48.0"
PROGRAMS = {"Fib": "40", "BinaryTrees": "20", "Sieve": "40000000", "MatMul": "500"}
CONFIGS = ["clang-stock", "clang-source", "ftlc-source"]
ENV = {**os.environ, "LEAN_CC": CLANG}


def sh(cmd, **kw):
    r = subprocess.run([str(c) for c in cmd], capture_output=True, text=True, env=ENV, **kw)
    if r.returncode:
        sys.exit(f"command failed ({r.returncode}): {' '.join(map(str, cmd))[:400]}\n"
                 f"{(r.stdout + r.stderr)[-3000:]}")
    return r.stdout


def pmap(f, xs, jobs=JOBS):
    with ThreadPoolExecutor(jobs) as ex:
        return list(ex.map(f, xs))


def timed(f):
    """(wall seconds, CPU seconds of all child processes)"""
    a, t = resource.getrusage(resource.RUSAGE_CHILDREN), time.perf_counter()
    f()
    wall = time.perf_counter() - t
    b = resource.getrusage(resource.RUSAGE_CHILDREN)
    return wall, (b.ru_utime + b.ru_stime) - (a.ru_utime + a.ru_stime)


PREFIX = Path(sh(["lean", "--print-prefix"], cwd=ROOT).strip())
LEAN = PREFIX / "bin/lean"


# ---------------------------------------------------------------- setup

def edit(path, pattern, repl, count):
    text, n = re.subn(pattern, repl, path.read_text(), flags=re.M | re.S)
    if n != count:
        sys.exit(f"patch mismatch in {path}: expected {count} replacements, made {n}")
    path.write_text(text)


def unconst(text):
    """ftlc 0.4.25 crashes on chains of `static const` Lean objects; make them non-const."""
    return re.sub(r"^static const lean_", "static lean_", text, flags=re.M)


def lean_to_c(src, out, root):
    sh([LEAN, "-R", root, "-c", out, src], cwd=root)


def setup():
    if SRC.exists():
        shutil.rmtree(SRC)
    SRC.mkdir(parents=True)
    print("fetching pinned sources...")

    def clone(a):
        name, url, tag, dirs = a
        sh(["git", "clone", "-q", "--depth", "1", "--filter=blob:none", "--sparse",
            "--branch", tag, url, SRC / name])
        sh(["git", "-C", SRC / name, "sparse-checkout", "set", *dirs])
    pmap(clone, [
        ("lean4", "https://github.com/leanprover/lean4", LEAN_TAG, ["src/runtime", "src/util", "src/include"]),
        ("mimalloc", "https://github.com/microsoft/mimalloc", MIMALLOC_TAG, ["include", "src"]),
        ("libuv", "https://github.com/libuv/libuv", LIBUV_TAG, ["include"]),
    ])
    head = sh(["git", "-C", SRC / "lean4", "rev-parse", "HEAD"]).strip()
    if head not in sh([LEAN, "--version"]):
        sys.exit(f"lean4 source {head} does not match the installed toolchain")

    print("patching...")
    rt = RT / "runtime"
    (RT / "githash.h").write_text(f'#define LEAN_GITHASH "{head}"\n')
    edit(rt / "object.cpp", "define LEAN_SUPPORTS_BACKTRACE 1", "define LEAN_SUPPORTS_BACKTRACE 0", 1)
    edit(rt / "object.cpp", r"(lean_byte_array_copy_slice\([^)]*)bool exact", r"\1uint8_t exact", 1)
    edit(rt / "stack_overflow.cpp", r"^bool is_within_stack_guard\(void \* addr\) \{.*?^\}",
         "bool is_within_stack_guard(void *) { return false; }", 1)
    edit(rt / "compact.cpp", r"#include <mach-o/dyld.h>\n#include <mach-o/getsect.h>",
         "struct mach_header;\n"
         'extern "C" uint32_t _dyld_image_count(void);\n'
         'extern "C" const struct mach_header * _dyld_get_image_header(uint32_t);\n'
         'extern "C" const char * _dyld_get_image_name(uint32_t);', 1)
    mi = SRC / "mimalloc/include"
    edit(mi / "mimalloc/prim-tls.h", r'__asm__ volatile \("mrs %0, tpidrro_el0[^\n]*',
         "tcb = (void**)pthread_self();", 2)
    edit(mi / "mimalloc.h", r"^typedef (void|bool) \(mi_cdecl (\w+)\)", r"typedef \1 \2", 6)

    print("generating C for Lean's Init library...")
    out = SRC / "init"
    out.mkdir()
    lib = PREFIX / "src/lean"
    files = sorted(lib.glob("Init/**/*.lean")) + [lib / "Init.lean"]

    def gen(f):
        c = out / (".".join(f.relative_to(lib).with_suffix("").parts) + ".c")
        lean_to_c(f, c, lib)
        c.write_text(unconst(c.read_text()))
    pmap(gen, files, max(1, JOBS - 2))
    (SRC / "READY").write_text(head)
    print(f"ready: {len(files)} Init modules, {len(runtime_sources())} runtime files")


# ---------------------------------------------------------------- builds

def runtime_sources():
    return [f for f in sorted((RT / "runtime").glob("*.cpp")) if f.name != "openssl.cpp"]


C_FLAGS = ["-w", "-O3", "-DNDEBUG", "-ffp-contract=off", f"-I{PREFIX}/include", f"-I{SRC}/libuv/include"]
CXX_FLAGS = ["-w", "-O3", "-std=c++20", "-DNDEBUG", "-ffp-contract=off", "-DLEAN_EXPORTING",
             "-DLEAN_MULTI_THREAD", "-DLEAN_MMAP", '-DLEAN_BUILD_TYPE="Release"',
             f"-I{PREFIX}/include", f"-I{RT}", f"-I{SRC}/libuv/include",
             f"-I{SRC}/mimalloc/include", f"-I{SRC}/mimalloc/src"]
SECTIONS = ["-ffunction-sections", "-fdata-sections"]


def runtime_flags(f):
    extra = {"mimalloc.cpp": ["-include", "pthread.h", "-DMI_SHARED_LIB", "-DMI_SHARED_LIB_EXPORT",
                              "-DMI_MAX_ALIGN_SIZE=8", "-DMI_SECURE=0"],
             "libuv.cpp": ["-DLEAN_EMSCRIPTEN"]}  # selects Lean's own no-libuv branch
    return CXX_FLAGS + extra.get(f.name, [])


def init_c():
    return sorted((SRC / "init").glob("*.c"))


def fresh(d):
    shutil.rmtree(d, ignore_errors=True)
    d.mkdir(parents=True)
    return d


def exe(config, prog):
    return BUILD / "bin" / f"{prog}-{config}"


def gen_c(prog):
    d = BUILD / "gen"
    lean_to_c(ROOT / "programs" / f"{prog}.lean", d / f"{prog}.c", ROOT / "programs")


def patch_c(prog):
    d = BUILD / "gen"
    (d / f"{prog}.patched.c").write_text(unconst((d / f"{prog}.c").read_text()))


def clang_stock(prog):
    """Everyday Lean: one C file, linked against the toolchain's prebuilt archives."""
    sh([PREFIX / "bin/leanc", "-O3", "-DNDEBUG", f"-L{PREFIX}/lib", "-o", exe("clang-stock", prog),
        BUILD / "gen" / f"{prog}.c"])


def clang_objects(prog, d):
    sh([CLANG, *C_FLAGS, *SECTIONS, "-c", BUILD / "gen" / f"{prog}.patched.c", "-o", d / "main.o"])


def clang_link(prog, d):
    sh([CLANGXX, "-Wl,-dead_strip", "-o", exe("clang-source", prog), *sorted(d.glob("*.o"))])


def clang_source(prog):
    """Clean build of the program, Init and the runtime, one clang per core."""
    d = fresh(BUILD / "obj-clang")
    cmds = [[CLANGXX, *runtime_flags(f), *SECTIONS, "-c", f, "-o", d / f"rt.{f.stem}.o"] for f in runtime_sources()]
    cmds += [[CLANG, *C_FLAGS, *SECTIONS, "-c", f, "-o", d / f"{f.stem}.o"]
             for f in [*init_c(), ROOT / "support/uv_stubs.c", BUILD / "gen" / f"{prog}.patched.c"]]
    pmap(sh, cmds)
    clang_link(prog, d)
    (d / f"{prog}.patched.o").rename(d / "main.o")  # later programs replace only this object


def ftlc_source(prog):
    """Clean whole-program build. `ftlc -c` only records a file; the last command compiles."""
    d = fresh(BUILD / "obj-ftlc")
    pmap(sh, [[FTLC, *runtime_flags(f), "-c", f, "-o", d / f"{f.stem}.o"] for f in runtime_sources()])
    sh([FTLC, "--cache=off", *C_FLAGS, "-o", exe("ftlc-source", prog), BUILD / "gen" / f"{prog}.patched.c",
        ROOT / "support/uv_stubs.c", *init_c(), *sorted(d.glob("*.o"))])


# ---------------------------------------------------------------- measuring

def run_bench(args):
    if not (SRC / "READY").exists():
        sys.exit("run ./bench.py setup first")
    (BUILD / "bin").mkdir(parents=True, exist_ok=True)
    fresh(BUILD / "gen")
    progs = list(PROGRAMS)
    load = os.getloadavg()[0]
    compile_t = {c: {p: [] for p in progs} for c in ["lean-to-c", *CONFIGS]}

    print("compiling...", flush=True)
    for p in progs:
        for _ in range(args.compile_reps):
            compile_t["lean-to-c"][p].append(timed(lambda: gen_c(p)))
        patch_c(p)
        clang_stock(p)  # warm the file cache
        for _ in range(args.compile_reps + 1):
            compile_t["clang-stock"][p].append(timed(lambda: clang_stock(p)))
    ftlc_source(progs[0])  # warm the file cache
    for i in range(args.compile_reps):
        for p in progs:
            compile_t["ftlc-source"][p].append(timed(lambda: ftlc_source(p)))
        # Over 99% of a clean clang build is shared by all programs, so one program is enough.
        compile_t["clang-source"][progs[0]].append(timed(lambda: clang_source(progs[0])))
    for p in progs[1:]:
        clang_objects(p, BUILD / "obj-clang")
        clang_link(p, BUILD / "obj-clang")

    print("running...", flush=True)
    run_t = {c: {p: [] for p in progs} for c in CONFIGS}
    for p, n in PROGRAMS.items():
        outs = {c: sh([exe(c, p), n]) for c in CONFIGS}  # untimed: first launch is slow on macOS
        if len(set(outs.values())) != 1:
            sys.exit(f"{p}: outputs differ between compilers: {outs}")
        for i in range(args.run_reps):
            for c in CONFIGS[i % 3:] + CONFIGS[:i % 3]:
                run_t[c][p].append(timed(lambda: sh([exe(c, p), n])))

    data = {"machine": sh(["sysctl", "-n", "machdep.cpu.brand_string"]).strip(), "cores": JOBS,
            "macos": platform.mac_ver()[0], "load_before": round(load, 2),
            "lean": sh([LEAN, "--version"]).strip(), "clang": sh([CLANG, "--version"]).splitlines()[0],
            "ftlc": sh([FTLC, "--version"]).splitlines()[0], "args": PROGRAMS,
            "compile": compile_t, "run": run_t,
            "size": {c: {p: exe(c, p).stat().st_size for p in progs} for c in CONFIGS}}
    RESULTS.mkdir(exist_ok=True)
    (RESULTS / "latest.json").write_text(json.dumps(data, indent=1))
    text = report(data)
    (RESULTS / "latest.md").write_text(text)
    print("\n" + text)


def report(d):
    def cell(samples, i=0):
        xs = [s[i] for s in samples]
        return f"{statistics.median(xs):.3f} ({min(xs):.3f}-{max(xs):.3f})" if xs else "-"

    def pooled(c):
        return [s for v in d["compile"][c].values() for s in v]
    o = [f"{d['lean']}", f"{d['clang']}", f"{d['ftlc']}",
         f"{d['machine']}, {d['cores']} cores, macOS {d['macos']}, load before run {d['load_before']}",
         "", "Seconds: median (min-max). All outputs matched across configurations.", "",
         "## Compile, per program", "", "| step | wall | CPU, all cores | samples |", "|---|---|---|---|"]
    for c, label in [("lean-to-c", "Lean to C (same for all)"), ("clang-stock", "clang-stock: C to executable"),
                     ("clang-source", "clang-source: clean build"), ("ftlc-source", "ftlc-source: clean build")]:
        s = pooled(c)
        o.append(f"| {label} | {cell(s)} | {cell(s, 1)} | {len(s)} |")
    o += ["", "## Run (wall)", "", "| program | " + " | ".join(CONFIGS) + " |", "|---|---|---|---|"]
    for p, n in d["args"].items():
        o.append(f"| {p} {n} | " + " | ".join(cell(d["run"][c][p]) for c in CONFIGS) + " |")
    o += ["", "## Executable size (bytes)", "", "| program | " + " | ".join(CONFIGS) + " |", "|---|---|---|---|"]
    for p in d["args"]:
        o.append(f"| {p} | " + " | ".join(f"{d['size'][c][p]:,}" for c in CONFIGS) + " |")
    return "\n".join(o) + "\n"


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("setup")
    r = sub.add_parser("run")
    r.add_argument("--compile-reps", type=int, default=2)
    r.add_argument("--run-reps", type=int, default=7)
    a = ap.parse_args()
    setup() if a.cmd == "setup" else run_bench(a)
