# [ORPHAN_MODULE]

Reports source files and `mod.rs` folders in a module's folder that no module of the package declares and no Cargo target names.

## [01]-[REASON]

Cargo compiles only files a module tree or target reaches, so an undeclared file (`write.rs` beside a `lib.rs` declaring `read` alone) goes unbuilt and unchecked while it reads as code.

## [02]-[REWRITE]

```rust
mod read;
```

```rust
mod read;
mod write;
```

- Builds setting `TARAZ_MODULE_FILES_<package>` to a digest of the package's files rerun the check when a file appears or leaves, as Cargo tracks the variable
- Diagnostics name the undeclared file, with no automatic fix
