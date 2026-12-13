# [MANUAL_GEN_BLOCK]

Reports structs consumed at one construction site implementing only `Iterator` or `FusedIterator`, with `next` their only method.

## [01]-[REASON]

Structs consumed at one construction site to implement `Iterator` through `next` alone restate a `gen` block.

## [02]-[REWRITE]

```rust
struct Countdown {
    left: u8,
}

impl Iterator for Countdown {
    type Item = u8;

    fn next(&mut self) -> Option<u8> { self.left.checked_sub(1).inspect(|left| self.left = *left) }
}

fn countdown(from: u8) -> impl Iterator<Item = u8> { Countdown { left: from } }
```

```rust
fn countdown(from: u8) -> impl Iterator<Item = u8> {
    gen move {
        for left in (0..from).rev() {
            yield left;
        }
    }
}
```

- Crates stating `rust-version` get reports once the replacing API is stable, and other crates get the `#![feature(..)]` the rewrite needs
- Diagnostics state the rewrite in their help, with no automatic fix
