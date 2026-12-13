# [VARIANT_CONSTANT_FUNCTIONS]

Reports functions that each match every variant of a fieldless local enum to one constant.

## [01]-[REASON]

Functions each matching every variant to a constant spread one table over several matches, and a new variant edits each.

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
