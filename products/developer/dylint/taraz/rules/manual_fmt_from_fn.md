# [MANUAL_FMT_FROM_FN]

Reports structs built at one site with only `Display` or `Debug` impls.

## [01]-[REASON]

Structs built at one site to carry a `Display` or `Debug` impl restate a closure `fmt::from_fn` takes.

## [02]-[REWRITE]

```rust
struct Joined<'items>(&'items [u8]);

impl Display for Joined<'_> {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result { self.0.iter().try_for_each(|value| write!(formatter, "{value},")) }
}

let text = Joined(&values).to_string();
```

```rust
let text = fmt::from_fn(move |formatter| values.iter().try_for_each(|value| write!(formatter, "{value},"))).to_string();
```

- Crates stating `rust-version` get reports once the replacing API is stable, and other crates get the `#![feature(..)]` the rewrite needs
- Diagnostics state the rewrite in their help, with no automatic fix
