# [ORPHAN_MODULE]

Reports source files and `mod.rs` folders in a module's folder that no module of the package declares and no Cargo target names.

## [01]-[REASON]

Cargo compiles only files a module tree or target reaches. Undeclared files (`write.rs` beside a `lib.rs` declaring `read` alone) go unbuilt and unchecked while reading as code.

## [02]-[REWRITE]

```rust
mod read;
```

```rust
mod read;
mod write;
```

- Set `TARAZ_MODULE_FILES_<package>` to a file-list digest. Cargo tracks it and reruns the check on file additions or removals
- Diagnostics name the undeclared file, with no automatic fix
