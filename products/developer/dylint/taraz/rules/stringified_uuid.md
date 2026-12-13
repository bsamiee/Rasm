# [STRINGIFIED_UUID]

Reports text fields of local structs set from a `Uuid` rendered to text.

## [01]-[REASON]

Text fields set from a `Uuid` lose its type, so readers parse it back and invalid text type-checks.

## [02]-[REWRITE]

```rust
fn account(name: &str) -> Account { Account { user_id: Uuid::new_v4().to_string(), name: name.to_owned() } }
```

```rust
fn account(name: &str) -> Account { Account { user_id: Uuid::new_v4(), name: name.to_owned() } }
```

- Entity identifiers take `newtype_uuid::TypedUuid<K>`, and other fields `uuid::Uuid`
- Diagnostics state the rewrite in their help, with no automatic fix
