# [RUST]

Functional, expression-oriented Rust on nightly edition 2024: shapes, signatures, decisions, traversals, failures, effects, and derivation.

## [01]-[SHAPES]

Each concept is one product of what every state shares, generic over a sum of its states, and the inherent `impl` is its namespace:

```rust
#[derive(Debug, Clone, PartialEq, EnumDiscriminants, From, TryInto)]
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
    pub lines: NEVec<Line>,
    pub state: S,
}

impl<S> Order<S> {
    pub fn total(&self) -> Decimal { self.lines.iter().map(Line::total).sum() }
    pub fn advanced<E, T: From<(S, E)>>(self, event: E) -> Order<T> { Order { state: (self.state, event).into(), ..self } }
    pub fn narrowed<T: TryFrom<S>>(self) -> Result<Order<T>, T::Error> { Ok(Order { state: self.state.try_into()?, ..self }) }
}
```

- Declared shapes hold an invariant, name variants a consumer matches, or own operations, and every other value is a tuple or a foreign type
- State parameters replace a struct per state, payload enums replace a trait object hierarchy the crate closes, and `EnumMap<Key, V>` a field per key
- `Order<Placed>` holds one state, `Order` holds any state, and `..self` retypes every field beside the state (`type_changing_struct_update`)
- Transitions are `impl From<(S, E)> for T` items `advanced` accepts, and `narrowed` recovers a static state through derive_more `TryInto` impls

## [02]-[FUNCTIONS]

Signatures run from behavior through configuration to data, factories return closures, and each function's arity fits the slot it fills:

```rust
pub trait Rule = Fn(&Decimal) -> bool + Copy;

pub fn above(limit: Decimal) -> impl Rule { move |total| limit < *total }

pub fn totals(rule: impl Rule, Page { offset, limit }: Page, orders: &[Order]) -> impl Iterator<Item = Decimal> {
    orders.iter().map(Order::total).filter(rule).skip(offset).take(limit.get())
}
```

- Closures capturing leading arguments apply the rest (`|orders| totals(rule, page, orders)`), and a trait alias names a bound signatures repeat
- Paths fill slots of their arity: `Order::total` maps borrows, `filter(rule)` takes a returned closure, and `map(State::Paid)` constructs
- Argument lists past 3 become a record with field defaults destructured in parameters (`Page { offset, limit }: Page`) or a `#[bon::builder]` fn
- Overload sets are one trait with `type Out`, and chains over a foreign trait extend through one `<Name>Ext` blanket impl with provided methods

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
- Caller-named flags become an enum, choices match the fact a boolean hides (`a.cmp(&b)`, `0..18`), and `hint::select_unpredictable` picks 1 of 2
- Predicate algebras are leaves beside `Not(Box<Self>)` and `All(Vec<Self>)` folded by one `holds`, and `deref_patterns` match through each `Box`

## [04]-[ITERATION]

Traversals are adapters, unfolds, folds, and recursion schemes, and recursion depth selects the form:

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

`MappableFrame` encodes a higher-kinded frame as a GAT with the recursive type as its own token, and `try_expand_and_collapse` collapses finished children on a heap stack, so tree depth never reaches the call stack. `become f(..)` (`explicit_tail_calls`) reuses the caller's frame for linear recursion of any depth when both signatures match, direct recursion holds a proven-small depth, and a cursor walk no adapter names is one `gen` block in place of a struct implementing `Iterator`:

| [INDEX] | [FAMILY]  | [MEMBERS]                                                          | [SELECTION]                                            |
| :-----: | :-------- | :----------------------------------------------------------------- | :----------------------------------------------------- |
|  [01]   | Unfold    | `successors`, `itertools::iterate`, `gen` blocks                   | `successors` ends at the first `None` step             |
|  [02]   | Thread    | `scan`, `map_while`, `try_fold` over `ControlFlow`                 | `scan` emits each state, `try_fold` returns at `Break` |
|  [03]   | Neighbors | `array_windows`, `map_windows`, `coalesce`, `chunk_by`             | `coalesce` keeps a pair apart through `Err((a, b))`    |
|  [04]   | Split     | `into_grouping_map_by`, `partition_map`, `multiunzip`              | One pass folds per key or fills every output           |
|  [05]   | Merge     | `merge_join_by`, `kmerge_by`, `tree_reduce`                        | Sorted inputs join by `Ordering`                       |
|  [06]   | Select    | `exactly_one`, `at_most_one`, `collect_array`, `k_smallest_by_key` | Errors hold the surplus, `collect_array` checks length |
|  [07]   | Parallel  | `map_init`, `fold` then `reduce`, `try_reduce`                     | `map_init` holds one scratch buffer per rayon worker   |

## [05]-[FAILURE]

Absence is `Option`, an expected failure is a variant of one typed error, independent failures accumulate, and a broken invariant panics:

```rust
pub fn read(form: &Form) -> Result<Order, NEVec<OrderError>> {
    let id = try bikeshed Result<_, OrderError> { Id::from(NonZero::try_from(form.id.parse::<u64>()?)?) };
    let (id, lines) = Validated::from(id).map2(form.lines.iter().enumerate().map(Line::read).collect(), |id, lines| (id, lines)).ok()?;
    Ok(Order { id, lines: NEVec::try_from_vec(lines).ok_or(OrderError::Empty)?, state: State::Draft })
}
```

`try bikeshed` (`try_blocks_heterogeneous`) scopes `?` to one expression with its own error type, `Validated` holds no `and_then`, so a step reading earlier values crosses through `ok()?`, one `impl From<E> for NEVec<E>` lets `?` lift a single error, and `Result<T, !>` binds as `let Ok(value) = result` with no panic path:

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

- `async |..|` closures lend captures to each future they return, and trait `async fn`s take bounds at use (`G: Gateway<apply(..): Send>`)
- `run_until_cancelled` races a run, `DropGuard` pairs release with acquisition, and `stream::try_unfold` pages a source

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

fn line(input: &mut &str) -> ModalResult<Line> {
    seq! { Line { sku: alpha1.map(str::to_owned), _: ' ', quantity: dec_uint, _: " @ ", price: take_while(1.., ('0'..='9', '.')).parse_to() } }
        .parse_next(input)
}
```

- `#[derive(Columns)]` (`macro_derive`) writes a name table and row constructor, and `${count}` and `${index}` replace counter recursion
- `seq!` (winnow) builds a record from parsers in field order, `_:` discards a separator, and `parse_to` decodes a token through its `FromStr`
- Derives replace hand impls (strum `EnumString`, `VariantArray`, `EnumTryAs`, derive_more `From`, `TryInto`), and `derive_where` adds no marker bound

## [08]-[SMELLS]

Each smell rebuilds into the form its section states:

| [INDEX] | [SMELL]                                                        | [REBUILD]                                                          |
| :-----: | :------------------------------------------------------------- | :----------------------------------------------------------------- |
|  [01]   | Struct per state repeating shared fields (`PaidOrder`)         | `Order<S>` over the state payload, `..self` retyping               |
|  [02]   | Newtype with no invariant, read through `.0` at each use       | Foreign type (`Decimal`, `NonZero<u64>`) or a checked newtype      |
|  [03]   | Trait with one implementor, struct holding a `Display` impl    | Inherent `impl`, `fmt::from_fn` closure                            |
|  [04]   | Unit struct per ordering or strategy (`struct ByPrice`)        | `sort_by_key`, `cmp::Reverse`, closure parameter                   |
|  [05]   | Record built once to pass values to the next step              | Tuple the next step destructures, or its input type                |
|  [06]   | `kind: &'static str` field, `match s.as_str() { "2.0" => .. }` | Fieldless enum, `EnumString` or winnow `dispatch!` at the boundary |
|  [07]   | `if let .. { Some(x) } else { None }`, `let else` returning    | `?` on the `Option`, `find_map(Entity::try_as_line)`               |
|  [08]   | `if a == b { x } else { y }`, `else if` chain over one value   | `match a.cmp(&b)`, range patterns, `select_unpredictable`          |
|  [09]   | `loop` popping a hand-kept `parents` stack                     | `try_expand_and_collapse` over a `MappableFrame`                   |
|  [10]   | `while` loop threading an accumulator through `let mut`        | `become` tail call, `try_fold`, `successors`                       |
|  [11]   | `if cond { write(..)?; }` runs, `for_each` merges              | Plan of `then_some` items, one `try_for_each` runs it              |
