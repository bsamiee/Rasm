# [VARIANT_CONSTANT_FUNCTIONS]

Reports functions that match a fieldless local enum to constants whenever their callers read the results together from the same enum value.

## [01]-[REASON]

Reading several facts for the same variant repeats the dispatch. A single match can return the facts together.

## [02]-[REWRITE]

```rust
const fn seats(tier: Tier) -> u32 {
    match tier {
        Tier::Free => 1,
        Tier::Pro => 10,
    }
}

const fn price(tier: Tier) -> u32 {
    match tier {
        Tier::Free => 0,
        Tier::Pro => 20,
    }
}
```

```rust
const fn plan(tier: Tier) -> Plan {
    match tier {
        Tier::Free => Plan { seats: 1, price: 0 },
        Tier::Pro => Plan { seats: 10, price: 20 },
    }
}
```

- Diagnostics state the rewrite in their help, with no automatic fix
