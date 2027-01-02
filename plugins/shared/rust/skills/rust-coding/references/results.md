# [RESULTS]

## [01]-[CHECKS]

An order reports both duplicate lines and references to missing lines. Both findings use the line identifiers in the order.

```rust
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum Refusal {
    #[error("{sku} is listed more than once")]
    Duplicate { sku: Sku },
    #[error("{sku} bundles {missing}, which the order does not list")]
    Unresolved { sku: Sku, missing: Sku },
}

pub fn accepted(order: Order) -> Result<Order, NEVec<Refusal>> {
    let listed = order.lines.iter().map(|line| line.sku).collect::<BTreeSet<_>>();
    let repeated = order.lines.iter().map(|line| line.sku).duplicates().map(|sku| Refusal::Duplicate { sku });
    let unresolved = order.lines.iter().flat_map(|line| {
        line.bundles.iter()
            .filter(|&missing| !listed.contains(missing))
            .map(move |&missing| Refusal::Unresolved { sku: line.sku, missing })
    });
    NEVec::try_from_vec(repeated.chain(unresolved).collect()).map_or(Ok(order), Err)
}
```

`Order` holds lines with a `Copy` SKU and a list of referenced SKUs. Return the original order on success or a nonempty collection of refusals.
- `Itertools::duplicates` yields each repeated `Hash` key once however often it repeats, `duplicates_by` a key read from each item
- Refusals naming every match build as `matches.try_into_nonempty_iter().map(|skus| <Variant> { skus: skus.collect() })`
- Nested records return their checks' iterator to the parent's check, and the top level alone collects
- Rules are checked by the stage holding every value they read, a rule over a default checked where the default is filled
- Keep a nonempty collection of per-item failures with each item identity beside its source. Collect an existing `NonEmptyIterator` through `FromNonEmptyIterator`, or lift a `Vec` through `NEVec::try_from_vec`
- Render diagnostics with the failed value's formatter, such as `uom` `into_format_args`, `ByteSize` or alternate `SignedDuration` formatting

## [02]-[CONSTRUCTION]

Bids join a checked price and a checked volume, and a form refusing both reaches its caller with both refusals:

```rust
impl Bid {
    #[must_use]
    pub fn from_form(form: &BidForm) -> Validated<Self, BidError> {
        let price = Validated::from(Price::try_new(form.price).map_err(BidError::from));
        let volume = Validated::from(Volume::try_new(form.volume).map_err(BidError::from));
        price.map2(volume, |price, volume| Self { unit: form.unit, price, volume })
    }
}
```

`BidForm` holds a `unit` and raw values `nutype` types `Price` and `Volume` check, and `BidError` takes each refusal through `#[from]`:
- Field checks each return `Validated<T, E>`, as a `&mut Vec<E>` sink beside an `Option<T>` return hides refusals from the signature
- `map2` runs its closure only when both parts pass, and otherwise returns every failure in argument order
- Joins past four parts nest a `map4` result as one operand of the next `map2`
- `Validated` holds no `and_then` and implements no `Try`, `ok()` converting it to `Result<T, NEVec<E>>` for `?`
- `Result<T, NEVec<E>>` values join through `map_or_else(Validated::Fail, Validated::Good)`, and `Validated::from` takes a one-error `Result`
- Functions every caller joins return `Validated`, and functions callers bind return `Result<T, NEVec<E>>`

## [03]-[TRAVERSAL]

Schedules resolve the unit of each block, refusing every block whose unit the registry lacks:

```rust
#[must_use]
pub fn units<'registry>(registry: &'registry Registry, blocks: &[Block]) -> Validated<Vec<&'registry Unit>, RegistryError> {
    blocks.iter().map(|&Block { unit }| registry.units.get(&unit).ok_or(RegistryError::Refused { unit, reason: Reason::Missing })).collect()
}
```

`Registry` holds `units` keyed by the `unit` each `Block` names. Consumers read the found units with no second lookup, and empty `blocks` pass:
- Items yielding `Validated` collect the same way, each item's failures appended in item order
- `Validated` implements `Sum` over `Result` and `Validated` items, a total holding every failure of its terms
- Foreign batch calls stopping at their first failure run once per item, every item's failure joining

## [04]-[BINDING]

Steps reading a joined value bind it through `.ok()?`, and later dependent steps bind through `?`:

```rust
impl Placed {
    pub fn from_form(headroom: &BTreeMap<UnitId, u32>, form: &BidForm) -> Result<Self, NEVec<BidError>> {
        let bid = Bid::from_form(form).ok()?;
        let refused = |reason| BidError::Refused { unit: form.unit, reason };
        let held = headroom.get(&form.unit).ok_or_else(|| refused(Reason::Missing))?;
        let left = held.checked_sub(bid.volume.into_inner()).ok_or_else(|| refused(Reason::Short))?;
        Ok(Self { bid, left })
    }
}
```

`Placed` holds the bid and its headroom `left`, `Volume` is `Copy`, and `impl From<BidError> for NEVec<BidError>` converts each error at `?`:
- One closure builds every refusal of the unit, and each step names the reason its absence or underflow means
- Absence becomes a default (`unwrap_or_default`) only where the domain defines one, a unit with no headroom being a refusal

## [05]-[EARLY_EXIT]

Folds stopping with a value run through `try_fold` over `ControlFlow`, `Continue` holding the accumulator and `Break` the exit:

```rust
pub fn first_over(budget: u64, costs: &[u64]) -> ControlFlow<usize, u64> {
    costs.iter().enumerate().try_fold(budget, |left, (index, &cost)| {
        left.checked_sub(cost).map_or(ControlFlow::Break(index), ControlFlow::Continue)
    }).map_continue(|left| budget - left)
}
```

Spend against the remaining budget with `checked_sub`. `Break` holds the first unpayable index. `Continue` holds the total spent.
- `?` on a `ControlFlow` returns its `Break`, and an outer fold or a recursive walk stops at the first `Break` an inner one returns
- Results convert through `r.map_or_else(|e| ControlFlow::Break(Err(e)), ControlFlow::Continue)?`, as `ControlFlow` takes no `Result` residual
- `break_ok` and `continue_ok` convert the outcome into a `Result`
- `into_value` under `control_flow_into_value` reads a `ControlFlow<T, T>`, after `map_break` or `map_continue` gives both sides one type
- Arms each writing one `&mut self` field yield the value in `Continue`, and `.map_continue(|value| self.field = value)` writes it once

## [06]-[REFUSAL_ARMS]

Early exits rebuild by the shape of the value they test, each refusal yielding its carrier before one `?`:

| [INDEX] | [FOUND]                                                          | [REBUILD]                                                       |
| :-----: | :--------------------------------------------------------------- | :-------------------------------------------------------------- |
|  [01]   | Test followed by the operation whose success it predicts        | Bind the operation's checked result once and map its residual  |
|  [02]   | `if !eligible { return Err(reason); }` for a standalone rule   | `eligible.ok_or(reason)?`                                      |
|  [03]   | `let [a, b] = &xs[..] else { return Err(e) };`                   | `let [a, b] = xs.as_array::<2>().ok_or(e)?;`                    |
|  [04]   | `let Some(x) = f()? else { return Ok(None) }; rest(x).map(Some)` | `f()?.map(rest).transpose()`                                    |
|  [05]   | `match r { Ok(v) => v, Err(e) => return Err(f(e)) }`             | `r.map_err(f)?`                                                 |
|  [06]   | `try { let l = open().await?; (l.local_addr()?, l) }`            | `open().await.and_then(\|l\| l.local_addr().map(\|a\| (a, l)))` |

Each exit takes the form its pattern states:
- Use one match when a pattern both recognizes and extracts the payload and no accessor supplies it. Let the arms produce the typed outcome directly
- Variants inside an array view are `match view { [Item::A { path, .. }] => Ok(path), _ => Err(..) }?`, as `let` refuses refutable patterns
- Ends, map entries, and non-empty vectors bind through `first().zip(last())`, `get(key)`, and `NEVec::try_from_vec`, then `ok_or(..)?`
- Plain `Err(e)` patterns refused by a variant read `result.err().ok_or(Refusal::Unexpected)?`
- Second successes (a fast path, an empty input) are `map_or_else(|| Ok(default), rest)` or one `match` whose arm holds the continuation

## [07]-[SUBJECTS]

Subject enums write each subject's text once, a subject holding a datum (`Frame(usize)`) stating its own format, and the variant holding them writes the relation's words once:

```rust
#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "kebab-case")]
pub enum Absent {
    Thread,
    #[display("frame {_0}")]
    Frame(usize),
    Exception,
}

#[derive(Debug, thiserror::Error)]
pub enum SessionError {
    #[error("{0} absent")]
    Absent(Absent),
    #[error(transparent)]
    File(#[from] io::Error),
}
```

Callers branching on absence match `SessionError::Absent(_)` once, and a remedy reading the subject matches `Absent` alone:
- Subjects holding a datum stay cases of the one subject enum, as a datum split into a variant of its own repeats the relation's words
- One-field subjects with no format of their own print the datum alone
