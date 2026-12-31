# [UNDESTRUCTURED_CLOSURE_PARAMETER]

Reports closure parameters read only through dereferences, or by each of their tuple fields, which a reference or tuple pattern destructures.

## [01]-[REASON]

Bodies dereferencing a parameter at each read, or reading a tuple parameter by `.0` and `.1`, repeat in every use what one pattern states once at the binding.

## [02]-[REWRITE]

```rust
fn zeros(values: &[u32]) -> usize { values.iter().filter(|value| **value == 0).count() }
fn total(pairs: &[(u32, u32)]) -> u32 { pairs.iter().map(|pair| pair.0 + pair.1).sum() }
```

```rust
fn zeros(values: &[u32]) -> usize { values.iter().filter(|&&value| value == 0).count() }
fn total(pairs: &[(u32, u32)]) -> u32 { pairs.iter().map(|&(left, right)| left + right).sum() }
```

- Reference patterns apply to `Copy` referents with at least one explicit dereference, and the depth is the fewest dereferences any read takes
- Tuple parameters leaving a field unread stay, as each `_` the pattern holds for it lengthens the closure
- Parameters with a `ref` binding or a `_` part stay, as a reference pattern would move or drop what they hold
- Parameters behind a `&mut` layer stay, as a pattern copies the referent and discards each write through it
- Dereferences through a `Deref` impl or of a `Box` stay, as no reference pattern removes them
- Bindings a pattern binds by reference through match ergonomics stay, as edition 2024 refuses a reference pattern beneath them
- Closures whose body is the dereference itself (`|value| *value`) stay with Clippy `map_clone`
- Diagnostics state the pattern in their help, with no automatic fix, as each read removes its own dereferences and each field takes a name
