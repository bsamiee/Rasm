# [PARAMETERIZABLE_BODY]

Reports functions that repeat another function's body with other literals or constants, or with one other type.

## [01]-[REASON]

Functions differing only in a literal, a constant, or one type are one function taking that value as a parameter or that type as a generic.

## [02]-[REWRITE]

```rust
const fn retry_reads(client: &Client) -> Policy { Policy::new(client, 3, TIMEOUT) }

const fn retry_writes(client: &Client) -> Policy { Policy::new(client, 5, TIMEOUT) }
```

```rust
const fn retry(client: &Client, attempts: u32) -> Policy { Policy::new(client, attempts, TIMEOUT) }
```

- Diagnostics state the rewrite in their help, with no automatic fix
