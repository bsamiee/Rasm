# [RUST_COMPILER]

## [01]-[DIAGNOSTICS]

Use the failing target and feature set. Within each diagnostic, follow the primary span, expansion ancestry, and child notes. Parallel Cargo jobs can interleave diagnostics from unrelated targets.

```bash
cargo check -p '<package>' --lib --message-format=json |
    jq -Rr 'fromjson? | select(.reason == "compiler-message" and .message.level == "error") | .message.rendered'
```

Replace `--lib` with the affected target selector, such as `--bin '<name>'` or `--test '<name>'`.

- Missing item or unused import after an attribute error -> inspect whether expansion emitted the item before changing its consumers
- Associated type mismatch -> identify the concrete trait implementation and its substitution at the failing use
- Higher-ranked lifetime failure -> identify which obligation must hold for each caller-chosen lifetime and which input fixes one lifetime
- Borrow or move error across a call -> follow loan activation and subsequent use. Read MIR for implicit temporaries and drops

## [02]-[LOWERING]

Use `cargo rustc -p '<package>' --lib -- -Zmacro-backtrace` for the library, or substitute the affected target selector and diagnostic flags. Cargo forwards the flags after `--` to the selected target alone.

| [INDEX] | [QUESTION] | [FLAGS] |
| :--- | :--- | :--- |
| [01] | Which macro invocations led to this diagnostic? | `-Zmacro-backtrace` |
| [02] | Which item did expansion produce? | `-Zunpretty=expanded` |
| [03] | Where did the procedural macro panic? | `-Zproc-macro-backtrace` |
| [04] | Which place moves, stays live, or drops? | `-Zdump-mir=<function> -Zdump-mir-dir=<dir>` |
| [05] | Which fields set the layout of a concrete type? | `-Zprint-type-sizes` |

- Read the NLL dump for loans and region constraints, or the coroutine transform and drop shim for saved locals and state-specific cleanup
- Compare the before and after dumps for the suspected pass to isolate its change
- Instantiate the concrete generic type or coroutine for a layout dump. Read its padding and variant fields alongside total size

## [03]-[PROCESSES]

Use the `Running` line from Cargo's verbose output (`-vv`) to recover the executable, arguments and environment. Replay with the process's working directory and original toolchain.

- Build script -> launch its executable from the package directory with Cargo's `OUT_DIR`. Read generated output and rerun directives
- Proc macro -> launch the consuming compiler with its original `--extern` arguments. Breakpoints can resolve when rustc loads the library
- Dylint pass -> launch the original driver with its `DYLINT_LIBS` paths. Break on `register_lints` or the affected pass
- Host code missing locals -> set full debug info in its package override. Use `profile.<profile>.build-override.debug` for the host build dependencies as a group

[Rustc JSON diagnostics](https://doc.rust-lang.org/nightly/rustc/json.html) · [MIR dumps](https://rustc-dev-guide.rust-lang.org/mir/debugging.html) · [Cargo build scripts](https://doc.rust-lang.org/nightly/cargo/reference/build-scripts.html)
