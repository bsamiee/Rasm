# [FUNCTIONS]

## [01]-[KEY_EXTRACTION]

Bodies repeated across record types differing only in what they read from each record take that read as `impl Fn(&T) -> K`, one generic body serving every record:

```rust
#[must_use]
pub fn page<T, K>(key: impl Fn(&T) -> K, size: NonZero<usize>, after: Option<K>, rows: &[T]) -> (&[T], Option<K>)
where K: Ord {
    let (_, rest) = rows.split_at(after.map_or_default(|cursor| rows.partition_point(|row| key(row) <= cursor)));
    let (taken, left) = rest.split_at(rest.len().min(size.get()));
    (taken, taken.last().filter(|_| !left.is_empty()).map(key))
}
```

`page(|order| order.id, size, cursor, &orders)` returns a cursor while rows remain, and `partition_point` and `min` keep each `split_at` index in range on every input:
- Rows sort by a unique key, as rows sharing the cursor's key past a page end are skipped
- Sort keys that repeat pair with a unique field into a tuple key (`|order| (order.placed, order.id)`)

## [02]-[RULE_TABLES]

Rules differing per case are rows of one `const` table holding each rule's data beside its test as an `fn` pointer, and one adapter reads every row:

```rust
pub fn refused(carrier: Carrier, parcel: &Parcel) -> impl Iterator<Item = Field> {
    const RULES: &[(Field, &[Carrier], fn(&Parcel) -> bool)] = &[
        (Field::Weight, &[Carrier::Post], |parcel| parcel.grams > 2_000),
        (Field::Weight, &[Carrier::Courier], |parcel| parcel.grams > 30_000),
        (Field::Insurance, &[Carrier::Post], |parcel| parcel.insured.is_some()),
        (Field::Signature, &[Carrier::Post, Carrier::Freight], |parcel| parcel.signed),
    ];
    RULES.iter().filter_map(move |&(field, refusing, test)| (refusing.contains(&carrier) && test(parcel)).then_some(field))
}
```

`Carrier` and `Field` are fieldless enums, and `Parcel` holds a value per `Field`:
- Closures capturing nothing coerce to the `fn` column, and a run-time value a test reads is its parameter (`fn(&Limits, &Parcel) -> bool`)
- Slice tables grow by a row with no length to restate

## [03]-[FINDINGS]

Checks a report collects without failing, each finding holding its kind alone, are one enum with a variant per check, and one `match` holds each predicate:

```rust
#[derive(Debug, Clone, Copy, PartialEq, Eq, VariantArray, Display)]
#[display(rename_all = "kebab-case")]
pub enum Finding {
    Empty,
    OverLimit,
    Unverified,
}

pub fn findings(order: &Order) -> impl Iterator<Item = Finding> {
    Finding::VARIANTS.iter().copied().filter(move |finding| match finding {
        Finding::Empty => order.lines.is_empty(),
        Finding::OverLimit => order.total > order.limit,
        Finding::Unverified => !order.address.verified,
    })
}
```

`findings(order).collect::<Vec<_>>()` reports every violated check, and `findings(order).next().is_none()` stops at the first. `VariantArray` lists the variants, and a new one fails to compile until its predicate exists.

## [04]-[RETURNED_CLOSURES]

Prepare shared inputs once and return a closure for the remaining operation.

```rust
#[must_use]
pub fn rate_for(bands: &[(Cents, Rate)]) -> impl Fn(Cents) -> Option<Rate> + use<> {
    let floors = bands.iter().copied().collect::<BTreeMap<_, _>>();
    move |spend| floors.range(..=spend).next_back().map(|(_, rate)| *rate)
}
```

`range(..=spend).next_back()` reads the highest floor at or below a spend in logarithmic time, and a spend below every floor is `None`:
- `use<>` lets the closure outlive `bands` because it owns the index
- Return a borrowing `FnOnce` beside the first result when an optional second operation can reuse the same factorization and exclusive scratch storage
- Closures from one factory share its return type, and `[rate_for(&retail), rate_for(&wholesale)]` is an array with no box

## [05]-[COMPOSITION_ROOT]

Factories bind a resource once and return an async closure applying a pure transition through the resource's atomic update:

```rust
#[must_use]
pub fn bind<L>(ledger: L) -> impl AsyncFn(Deposit) -> Result<Account, LedgerError>
where L: Ledger {
    async move |command: Deposit| ledger.update(command.account, |account| account.post(command.amount)).await
}
```

`Ledger::update` commits the transition its closure returns in one atomic step, where a load and a save apart lose a concurrent update:
- `main` calls `bind(store)` once, and each request borrows the captured ledger
- Records holding the closure take its type as a parameter (`Desk<D> { deposit: D }`), inferred where `main` builds them with no box

## [06]-[BORROWS]

Arguments borrow left to right and hold each borrow until the call returns, and an autoref `&mut self` receiver lets its arguments read the same place (`items.push(items.len())`).

Signatures take the narrowest borrow a body reads and name each borrow a result keeps:
- Parameters reaching a value through `Deref` alone (box, guard, `F: DerefMut<Target = T>`) take `&T` or `&mut T`, coerced at the call
- Optional borrowed parameters take `Option<&T>` from `as_ref()` or `as_deref()`, as `&Option<T>` refuses a caller holding `Option<&T>`
- Name the lifetime an output borrows when elision would select another input. Rust 2024 opaque results capture every in-scope lifetime by default

Release the lookup key after construction so the returned iterator can outlive it.

```rust
pub fn rows<'table, T>(
    table: &'table BTreeMap<String, Vec<T>>,
    key: &str,
) -> impl Iterator<Item = &'table T> + use<'table, T> {
    table.get(key).into_iter().flatten()
}
```

| [INDEX] | [FOUND]                                                       | [REBUILD]                                                             |
| :-----: | :------------------------------------------------------------ | :-------------------------------------------------------------------- |
|  [01]   | `present(&files, main, accessed(&mut files, main))`           | `let sources = accessed(&mut files, main);` ahead of `present(..)`    |
|  [02]   | `fn accessed<F: DerefMut<Target = Store>>(files: &mut F, ..)` | `fn accessed(files: &mut Store, ..)`                                  |
|  [03]   | `fn checked(.., output: &Option<Cloud>)`                      | `fn checked(.., output: Option<&Cloud>)`, called with `as_ref()`      |
|  [04]   | `fn merged(.., stated: Cow<'_, str>) -> Cow<'_, str>`         | `fn merged<'value>(.., stated: Cow<'value, str>) -> Cow<'value, str>` |
