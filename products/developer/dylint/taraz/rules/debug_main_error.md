# [DEBUG_MAIN_ERROR]

Reports `main` functions returning a `Result` error that `Termination` prints through a derived `Debug`.

## [01]-[REASON]

`Termination` prints an error `main` returns through `Debug`, and a derived `Debug` prints field structure in place of the message and its sources.

## [02]-[REWRITE]

```rust
fn main() -> Result<(), Failure> { run() }
```

```rust
fn main() -> Result<(), Report<Failure>> { Ok(run()?) }
```

- Crates stating `rust-version` get reports once the replacing API is stable, and other crates get the `#![feature(..)]` the rewrite needs
- Diagnostics state the rewrite in their help, with no automatic fix
