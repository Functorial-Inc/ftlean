# ftlean

How fast does Lean 4 compile, and how fast does the compiled code run, when the C compiler behind it is Apple clang or [ftlc](https://rysana.com/ftlc)?

Lean compiles in two steps: `lean -c` turns Lean into C, then a C compiler turns that into an executable. This benchmark swaps the second step.

## Usage

```sh
./bench.sh setup   # once, ~1 min: fetch pinned sources, patch them, generate C
./bench.sh run     # ~2 min: measure, write results/latest.md and results/latest.json
```

Needs macOS on Apple silicon, Xcode's clang, `ftlc`, git and Lean 4.35.0 through elan. Run it on an idle machine.

## Why three configurations

ftlc does not link objects or libraries made by another compiler, so it cannot use the prebuilt runtime and `Init` library that ship with Lean. It has to build them from source with every program. Comparing that with an ordinary `leanc` build alone would mix up two different amounts of work.

| configuration | compiler | Lean runtime and `Init` |
|---|---|---|
| `clang-stock` | Apple clang through `leanc` | prebuilt archives from the Lean toolchain: everyday Lean |
| `clang-source` | Apple clang | built from the patched sources |
| `ftlc-source` | ftlc | built from the same patched sources |

- **Compiler against compiler:** compare `clang-source` with `ftlc-source`. Both compile the same files.
- **What you would notice day to day:** compare `clang-stock` with `ftlc-source`.

All three use `-O3 -DNDEBUG`.

## Programs

| program | exercises |
|---|---|
| `Fib` | function calls, small `Nat` arithmetic |
| `BinaryTrees` | allocation, reference counting |
| `Sieve` | in-place `ByteArray` updates |
| `MatMul` | floating point over `FloatArray` |

## How it measures

- Compile times are wall time and total CPU time. Both compilers may use every core. ftlc's cache is off.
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
