# [NEEDLESS_CONVERSION_FOR_TRAIT]

Reports conversions passed to a generic parameter whose bounds their input already satisfies.

## [01]-[REASON]

Generic parameters accept every type meeting their bounds. Calling `as_str`, `as_path`, `iter`, `Path::new`, or `as_ref` before the argument converts a value the callee accepts directly.

## [02]-[REWRITE]

```rust
fn list(root: &Path, flags: &[&str]) -> Command { Command::new("ls").args(flags.iter()).arg(root.as_os_str()).current_dir(Path::new(".")) }
```

```rust
fn list(root: &Path, flags: &[&str]) -> Command { Command::new("ls").args(flags).arg(root).current_dir(".") }
```

- Arguments keep each borrow the conversion took (`name.as_str()` on an owned `String` becomes `&name`)
- Parameters bounded only by `Sized`, `Destruct`, or `Any`, and parameters another input or the output names, stay
- Clippy `unnecessary_to_owned` owns `to_owned`, `to_string`, `to_vec`, `to_path_buf`, `to_os_string`, and `into_owned` in the same position
- `cargo dylint --fix` applies the rewrite, and `vec![..]` arguments take the array in its help
