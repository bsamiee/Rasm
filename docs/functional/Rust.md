# [RUST]

Functional, expression-oriented Rust on nightly edition 2024: shapes, signatures, decisions, traversals, failures, effects, and derivation.

## [01]-[SHAPES]

Each concept is one product of what every state shares beside a sum of its states, and the inherent `impl` is its namespace:

```rust
#[derive_where(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Id<T>(NonZero<u64>, PhantomData<fn() -> T>);
#[derive_const(Clone, PartialEq, Default)]
#[derive(Debug, Copy, Eq, PartialOrd, Ord, Add, Sum)]
pub struct Cents(pub u64);
#[derive(Debug, Clone, PartialEq, EnumDiscriminants, From, TryUnwrap)]
#[strum_discriminants(name(Stage), derive(PartialOrd, Ord, Hash, Enum, VariantArray))]
pub enum State {
    Draft,
    Placed(Placed),
    Paid(Paid),
    Cancelled(Reason),
}
#[derive(Debug, Clone, PartialEq)]
pub struct Order<S = State> {
    pub id: Id<Order>,
    pub account: Id<Account>,
    pub lines: NEVec<Line>,
    pub state: S,
}
impl<S> Order<S> {
    pub fn total(&self) -> Cents { self.lines.iter().map(Line::total).sum() }
}
impl Order<Placed> {
    pub fn paid(self, receipt: Receipt, at: Timestamp) -> Order<Paid> { Order { state: Paid { at, receipt }, ..self } }
}
```

- `Id<Order>` brands one carrier per owner, `derive_where` derives with no bound on `T`, and the `NonZero` niche keeps `Option<Id<T>>` at 8 bytes
- `impl<S>` answers every state and `impl Order<Placed>` holds one state's moves, `..self` retyping the rest (`type_changing_struct_update`)
- `EnumDiscriminants` derives `Stage` to key an `EnumMap<Stage, V>`, `From` lifts payloads, and `derive_const` runs `==` in `const` items

## [02]-[FUNCTIONS]

Methods take their subject first, factories take configuration and return a closure, and each function's arity fits the slot it fills:

```rust
pub trait Rule = Fn(&Order) -> bool + Copy;
pub fn above(limit: Cents) -> impl Rule { move |order| order.total() > limit }
pub fn curried<A: Copy, B, C>(f: impl Fn(A, B) -> C + Copy) -> impl Fn(A) -> impl Fn(B) -> C { move |a| move |b| f(a, b) }
pub trait Orders: IntoIterator<Item = Order> + Sized {
    fn matching(self, rule: impl Rule, page: Page) -> impl Iterator<Item = Order> { self.into_iter().filter(rule).skip(page.offset).take(page.limit.get()) }
}
impl<I: IntoIterator<Item = Order>> Orders for I {}
pub fn capped(orders: Vec<Order>, cap: Cents) -> Vec<Cents> { orders.matching(above(Cents(100)), Page { offset: 20, .. }).map(|order| order.total()).map(curried(Ord::min)(cap)).collect() }
```

- `Orders::matching(orders, ..)` and `orders.matching(..)` run one body, and paths fill slots of their arity (`map(Line::total)` over borrows)
- `impl Fn(A) -> impl Fn(B) -> C` (`impl_trait_in_fn_trait_return`) curries unboxed, so `curried(Ord::min)(cap)` applies one argument
- Argument lists past 3 become a record with field defaults (`limit: NonZero<usize> = NonZero::new(50).unwrap()`) or a `#[bon::builder]` fn
- Overload sets are one trait with `type Out` (`found` on an `Id` or an `[Id; N]`), and `+ use<'a>` lists the borrows a returned `impl Trait` holds

## [03]-[BRANCHING]

Decisions are one `match` over typed facts, and each boolean spelling rebuilds into a variant, a pattern, a lift, or a rank:

```rust
impl Order {
    pub fn decided(&self, command: Command, now: Timestamp) -> Result<(State, Vec<Effect>), Refused> {
        match (&self.state, command) {
            (State::Draft, Command::Place) => Ok((Placed { at: now }.into(), vec![Effect::Reserve(self.id)])),
            (State::Placed(_), Command::Settle(receipt)) if let Some(change) = receipt.change(self.total()) => Ok((Paid { at: now, receipt }.into(), vec![Effect::Refund(change)])),
            (State::Draft | State::Placed(_), Command::Cancel(reason)) => Ok((reason.into(), vec![Effect::Release(self.id)])),
            (State::Paid(_) | State::Cancelled(_), _) | (State::Draft, Command::Settle(_)) | (State::Placed(_), Command::Place | Command::Settle(_)) => Err(Refused(command)),
        }
    }
}
```

- Refusal arms name each refused pair, `_` only where a terminal state refuses any command, so a new variant or a failed `if let` guard lands there
- Caller-named flags become an enum, derived `Ord` ranks variants (`stage >= Stage::Placed`), and `if` stays only to pick 1 of 2 values
- Predicate algebras are leaves beside `Not(Box<Self>)` and `All(Vec<Self>)` folded by one `holds`, and `deref_patterns` match through each `Box`

## [04]-[ITERATION]

Traversals are generators, unfolds, folds, and recursion schemes, and a loop body exists only inside a `gen` block:

```rust
pub gen fn frames(mut rest: &[u8]) -> Result<&[u8], Truncated> {
    while let [declared, body @ ..] = rest {
        let Some((frame, tail)) = body.split_at_checked(usize::from(*declared)) else { return yield Err(Truncated { declared: *declared }) };
        yield Ok(frame);
        rest = tail;
    }
}
pub struct Bundle(pub Either<Cents, Vec<Self>>);
impl MappableFrame for Bundle {
    type Frame<X> = Either<Cents, Vec<X>>;
    fn map_frame<A, B>(frame: Self::Frame<A>, f: impl FnMut(A) -> B) -> Self::Frame<B> { frame.map_right(|parts| parts.into_iter().map(f).collect()) }
}
impl<'a> Collapsible for &'a Bundle {
    type FrameToken = Bundle;
    fn into_frame(self) -> Either<Cents, Vec<Self>> { self.0.as_ref().map_either(|price| *price, |parts| parts.iter().collect()) }
}
pub fn priced(bundle: &Bundle) -> Result<Cents, Overflow> { bundle.try_collapse_frames(|frame| frame.either(Ok, |prices| prices.into_iter().try_fold(Cents(0), Cents::checked_add).ok_or(Overflow))) }
```

`gen fn` replaces a cursor struct, `return yield` emits a last item and ends, and `MappableFrame` encodes a higher-kinded frame as a GAT that `try_collapse_frames` folds at any depth on a heap stack:

| [INDEX] | [FAMILY]  | [MEMBERS]                                              | [SELECTION]                                            |
| :-----: | :-------- | :----------------------------------------------------- | :----------------------------------------------------- |
|  [01]   | Unfold    | `successors`, `from_fn`, `repeat_with`, `gen`          | `successors` derives each state from the last          |
|  [02]   | Thread    | `scan`, `map_while`, `try_fold` over `ControlFlow`     | `scan` emits each state, `try_fold` returns at `Break` |
|  [03]   | Neighbors | `array_windows`, `map_windows`, `coalesce`, `chunk_by` | `coalesce` keeps a pair apart through `Err((a, b))`    |
|  [04]   | Split     | `into_grouping_map_by`, `partition_map`, `multiunzip`  | One pass folds per key or fills every output           |
|  [05]   | Merge     | `merge_join_by`, `kmerge_by`, `tree_reduce`            | Sorted inputs join by `Ordering`                       |
|  [06]   | Select    | `exactly_one`, `at_most_one`, `k_smallest_by_key`      | Errors hold the surplus items                          |
|  [07]   | Parallel  | `map_init`, `fold` then `reduce`, `try_reduce`         | `map_init` holds one scratch buffer per rayon worker   |

## [05]-[FAILURE]

Absence is `Option`, an expected failure is a variant of one typed error, independent failures accumulate, and a broken invariant panics:

```rust
impl Order {
    pub fn read(form: &Form) -> Result<Self, NEVec<OrderError>> {
        let id = try bikeshed Result<_, OrderError> { Id(NonZero::try_from(form.id.parse::<u64>()?)?, PhantomData) };
        let (id, lines) = Validated::from(id).map2(form.lines.iter().enumerate().map(Line::read).collect(), |id, lines| (id, lines)).ok()?;
        Ok(Self { id, account: form.account, lines: NEVec::try_from_vec(lines).ok_or(OrderError::Empty)?, state: State::Draft })
    }
}
```

`try bikeshed` (`try_blocks_heterogeneous`) scopes `?` to one expression with its own error type, `Validated` has no `and_then` so a dependent step crosses through `ok()?`, one `impl From<E> for NEVec<E>` lets `?` lift a single error, and `Result<T, !>` binds as `let Ok(value) = result` with no panic path:

| [INDEX] | [FAMILY] | [MEMBERS]                                                   | [SELECTION]                                               |
| :-----: | :------- | :---------------------------------------------------------- | :-------------------------------------------------------- |
|  [01]   | Lift     | `then`, `then_some`, `bool::ok_or`, `is_none_or`            | `then` defers the value, `then_some` builds it eagerly    |
|  [02]   | Combine  | `zip`, `zip_with`, `or_else`, `xor`, `Validated::map2`      | `zip` stops at the first `None`, `map2` keeps every error |
|  [03]   | Swap     | `transpose`, `flatten`, `as_deref`, `copied`, `unzip`       | `then(step).transpose()?` runs an optional fallible step  |
|  [04]   | Traverse | `try_collect`, `[T; N]::try_map`, `EnumMap::try_map`, `sum` | `Result` items stop at the first failure                  |
|  [05]   | Convert  | `#[from]`, `#[source]`, `#[error(transparent)]`, `map_err`  | `#[from]` lets `?` wrap a foreign error at the boundary   |

## [06]-[EFFECTS]

Pure transitions return effects as data, one shell interprets them, and dependencies enter as capability parameters:

```rust
pub async fn run(apply: impl AsyncFn(Effect) -> Result<(), GatewayError>, bound: NonZero<usize>, order: Order, commands: impl Stream<Item = (Command, Timestamp)>) -> Result<Order, Halt> {
    let step = async |order: Order, (command, now)| {
        let (state, effects) = order.decided(command, now)?;
        stream::iter(effects).map(Ok).try_for_each_concurrent(bound.get(), |effect| apply(effect)).await?;
        Ok::<_, Halt>(Order { state, ..order })
    };
    commands.map(Ok).try_fold(order, step).await
}
```

- `async |..|` closures lend captures to each future they return, and trait `async fn`s take bounds at use (`G: Gateway<apply(..): Send>`)
- `run_until_cancelled` races a run, `DropGuard::new(value, release)` pairs release with acquisition, and a `JoinSet` collected from futures joins all
- `stream::try_unfold` pages a source, `buffered` keeps input order where `buffer_unordered` drops it, and `thread::scope` lends borrows to threads

## [07]-[DENSITY]

Repetition collapses into one derive, one table, one generic, or one macro, in that order:

```rust
macro_rules! Columns {
    derive() ($(#[$meta:meta])* $vis:vis struct $name:ident { $($field_vis:vis $field:ident: f64),+ $(,)? }) => {
        impl $name {
            pub const NAMES: [&str; ${count($field)}] = [$(stringify!($field)),+];
            pub fn from_row(row: [f64; ${count($field)}]) -> Self { Self { $($field: row[${index()}]),+ } }
        }
    };
}
fn line(input: &mut &str) -> ModalResult<Line> { seq! { Line { sku: alpha1.map(str::to_owned), _: ' ', quantity: dec_uint, _: " @ ", price: dec_uint.map(Cents) } }.parse_next(input) }
```

- `#[derive(Columns)]` (`macro_derive`) writes a name table and row constructor, `${count}` and `${index}` replacing counter recursion
- Derives replace hand impls: strum `EnumString`, `IntoStaticStr`, `VariantArray`, `FromRepr`, and derive_more `From`, `IsVariant`, `Add`, `Sum`

## [08]-[SMELLS]

Each smell rebuilds into the form its section states:

| [INDEX] | [SMELL]                                                                | [REBUILD]                                                    |
| :-----: | :--------------------------------------------------------------------- | :----------------------------------------------------------- |
|  [01]   | `kind: &'static str` discriminating records, `bool` parameters         | Fieldless enum the caller names, `IntoStaticStr` at the wire |
|  [02]   | `if value.is_some() { return }`, `if let .. { Some(x) } else { None }` | `let else`, `find_map(Entity::try_as_line)` from `EnumTryAs` |
|  [03]   | Same `Option` field in each variant, `Option`s read together           | Field beside the sum, one `Option` of a record               |
|  [04]   | One getter per column, parallel arrays                                 | `EnumMap<Column, f64>` built by `try_map`                    |
|  [05]   | Match sending each variant to 0 or 1                                   | Nested sum naming the split, or a derived `Ord` rank         |
|  [06]   | `match a == b { true => .. }`, `else if` chain in a closure            | `if` expression, `match` on a tuple, predicate algebra       |
|  [07]   | `match version.as_str() { "2.0" => .. }`                               | `EnumString` or winnow `dispatch!` at the boundary           |
|  [08]   | `loop` popping a hand-kept `parents` stack                             | `Collapsible` frame, `try_collapse_frames`                   |
|  [09]   | `fold` into `last_mut()`, `v[i] += x`, `let mut matrix`                | `coalesce`, `into_grouping_map_by`, nested `array::from_fn`  |
|  [10]   | Macro copying each field between records                               | One record generic over the differing field, `..record`      |
|  [11]   | `&mut` out-parameters, `RefCell` scratch in a callback                 | Returned record or `[T; N]`, rayon `map_init`                |
|  [12]   | `if cond { write(..)?; }` runs, `for_each` merges                      | Pure plan of `then_some` items, one `try_for_each` runs it   |
|  [13]   | `loop { while let }` with captured `mut` state                         | `stream::unfold`, `StreamExt::scan`                          |
