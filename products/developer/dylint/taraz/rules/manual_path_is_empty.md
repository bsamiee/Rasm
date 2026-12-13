# [MANUAL_PATH_IS_EMPTY]

Reports `as_os_str().is_empty()` on a `Path` or `PathBuf`.

## [01]-[REASON]

`Path::is_empty` tests emptiness directly, where the `OsStr` view restates it.

## [02]-[REWRITE]

```rust
fn blank(path: &Path) -> bool { path.as_os_str().is_empty() }
```

```rust
fn blank(path: &Path) -> bool { path.is_empty() }
```

- `cargo dylint --fix` applies the rewrite in crates linking `std`, and `no_std` crates get it as help
