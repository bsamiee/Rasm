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
- One richer type replaces thin ones: a payload enum a closed trait-object hierarchy, and an `Option` field the variants a consumer collapses into it
- `Id<T>(NonZero<u64>, PhantomData<fn() -> T>)` replaces per-entity ids, `derive_where` adds no `T` bound, and the niche keeps `Option<Id<T>>` 8 bytes

## [02]-[FUNCTIONS]

Signatures run from behavior through configuration to data, so a closure capturing leading arguments applies the rest, and inline closures go last:

```rust
pub trait Rule = Fn(&Decimal) -> bool + Copy;
pub fn above(limit: Decimal) -> impl Rule { move |total| limit < *total }
pub fn totals(rule: impl Rule, window: Range<usize>, orders: &[Order]) -> impl Iterator<Item = Decimal> {
    orders.iter().map(Order::total).filter(rule).get(window)
}
```

- `type Pricing = impl Fn(&Order) -> Decimal` (`type_alias_impl_trait`) names a `#[define_opaque]` factory's closure, so a field holds it unboxed
- Parameters state what no other argument holds, and those a caller could swap or leave at a default take names through a `#[bon::builder]` fn
- Named `let` steps before a chain or scrutinee hold a read pass ahead of a write, a state-advancing call (`next()`), and a lookup a fallback mutates
- Closures more than one site calls bind by `let`, the fn's lifetime on each parameter they return, and a body called once stays at its call
- Copies cover only what a result keeps: `into_iter()` moves owned sources, `Cow` borrows until its first write, `mem::replace` reads a slot it sets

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
- Pulling one variant of a foreign enum is its arm beside one arm listing the rest, its `Result` accessor (`as_dict()?`) serving `?` alone
- Tests on a binding move into its arm (`X(v) => test(v).then_some(v)`) when failure yields `None`, and a flag adjusting a value is a guard arm
- Flags a caller names become an enum, a computed boolean the fact it reads (`a.cmp(&b)`, `0..18`, `Some(_)`), and a threshold a derived `Ord` rank
- Patterns nest to fields an arm reads, `deref_patterns` crossing `Box` and `Vec` (`Not(All([first, ..]))`), and guards derive the rest by `&& let`
- Cases share an arm or table row only where each input keeps its result, and rows hold it as data (`ControlFlow<B>`) for `map_continue` to complete

## [04]-[ITERATION]

Traversals are adapters, unfolds, folds, and recursion schemes, and recursion past a depth its parser caps runs under `#[stacksafe::stacksafe]`:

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

- `try_expand_and_collapse` folds `MappableFrame` layers on a heap stack, and deep trees sit in an arena, as `Box` and `Vec` drops recurse
- Searches open with `seen.insert(node).then(|| ..)?` and recurse through `find_map`, marks staying, while a path walk removes its node on exit
- Ordered events append to one `Vec`, where `len()` marks a position and a range an interval, in place of a counter and a set or list per key
- Cursors no adapter names are a `gen` block (`gen_blocks`) owning its state in place of an `Iterator` struct, yielding each item before expanding it
- `become f(..)` (`explicit_tail_calls`) reuses the caller's frame when signatures match, and `extern "tail" fn` pairs (`rust_tail_cc`) lift that rule

Adapter families replace each loop shape:

| [INDEX] | [FAMILY]  | [MEMBERS]                                                     | [SELECTION]                                                  |
| :-----: | :-------- | :------------------------------------------------------------ | :----------------------------------------------------------- |
|  [01]   | Unfold    | `successors`, `itertools::iterate`, `gen` blocks              | `successors` ends at the first `None` step                   |
|  [02]   | Thread    | `scan`, `map_while`, `try_fold` over `ControlFlow`, `fold_ok` | `scan` emits each state, `try_fold` runs the fallible step   |
|  [03]   | Neighbors | `array_windows`, `map_windows`, `coalesce`, `chunk_by`        | `coalesce` keeps a pair apart through `Err((a, b))`          |
|  [04]   | Split     | `into_grouping_map_by`, `partition_map`, `multiunzip`         | One pass folds per key or fills every output                 |
|  [05]   | Merge     | `merge_join_by`, `kmerge_by`, `entry(key).or_insert_with`     | Sorted inputs join by `Ordering`, fallbacks fill absent keys |
|  [06]   | Select    | `exactly_one`, `collect_array`, `find_or_first`, `k_smallest` | Errors hold the surplus, `find_or_first` falls back to first |
|  [07]   | Parallel  | `map_init`, `fold` then `reduce`, `try_reduce`                | `map_init` builds scratch once per rayon job                 |
|  [08]   | Reduce    | `sum`, `product`, `fold`                                      | Empty float `sum` is `-0.0`, output totals fold from `0.0`   |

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
- Checks finish before any copy or allocation, in an order callers rely on, and a factory returns the work as `Result<impl FnOnce(A) -> B, E>`
- `try bikeshed Result<T, E> { .. }` (`try_blocks_heterogeneous`) scopes `?` to one expression, each `?` converting through a thiserror `#[from]`
- Lifts name what a conditional decides: `then` defers a value, `bool::ok_or` names a failure, `then_some(v).map_or_else(f, Ok)` a fallible fallback
- `try_collect`, `[T; N]::try_map`, and `EnumMap::try_map` stop at the first failure, and `Itertools` in scope makes `try_collect` take `::<_, C, _>`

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

Repetition collapses into one derive, one table, one fn, one generic, or one macro, in that order, and one concept keeps one spelling:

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

- `#[derive(Columns)]` (`macro_derive`) writes names and a row constructor sized by `${count}` (`macro_metavar_expr`), `${concat}` replacing `paste`
- Generics over `const N: usize` or a `ConstParamTy` enum (`min_adt_const_params`) replace one type or function per arity or kind
- Derives replace hand impls: strum `EnumString`, `IntoStaticStr`, `VariantArray`, `EnumTryAs`, derive_more `From`, `Add`, `Sum`, serde `try_from`
- Repeated field attributes are one `serde_with::apply`, `skip_serializing_none`, or `rename_all_fields`, and `Option` needs no `#[serde(default)]`

## [08]-[SMELLS]

Each smell rebuilds into the form its section states, and adapters swapped inside a kept smell leave it in place:

| [INDEX] | [SMELL]                                                            | [REBUILD]                                                          |
| :-----: | :----------------------------------------------------------------- | :----------------------------------------------------------------- |
|  [01]   | Struct per state repeating shared fields (`PaidOrder`)             | `Order<S>`, `..self` retyping (`type_changing_struct_update`)      |
|  [02]   | Kind enum listed beside its payload enum, a getter per column      | `EnumDiscriminants`, `EnumMap<Column, f64>` built by `try_map`     |
|  [03]   | Newtype with no invariant, quantity unwrapped before arithmetic    | Foreign (`Decimal`) or checked type, unwrapped at the raw call     |
|  [04]   | One-implementor trait, unit struct per strategy, one-variant error | Inherent `impl`, closure, `cmp::Reverse`, crate error variant      |
|  [05]   | Same `Option` field in each variant, `Option`s read together       | Field beside the sum, one `Option` of a record                     |
|  [06]   | `kind: &'static str` field, `match s.as_str() { "2.0" => .. }`     | Fieldless enum, `EnumString` or winnow `dispatch!` at the boundary |
|  [07]   | `if let .. { Some(x) } else { None }`, `let else` returning `None` | `?` on the `Option`, `find_map(Entity::try_as_line)`               |
|  [08]   | `if a == b { x } else { y }`, `else if` chain over one value       | `a.cmp(&b)`, ranges, `max`, `clamp`, `abs_diff`, `saturating_sub`  |
|  [09]   | `while let` popping a hand-kept `pending` stack                    | `find_map` search, `stacksafe` fold, or `try_expand_and_collapse`  |
|  [10]   | `while` threading an accumulator, `fold` into `last_mut()`         | `become` tail call, `try_fold`, `coalesce`, `into_grouping_map_by` |
|  [11]   | Out-parameter, `RefCell` scratch, `let mut` declared for one arm   | Returned record, `[T; N]`, `map_init`, the arm's `&mut Vec::new()` |
|  [12]   | `if cond { write(..)?; }` runs, `for_each` merges                  | Plan of `then_some` items, one `try_for_each` runs it              |
|  [13]   | `fold` returning a `mut` state, `for_each` assigning zipped slots  | `for` mutating the owned buffer, `out.iter_mut().set_from(values)` |
