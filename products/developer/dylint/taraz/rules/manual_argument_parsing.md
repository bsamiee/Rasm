# [MANUAL_ARGUMENT_PARSING]

Reports manual reads of arguments from `std::env::args` and `std::env::args_os`.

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

- Passing arguments unread to a parser or another process is accepted, including `Command::args(std::env::args_os().skip(1))`
- Reading individual arguments through an iterator or indexing a collected vector still reports
- Paths inside a macro another crate defines stay silent, as the call site cannot change them (a benchmark runner's `main!`)
- Diagnostics state the rewrite in their help, with no automatic fix
