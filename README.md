# ftlean

How fast does Lean 4 compile, and how fast does the compiled code run? This benchmark compares:

- **Lean with [slean](https://github.com/vjeux/slean)**, a rewrite of the Lean 4 toolchain in Rust.
- **Apple clang with [ftlc](https://rysana.com/ftlc)** as the C compiler behind stock Lean.

Stock Lean compiles in two steps: `lean -c` turns Lean into C, then a C compiler turns that into an executable. ftlc replaces the second step. slean replaces both: its `lake build` compiles Lean's IR to machine code itself, without C, and uses the host's clang only to link.

## Usage

```sh
./bench.sh setup   # once, ~1 min: install slean through elan, fetch pinned sources, patch them, generate C
./bench.sh run     # ~3 min: measure, write results/latest.md and results/latest.json
```

Needs macOS on Apple silicon, Xcode's clang, `ftlc`, git and Lean 4.35.0 through elan. Run it on an idle machine.

`setup` adds slean as a separate elan toolchain and does not change your default.

## Lean and slean

| configuration | toolchain | code generator | linker driver |
|---|---|---|---|
| `lean` | Lean 4.35.0 | bundled clang, `-O3` | bundled clang |
| `slean` | slean 1.26.0 for Lean 4.35.0 | slean's own | Apple clang |

Both are timed on a clean `lake build` of one program, from `.lean` source to executable. The results open with a side-by-side table of compile and run times.

The programs are 10 to 26 lines long, so these compile times are mostly startup and linking. They do not show how the two compare on large or proof-heavy files.

## Why three clang and ftlc configurations

ftlc does not link objects or libraries made by another compiler, so it cannot use the prebuilt runtime and `Init` library that ship with Lean. It has to build them from source with every program. Comparing that with an ordinary `leanc` build alone would mix up two different amounts of work.

| configuration | compiler | Lean runtime and `Init` |
|---|---|---|
| `clang-stock` | Apple clang through `leanc` | prebuilt archives from the Lean toolchain: everyday Lean |
| `clang-source` | Apple clang | built from the patched sources |
| `ftlc-source` | ftlc | built from the same patched sources |

- **Compiler against compiler:** compare `clang-source` with `ftlc-source`. Both compile the same files.
- **What you would notice day to day:** compare `clang-stock` with `ftlc-source`.

These three use `-O3 -DNDEBUG`.

## Programs

| program | exercises |
|---|---|
| `Fib` | function calls, small `Nat` arithmetic |
| `BinaryTrees` | allocation, reference counting |
| `Sieve` | in-place `ByteArray` updates |
| `MatMul` | floating point over `FloatArray` |

## How it measures

- Compile times are wall time and total CPU time. Both compilers may use every core. ftlc's cache is off.
- `lean` and `slean` builds alternate, `--run-reps` times per program. The other compile steps repeat `--compile-reps` times or slightly more.
- slean remembers in `~/.cache/slean` that it has checked its own library. That is warm in the timed builds; no build output is reused.
- Source builds are clean builds. `clang-source` is timed on `Fib` only, since nearly all of the work is shared by every program.
- Each executable runs once untimed, because macOS makes the first launch slow. Timed runs then rotate between configurations.
- The run fails if the configurations print different output.
- Run times include process startup.

## Patches

ftlc 0.4.25 for macOS cannot build Lean's sources unchanged. `setup` applies these changes (see `patches/`), and both source builds use them:

- `static const` Lean objects in the generated C lose their `const`. ftlc crashes (signal 11) on 13 of the 653 `Init` files otherwise.
- mimalloc gets its thread id from `pthread_self()` instead of inline assembly, which ftlc does not support on this target. This adds a call to each `free`.
- Six mimalloc typedefs drop redundant parentheses that ftlc rejects.
- One runtime parameter changes from `bool` to `uint8_t` to match its declaration in the generated C.
- Crash backtraces and the stack-overflow message are off, and three `_dyld_*` functions are declared by hand.

## Limits

- The source builds leave out GMP, libuv and OpenSSL. They use Lean's own big integers and stub file metadata and temp files. Do not use them for real programs. The benchmark programs avoid all of these.
- Only `Init` is built, so programs cannot import `Std` or `Lean`.
- ftlc compiles the whole program at once, while clang compiles file by file without LTO. Part of any run-time difference may come from that.
- ftlc for macOS is experimental.
- Four small programs on one machine do not predict how your program will behave.
