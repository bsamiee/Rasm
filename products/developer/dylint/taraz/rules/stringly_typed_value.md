# [STRINGLY_TYPED_VALUE]

Reports text fields, statics, parameters, and locals branched on by string literal, text-keyed maps and sets addressed by string literal keys, and interned XML namespaces and prefixes compared by their text.

## [01]-[REASON]

Text branched on by literal, maps addressed by fixed text keys, and interned XML identifiers compared by text hold typed values as strings.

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

- Maps addressed by fixed keys can use a struct with a field per key
- Resolve namespace URIs and prefixes through `Xot` and compare the resulting `NamespaceId` and `PrefixId`. Local-name comparisons may intentionally ignore namespaces
- Diagnostics state the rewrite in their help, with no automatic fix
