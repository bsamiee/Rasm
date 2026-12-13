# [STRINGLY_TYPED_VALUE]

Reports text fields, statics, parameters, and locals branched on by string literal, text-keyed maps and sets addressed by string literal keys, and interned names compared by their text.

## [01]-[REASON]

Text branched on by literal, maps addressed by fixed text keys, and interned names compared by text hold a closed value as a string no type checks.

## [02]-[REWRITE]

```rust
struct Job {
    kind: String,
}

fn timeout(job: &Job) -> u32 { if job.kind == "build" { 600 } else { 60 } }
```

```rust
enum Kind {
    Build,
    Test,
}

struct Job {
    kind: Kind,
}
```

- Maps addressed by fixed keys become a struct with a field per key, and `xot` names compare by `NameId`
- Diagnostics state the rewrite in their help, with no automatic fix
