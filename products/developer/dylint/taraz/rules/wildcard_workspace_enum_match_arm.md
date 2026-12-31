# [WILDCARD_WORKSPACE_ENUM_MATCH_ARM]

Reports `match` catch-all arms short of relaying an error unchanged, `if .. else` variant tests, and `matches!` and `let .. else` patterns that send each workspace enum variant they leave unnamed to one branch.

## [01]-[REASON]

Catch-all arms, `if .. else` variant tests, `matches!`, and `let .. else` send each variant they leave unnamed to one branch. New variants join that branch with no compiler error.

Sibling fields fixed to different variants separate branch inputs. Each catch-all covers the remaining inputs of its branch.

## [02]-[REWRITE]

```rust
const fn weighed(fault: Fault) -> u8 {
    match fault {
        Fault::Busy => 1,
        _ => 0,
    }
}
```

```rust
const fn weighed(fault: Fault) -> u8 {
    match fault {
        Fault::Busy => 1,
        Fault::Lost | Fault::Closed => 0,
    }
}
```

- Arms sharing a branch join their variants in an or-pattern and keep a binding as `name @ (A | B)`, and catch-alls relaying an error unchanged stay
- Diagnostics state the rewrite in their help, with no automatic fix
