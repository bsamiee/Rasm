# [MANUAL_ARGUMENT_PARSING]

Reports `std::env::args` and `std::env::args_os` named outside external macro output, which a derived argument parser decodes.

## [01]-[REASON]

Hand reads of process arguments split, convert, and validate text a derived parser decodes into a typed record with help and errors, and `std::env::args` panics on an argument that is not UTF-8.

## [02]-[REWRITE]

```rust
fn main() {
    let path = std::env::args().nth(1).unwrap_or_default();
    run(&path);
}
```

```rust
#[derive(clap::Parser)]
struct Arguments {
    path: Utf8PathBuf,
}

fn main() { run(&Arguments::parse().path) }
```

- Calls and paths taken as function values are reported alike, and paths inside a macro another crate defines stay silent, as the call site cannot change them, so a benchmark runner's `main!` reads its own arguments
- Diagnostics state the rewrite in their help, with no automatic fix
