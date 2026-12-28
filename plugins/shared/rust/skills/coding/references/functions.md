# [FUNCTIONS]

## [01]-[KEY_EXTRACTION]

Bodies repeated across record types differing only in what they read from each record take that read as `impl Fn(&T) -> K`, one generic body serving every record:

```rust
#[must_use]
fn page<T, K>(
    key: impl Fn(&T) -> K,
    size: NonZero<usize>,
    start: Option<K>,
    rows: &[T],
) -> (&[T], Option<K>)
where
    K: Ord,
{
    let first = start.map_or(0, |key_at_start| rows.partition_point(|row| key(row) < key_at_start));
    let remaining = &rows[first..];
    let (page, later) = remaining.split_at(remaining.len().min(size.get()));
    (page, later.first().map(key))
}
```

`page(|order| order.id, size, start, &orders)` returns the first unread key. The next call starts at that key or the next higher one if the row was removed. Sort by a unique key, pairing a repeated sort key with a unique field (`|order| (order.placed, order.id)`). Read every page from the same snapshot when the result must describe one revision.

## [02]-[RULE_TABLES]

Group rules by the case that selects them when building the policy. A request reads the applicable rules directly.

```rust
pub struct Rule {
    pub field: Field,
    pub accepts: fn(&Parcel) -> bool,
}

pub fn refusals<'a>(rules: &'a EnumMap<Carrier, Vec<Rule>>, carrier: Carrier, parcel: &'a Parcel)
    -> impl Iterator<Item = Field> + use<'a>
{
    rules[carrier]
        .iter()
        .filter(move |rule| !(rule.accepts)(parcel))
        .map(|rule| rule.field)
}
```

- `Carrier` derives `Enum` and `Field` is `Copy`. An empty rule list accepts every parcel, and a caller can collect all refusals or stop at the first
- Noncapturing closures coerce to the `fn` column. Pass run-time limits to that function when one policy reads multiple limits
- For fixed findings that themselves name the complete rule set, iterate `VariantArray::VARIANTS` and give each case its predicate in one exhaustive match

## [03]-[RETURNED_CLOSURES]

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

## [04]-[COMPOSITION_ROOT]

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

## [05]-[BORROWS]

Arguments evaluate left to right. An implicit `&mut self` receiver can reserve a two-phase borrow (`items.push(items.len())`). An explicit `&mut` argument cannot use that reservation.

Signatures take the narrowest borrow a body reads and name each borrow a result keeps:
- Parameters reaching a value through `Deref` alone (box, guard, `F: DerefMut<Target = T>`) take `&T` or `&mut T`, coerced at the call
- Optional borrowed parameters take `Option<&T>` from `as_ref()` or `as_deref()`, as `&Option<T>` refuses a caller holding `Option<&T>`
- Name the lifetime an output borrows when elision is ambiguous or selects the receiver. Rust 2024 return-position `impl Trait` captures in-scope lifetimes unless a `use<..>` bound narrows capture
- Use `for<'loan> FnOnce(&'loan mut State) -> R` to lend state for one call and return a result independent of that loan. Use `for<'loan> Fn(&'loan Input) -> &'loan Output` when each call returns a view of its own input
- Borrow separate fields directly when they are independent. For one slice use `split_at_mut` when a boundary divides it or `get_disjoint_mut` when run-time indices must be in bounds and disjoint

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
