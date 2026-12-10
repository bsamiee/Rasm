# [RUST]

Functional, expression-oriented Rust on nightly edition 2024: shapes, signatures, decisions, traversals, failures, effects, and derivation.

## [01]-[SHAPES]

Each concept is one product of what every state shares, generic over a sum of its states, and the inherent `impl` is its namespace:

```rust
#[derive(EnumDiscriminants, From, TryInto)]
#[strum_discriminants(name(Stage), derive(PartialOrd, Ord, Hash, Enum, VariantArray))]
pub enum State {
    Draft,
    Placed(Placed),
    Paid(Paid),
    Cancelled(Reason),
}
pub struct Order<S = State> {
    pub id: Id<Order>,
    pub lines: NEVec<Line>,
    pub state: S,
}
impl<S> Order<S> {
    pub fn total(&self) -> Decimal { self.lines.iter().map(Line::total).sum() }
    pub fn advanced<E, T: From<(S, E)>>(self, event: E) -> Order<T> { Order { state: (self.state, event).into(), ..self } }
    pub fn narrowed<T: TryFrom<S>>(self) -> Result<Order<T>, T::Error> { Ok(Order { state: self.state.try_into()?, ..self }) }
}
```

- Declared shapes hold an invariant a constructor or decoder enforces, name cases consumers match, or own operations, and types read once are inferred
- Mirrors of an owner go: checked fields validate in its own `Deserialize`, struct update replaces a `Patch`, and `default_field_values` an `Options`
- `EnumDiscriminants` derives `Stage` in place of a hand-listed kind enum, and `EnumMap<Stage, V>` replaces a field per kind
- One richer type replaces many thin ones: a state parameter a struct per state, and a payload enum a closed trait-object hierarchy
- `Id<T>(NonZero<u64>, PhantomData<fn() -> T>)` replaces per-entity ids, `derive_where` adds no `T` bound, and the niche keeps `Option<Id<T>>` 8 bytes
- `advanced` and `narrowed` retype `Order<S>` through `From<(S, E)>` and derived `TryFrom`, `..self` moving the rest (`type_changing_struct_update`)

## [02]-[FUNCTIONS]

Signatures run from behavior through configuration to data, so a closure capturing leading arguments applies the rest, and factories return closures:

```rust
pub trait Rule = Fn(&Decimal) -> bool + Copy;
pub fn above(limit: Decimal) -> impl Rule { move |total| limit < *total }
pub fn totals(rule: impl Rule, window: Range<usize>, orders: &[Order]) -> impl Iterator<Item = Decimal> {
    orders.iter().map(Order::total).filter(rule).get(window)
}
```

- Paths fill slots of their arity: `Order::total` maps borrows, `map(State::Paid)` constructs, and `filter(rule)` takes a `trait_alias` bound
- Returned `impl Trait` captures every lifetime in scope, `+ use<'a>` lists the borrows it holds, and `+ use<>` borrows none
- `type Pricing = impl Fn(&Order) -> Decimal` (`type_alias_impl_trait`) names a `#[define_opaque]` factory's closure, so a field holds it unboxed
- Arguments a caller could swap unnoticed or leave at a default take names through a `#[bon::builder]` fn, never a record

## [03]-[BRANCHING]

Decisions are one `match` over typed facts, and each boolean spelling rebuilds into a variant, a pattern, a lift, or a rank:

```rust
impl Order {
    pub fn decided(&self, command: Command, now: Timestamp) -> Result<(State, Vec<Effect>), Refused> {
        match (&self.state, command) {
            (State::Draft, Command::Place) => Ok((Placed { at: now }.into(), vec![Effect::Reserve(self.id)])),
            (State::Placed(_), Command::Settle(receipt)) if let Some(change) = receipt.change(self.total()) =>
                Ok((Paid { at: now, receipt }.into(), vec![Effect::Refund(change)])),
            (State::Draft | State::Placed(_), Command::Cancel(reason)) => Ok((reason.into(), vec![Effect::Release(self.id)])),
            (State::Paid(_) | State::Cancelled(_), command)
            | (State::Draft, command @ Command::Settle(_))
            | (State::Placed(_), command @ (Command::Place | Command::Settle(_))) => Err(Refused(command)),
        }
    }
}
```

- Refusal arms list each refused pair and bind `command @` for the error, so a new variant or a failed `if let` guard reaches one of them
- Flags a caller names become an enum, and a computed boolean gives way to the fact it hides (`a.cmp(&b)`, `0..18`, `Some(_)`)
- Values a comparison picks come from `max`, `min`, `clamp`, `abs_diff`, `saturating_sub`, or `max_by_key`
- Derived `Ord` ranks variants (`stage >= Stage::Placed`), and values no rank derives sit in one `EnumMap` keyed by the kind
- Predicate algebras are leaves beside `Not(Box<Self>)` and `All(Vec<Self>)` folded by one `holds`, and `deref_patterns` match through each `Box`

## [04]-[ITERATION]

Traversals are adapters, unfolds, folds, and recursion schemes, and direct recursion serves a proven-small depth alone:

```rust
pub struct Bundle(pub Either<Decimal, Vec<Self>>);
impl MappableFrame for Bundle {
    type Frame<X> = Either<Decimal, Vec<X>>;
    fn map_frame<A, B>(frame: Self::Frame<A>, f: impl FnMut(A) -> B) -> Self::Frame<B> { frame.map_right(|parts| parts.into_iter().map(f).collect()) }
}
pub fn priced(bundle: &Bundle) -> Result<Decimal, Overflow> {
    try_expand_and_collapse::<Bundle, _, _, _>(
        bundle,
        |Bundle(node)| Ok(node.as_ref().map_either(|&price| price, |parts| parts.iter().collect())),
        |frame| frame.either(Ok, |prices| prices.into_iter().try_fold(Decimal::ZERO, Decimal::checked_add).ok_or(Overflow)),
    )
}
```

- `MappableFrame` encodes a higher-kinded frame as a GAT, and `try_expand_and_collapse` keeps pending children on a heap stack
- Owned `Box` and `Vec` trees drop recursively and overflow at depths the heap stack serves, so deep trees keep nodes in an arena
- `become f(..)` (`explicit_tail_calls`) reuses the caller's frame when signatures match, and `extern "tail" fn` pairs (`rust_tail_cc`) lift that rule
- Cursors no adapter names are one `gen` block (`gen_blocks`) holding the one `while let` that yields on pull, in place of an `Iterator` struct

Adapter families replace each loop shape:

| [INDEX] | [FAMILY]  | [MEMBERS]                                                   | [SELECTION]                                            |
| :-----: | :-------- | :---------------------------------------------------------- | :----------------------------------------------------- |
|  [01]   | Unfold    | `successors`, `itertools::iterate`, `gen` blocks            | `successors` ends at the first `None` step             |
|  [02]   | Thread    | `scan`, `map_while`, `try_fold` over `ControlFlow`          | `scan` emits each state, `try_fold` returns at `Break` |
|  [03]   | Neighbors | `array_windows`, `map_windows`, `coalesce`, `chunk_by`      | `coalesce` keeps a pair apart through `Err((a, b))`    |
|  [04]   | Split     | `into_grouping_map_by`, `partition_map`, `multiunzip`       | One pass folds per key or fills every output           |
|  [05]   | Merge     | `merge_join_by`, `kmerge_by`                                | Sorted inputs join by `Ordering`                       |
|  [06]   | Select    | `exactly_one`, `collect_array`, `k_smallest_relaxed_by_key` | Errors hold the surplus, `collect_array` checks length |
|  [07]   | Parallel  | `map_init`, `fold` then `reduce`, `try_reduce`              | `map_init` builds scratch once per rayon job           |

## [05]-[FAILURE]

Absence is `Option`, an expected failure is a variant of one typed error, independent failures accumulate, and a broken invariant panics:

```rust
pub fn read(form: &Form) -> Result<Order, NEVec<OrderError>> {
    let (head, tail) = form.lines.split_first();
    let id = form.id.parse::<NonZero<u64>>().map(Id::from).map_err(OrderError::from);
    let tail = tail.iter().map(Line::read).collect();
    Validated::from(id).map3(Line::read(head).into(), tail, |id, head, tail| Order { id, lines: NEVec::from((head, tail)), state: State::Draft }).ok()
}
```

- `map3` joins every failure of independent steps into an `NEVec<E>` through `ok()`, and a step reading an earlier value crosses through `ok()?`
- `Form` decodes its lines as an `NEVec`, so `split_first` and `NEVec::from((head, tail))` rebuild one with no `Empty` variant
- `try bikeshed Result<T, E> { .. }` (`try_blocks_heterogeneous`) scopes `?` to one expression, each `?` converting through a thiserror `#[from]`
- Lifts name what a conditional decides: `then` defers a value, `then_some` builds it eagerly, and `bool::ok_or` names the failure `false` means
- `try_collect`, `[T; N]::try_map`, and `EnumMap::try_map` traverse into a `Result`, stopping at the first failure

## [06]-[EFFECTS]

Pure transitions return effects as data, one shell interprets them, and dependencies enter as capability parameters:

```rust
pub async fn run(
    apply: impl AsyncFn(Effect) -> Result<(), GatewayError>,
    bound: NonZero<usize>,
    order: Order,
    commands: impl Stream<Item = (Command, Timestamp)>,
) -> Result<Order, Halt> {
    let step = async |order: Order, (command, now)| {
        let (state, effects) = order.decided(command, now)?;
        stream::iter(effects).map(Ok).try_for_each_concurrent(bound.get(), |effect| apply(effect)).await?;
        Ok::<_, Halt>(Order { state, ..order })
    };
    commands.map(Ok).try_fold(order, step).await
}
```

- `async |..|` closures lend captures to each future they return, and a trait's `async fn` takes `Send` at use (`G: Gateway<apply(..): Send>`)
- Independent effects run concurrently: `try_join!` stops at the first `Err`, `buffered(n)` keeps input order, `buffer_unordered(n)` completion order
- Scopes own their effects: a `JoinSet` aborts its tasks on drop, `thread::scope` lends borrows and joins on return, and `DropGuard` releases on drop

## [07]-[DENSITY]

Repetition collapses into one derive, one table, one generic, or one macro, in that order:

```rust
macro_rules! Columns {
    derive() ($(#[$meta:meta])* $vis:vis struct $name:ident { $($field_vis:vis $field:ident: f64),+ $(,)? }) => {
        impl $name {
            pub const NAMES: [&str; ${count($field)}] = [$(stringify!($field)),+];
            pub const fn from_row([$($field),+]: [f64; ${count($field)}]) -> Self { Self { $($field),+ } }
        }
    };
}
```

- `#[derive(Columns)]` (`macro_derive`) writes a name table and a row constructor, and `${count}` (`macro_metavar_expr`) sizes both arrays
- `${index()}` and `${len()}` number repetitions, and `${concat(..)}` (`macro_metavar_expr_concat`) builds identifiers in place of `paste`
- Generics over `const N: usize` or a `ConstParamTy` enum (`min_adt_const_params`) replace one type or function per arity or kind
- Derives replace hand impls: strum `EnumString`, `VariantArray`, `EnumTryAs`, and derive_more `From`, `TryInto`, `IsVariant`, `Add`, `Sum`

## [08]-[SMELLS]

Each smell rebuilds into the form its section states:

| [INDEX] | [SMELL]                                                          | [REBUILD]                                                          |
| :-----: | :--------------------------------------------------------------- | :----------------------------------------------------------------- |
|  [01]   | Struct per state repeating shared fields (`PaidOrder`)           | `Order<S>` over the state payload, `..self` retyping               |
|  [02]   | `RawOrder`, `OrderDto`, `OrderPatch` mirroring an owner          | Owner's `Deserialize` over checked fields, struct update           |
|  [03]   | `OrderId`, `AccountId` newtypes around one carrier               | `Id<T>` branded by `PhantomData<fn() -> T>`                        |
|  [04]   | Kind enum listed beside its payload enum, a getter per column    | `EnumDiscriminants`, `EnumMap<Column, f64>` built by `try_map`     |
|  [05]   | Newtype with no invariant, read through `.0` at each use         | Foreign type (`Decimal`, `NonZero<u64>`) or a checked newtype      |
|  [06]   | Trait with one implementor, unit struct per strategy (`ByPrice`) | Inherent `impl`, closure parameter, `cmp::Reverse`                 |
|  [07]   | Record built once to pass arguments to the next call             | `#[bon::builder]` fn, or a tuple the next step destructures        |
|  [08]   | Same `Option` field in each variant, `Option`s read together     | Field beside the sum, one `Option` of a record                     |
|  [09]   | `kind: &'static str` field, `match s.as_str() { "2.0" => .. }`   | Fieldless enum, `EnumString` or winnow `dispatch!` at the boundary |
|  [10]   | `if let .. { Some(x) } else { None }`, `let else` returning      | `?` on the `Option`, `find_map(Entity::try_as_line)`               |
|  [11]   | `if a == b { x } else { y }`, `else if` chain over one value     | `match a.cmp(&b)`, range patterns, `max`, `clamp`                  |
|  [12]   | `loop` popping a hand-kept `parents` stack                       | `try_expand_and_collapse` over a `MappableFrame`                   |
|  [13]   | `while` threading an accumulator, `fold` into `last_mut()`       | `become` tail call, `try_fold`, `coalesce`, `into_grouping_map_by` |
|  [14]   | `&mut` out-parameters, `RefCell` scratch in a callback           | Returned record or `[T; N]`, rayon `map_init`                      |
|  [15]   | `if cond { write(..)?; }` runs, `for_each` merges                | Plan of `then_some` items, one `try_for_each` runs it              |
