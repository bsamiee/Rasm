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
pub fn above(limit: Decimal) -> impl Fn(&Decimal) -> bool + Copy { move |total| limit < *total }
pub fn totals(rule: impl Fn(&Decimal) -> bool, window: Range<usize>, orders: &[Order]) -> impl Iterator<Item = Decimal> {
    orders.iter().map(Order::total).filter(rule).get(window)
}
```

- Choices and values a traversal repeats precede it (`LazyCell` if a branch skips one), arms coerced to `fn(&T) -> U`, or `&dyn Fn` if capturing
- Parameters state what no other argument holds, and those a caller could swap or leave at a default take names through a `#[bon::builder]` fn
- Each `let` binds a value read twice or a pair (`<[_; 2]>::from(pair).map(f)`)
- Values read once stay in their expression, and facts one source decides bind as one tuple (`at.map_or((len, false), |at| (at + 1, true))`)
- Copies cover only what a result keeps: `into_iter()` moves owned sources, and `Cow` borrows on the untouched path
- Renderers return `impl fmt::Display` by `fmt::from_fn`, and `Display` parameters and `collect_str` in `Serialize` take `format_args!`

## [03]-[BRANCHING]

Decisions are one `match` expression over typed facts, each named boolean a variant, pattern, lift, or rank:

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

- Arms over an owned enum list each refused pair (`command @` binds the error), and `read => read?` follows `Err(Absent)`
- `_` matches a foreign enum's rest past variants an arm reads, and a discarded error names each variant (`Err(VariantNotFound) => None`)
- Facts a value in scope proves are read from it in place of a second query, and arms a prior test or narrowed type (`NonEmptyIterator`) excludes go
- Tests on a binding move into its arm (`X(v) => test(v).then_some(v)`) when failure yields `None`, and a flag adjusting a value is a guard arm
- Flags a caller names become an enum, a computed boolean the fact it reads (`a.cmp(&b)`, `0..18`), and a threshold an `Ord` rank (`None < Some(n)`)
- Patterns nest to fields an arm reads, `deref_patterns` crossing `Box` and `Vec`, `next_chunk` an iterator, and guards derive the rest by `&& let`
- Cases of one shape are one arm: `kind @ (A | B) if ..` joins equal results, `if let` guards derive a difference, `(0..n).fold(..)` repeats a step
- Slices and scalars match their shape (`[]`, `[first, ..]`, `..0.0`, `'a'..='z'`) in place of `is_empty`, `len`, and comparisons
- Bodies end in one expression, a refusal yielding `Err` before one `?` (`match x { P(v) => Ok(v), _ => Err(e) }?`), with no `return` or let-else
- Values chosen by one fact no pattern, range, or type states are `if c { a } else { b }`, and `match` on a `bool` restates it
- Gated effects take the gate's `Option` (`OptionFuture::from(gate.map(effect))`, `gate.map(effect).transpose()?`)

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
- Searches thread a persistent `seen` set, `try_fold(seen.update(node), ..)` over neighbours breaking on a find and continuing with the grown set
- Path walks pass `path.update(node)` down
- Ordered events are one `Vec` a fold returns, where an index marks a position and a range an interval
- Cursors no adapter names are `successors` over a step returning each item beside its remaining input, in place of an `Iterator` struct
- `become f(..)` (`explicit_tail_calls`) reuses the caller's frame when signatures match, and `extern "tail" fn` pairs (`rust_tail_cc`) lift that rule
- Statement loops stand in `gen` bodies yielding each node of a worklist walk and in `Drop::drop` worklists
- Results built across items collect or fold by value, and owned output buffers and `&mut`-only foreign handles stay mutated in place

Adapter families name each traversal shape, and `_ = call(..)` discards an infallible return:

| [INDEX] | [FAMILY]  | [MEMBERS]                                                       | [SELECTION]                                                |
| :-----: | :-------- | :-------------------------------------------------------------- | :--------------------------------------------------------- |
|  [01]   | Unfold    | `successors`, `itertools::iterate`                              | `successors` ends at the first `None` step                 |
|  [02]   | Thread    | `scan`, `map_while`, `take_while_inclusive`, `try_fold`         | `scan` emits each state, `try_fold` ends by `ControlFlow`  |
|  [03]   | Neighbors | `array_windows`, `map_windows`, `coalesce`, `chunk_by`          | Slice `array_windows` borrows, `Itertools` clones          |
|  [04]   | Split     | `into_grouping_map_by`, `partition_map`, `partition`            | Keys fold in one pass, `partition_map` splits by `Either`  |
|  [05]   | Merge     | `merge_join_by`, `kmerge_by`, `OrdMap::union_with`              | `Ordering` joins sorted inputs, `union_with` keeps one     |
|  [06]   | Select    | `exactly_one`, `all_equal_value`, `find_or_first`, `k_smallest` | Errors hold the surplus, `all_equal_value` none if empty   |
|  [07]   | Parallel  | `map_init`, `walk_tree_prefix`, `fold` then `reduce`            | `map_init` builds a handle once per rayon job              |
|  [08]   | Reduce    | `sum`, `product`, `fold`                                        | Empty float `sum` is `-0.0`, output totals fold from `0.0` |

## [05]-[FAILURE]

Absence is `Option`, an expected failure one error variant, failures handled apart nest (`Result<Result<T, A>, B>`), a broken invariant panics:

```rust
pub fn read(form: &Form) -> Result<Order, NEVec<OrderError>> {
    let (head, tail) = form.lines.split_first();
    Validated::from(form.id.parse::<NonZero<u64>>().map(Id::from).map_err(OrderError::from))
        .map3(Line::read(head).into(), tail.iter().map(Line::read).collect(), |id, head, tail| Order { id, lines: NEVec::from((head, tail)), state: State::Draft })
        .ok()
}
```

- `map3` and `collect::<Validated<..>>` join every failure, `try_collect::<C>()` stops at one, and `ok()?` feeds a step
- Checks finish before any copy or allocation, cheapest first unless callers rely on order, and factories return `Result<impl FnOnce(A) -> B, E>`
- Checks on each item share one pass with its reduction: `process_results(|kept| kept.min())` returns a first failure, else that minimum
- `?` ends a closure early (`let code = stated?;`) or a `try bikeshed Result<T, E> { .. }` (`try_blocks_heterogeneous`), converting by `#[from]`
- Lifts name what a test decides: `then(|| work)?` defers work, `bool::ok_or` a failure, and `then_some(v).map_or_else(f, Ok)` a fallback
- Checks ahead of one value chain into it (`ok_or_else(refuse).map(|()| value)`)
- Refined literals build in const (`NonZero::<T>::MIN`, `as_const!`, `const_new::<N>()`), and no run-time path refuses a literal

## [06]-[EFFECTS]

Pure transitions return effects as data, one shell interprets them, and dependencies enter as capability parameters:

```rust
pub async fn run(
    apply: impl AsyncFn(Effect) -> Result<(), GatewayError>,
    bound: NonZero<usize>,
    order: Order,
    commands: impl Stream<Item = (Command, Timestamp)>,
) -> Result<Order, NEVec<Halt>> {
    commands
        .map(Ok)
        .try_fold(order, async |order: Order, (command, now)| {
            let (state, effects) = order.decided(command, now).map_err(Halt::from)?;
            NEVec::try_from_vec(
                stream::iter(effects).map(|effect| apply(effect)).buffer_unordered(bound.get()).filter_map(async |outcome| outcome.err().map(Halt::from)).collect().await,
            )
            .map_or(Ok(Order { state, ..order }), Err)
        })
        .await
}
```

- `async |..|` closures lend captures to each future they return, and a trait's `async fn` takes `Send` at use (`G: Gateway<apply(..): Send>`)
- Independent effects run concurrently: `join!` returns every outcome, `buffered(n)` keeps input order, `buffer_unordered(n)` completion order
- Scopes own their effects: a `JoinSet` aborts its tasks on drop, `thread::scope` lends borrows and joins on return, and `DropGuard` releases on drop

## [07]-[DENSITY]

Repetition collapses into one repeat form (`[item; n]`), one derive, one table, one fn, one generic, or one macro, in that order, and one concept keeps one spelling:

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

- `#[derive(Columns)]` (`macro_derive`) writes names and a row constructor sized by `${count}` (`macro_metavar_expr`)
- Macros carry names a generic cannot, one table `macro_rules!` emitting an enum and each mapping from one row list
- `${concat}` (`macro_metavar_expr_concat`) builds idents with no case change, `paste` stays for a case change, and internal arms default a row part
- `attr()` rules (`macro_attr`) replace impls each stating one per-type fact, and the rule's attribute states only that fact
- Macro arms parse what they rewrite and forward the rest as `$($rest:tt)*`, and a row overrides a trait's default `const` by `$(, $value:expr)?`
- Type parameters replace an enum no collection mixes, and a `bool` const parameter read as a branch is a `ConstParamTy` enum read by `match`
- Derives replace hand impls: strum `EnumString`, `IntoStaticStr`, `VariantArray`, `EnumTryAs`, derive_more `From`, `Add`, `Sum`, serde `try_from`
- Variant text derives from a case rule: derive_more `Display` with `rename_all`, or `IntoStaticStr` with `const_into_str` for `&'static str`
- Repeated field attributes are one `serde_with::apply`, `skip_serializing_none`, or `rename_all_fields`, and `Option` needs no `#[serde(default)]`

## [08]-[SMELLS]

Each smell rebuilds into the form its section states, and adapters swapped inside a kept smell leave it in place:

| [INDEX] | [SMELL]                                                             | [REBUILD]                                                          |
| :-----: | :------------------------------------------------------------------ | :----------------------------------------------------------------- |
|  [01]   | Struct per state repeating shared fields (`PaidOrder`)              | `Order<S>`, `..self` retyping (`type_changing_struct_update`)      |
|  [02]   | Kind enum listed beside its payload enum, a getter per column       | `EnumDiscriminants`, `EnumMap<Column, f64>` built by `try_map`     |
|  [03]   | Newtype with no invariant, quantity unwrapped before arithmetic     | Foreign (`Decimal`) or checked type, unwrapped at the raw call     |
|  [04]   | `type X = Y` outside a trait, `trait Rule = Fn(&T) -> bool`         | Type or bound at each use, `nutype` where a rule holds             |
|  [05]   | One-implementor trait, unit struct per strategy, one-variant error  | Inherent `impl`, closure, `cmp::Reverse`, crate error variant      |
|  [06]   | Same `Option` field in each variant, `Option`s read together        | Field beside the sum, one `Option` of a record                     |
|  [07]   | `kind: &'static str` field, `match s.as_str() { "2.0" => .. }`      | Fieldless enum, `EnumString` or winnow `dispatch!` at the boundary |
|  [08]   | `if let .. { Some(x) } else { None }`, `and_then` nesting a choice  | `let x = stated?;` ahead of it, `find_map(Entity::try_as_line)`    |
|  [09]   | `if a > b { a } else { b }`, `else if` chain over one value         | `max`, `clamp`, `abs_diff`, `saturating_sub`, `a.cmp(&b)`, ranges  |
|  [10]   | Loop outside a `gen` body or `Drop`, `fold` into `last_mut()`       | Adapter its body names, `stacksafe` fold, `gen` walk, `try_fold`   |
|  [11]   | Out-parameter, `RefCell` scratch, `let mut` filled by setters       | Returned record, `maybe_done` output, `with()` chain               |
|  [12]   | `if cond { write(..)?; }`, a `match` arm doing nothing              | Effect over the `Option`, a `then_some` plan `try_for_each` runs   |
|  [13]   | `fold` pushing into a `Vec` or a record, `for_each` filling slots   | Collect family, `State { .., ..state }`, `imbl::Vector` by value   |
|  [14]   | `let P = x else { return .. }`, `return` before the tail            | `match` yielding `Err` then `?`, `as_array::<N>().ok_or(..)?`      |
|  [15]   | Fn whose body is one `gen move` block, `Iterator` struct built once | `gen fn`, `gen` block at the site                                  |
|  [16]   | `collect::<Result<Vec<_>, _>>()`                                    | `try_collect::<Vec<_>>()`, `collect()` under a stated type         |
|  [17]   | `x as usize`, `nalgebra::convert` between primitives                | `From`, `strict_cast`, `checked_cast`, `saturating_cast`           |
|  [18]   | Angle as `f64` degrees or radians                                   | `uom` `Angle`, a `nutype` over it for a range                      |
|  [19]   | Renderer returning `String`, `format!` passed as `Display`          | `impl Display` by `fmt::from_fn`, `format_args!`                   |
|  [20]   | Getter or per-field `#[as_ref]` on a guarded record                 | `pub mut(self)` field                                              |
|  [21]   | Bound on a type no field, derive, or `Drop` reads                   | Bound on the `impl` block                                          |
|  [22]   | Free fns repeating a bound over `&T<P>`, repeated parameter run     | `impl<P> T<P>` methods, one generic struct holding the run         |
|  [23]   | Hand `match` from variant to its name or to a mapping per variant   | Derive with `rename_all`, table `macro_rules!` emitting both       |
|  [24]   | `match boxed.as_ref()`, one `match` per `Box` level                 | One pattern under `deref_patterns`                                 |
|  [25]   | `AtomicBool` or `get_or_init` flag marking a one-shot event         | `OnceLock<()>` through `set(())` and `wait()`                      |
|  [26]   | `NonZero::new(10).ok_or(..)?`, helper refusing a literal            | Const literal, `as_const!`, `const_new::<N>()`                     |
