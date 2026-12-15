# [RUST]

Functional, expression-oriented Rust on nightly.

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
    pub fn advanced<E, T>(self, event: E) -> Order<T> where T: From<(S, E)> { Order { state: (self.state, event).into(), ..self } }
    pub fn narrowed<T>(self) -> Result<Order<T>, T::Error> where T: TryFrom<S> { Ok(Order { state: self.state.try_into()?, ..self }) }
}
```

- Declared shapes hold an invariant a constructor or decoder enforces, name cases consumers match, or own operations, and other values stay tuples
- Mirrors of an owner go: checked fields validate in its own `Deserialize`, struct update replaces a `Patch`, and `default_field_values` an `Options`
- One richer type replaces thin ones: a payload enum for a closed trait-object hierarchy, an `Option` field for variants differing in it alone
- `Id<T>(NonZero<u64>, PhantomData<fn() -> T>)` replaces per-entity ids, `derive_where` adds no `T` bound, and the niche keeps `Option<Id<T>>` 8 bytes

## [02]-[FUNCTIONS]

Signatures run from behavior through configuration to data, so a closure capturing leading arguments applies the rest, and a parameter callers fill with an inline closure goes last:

```rust
pub fn above(limit: Decimal) -> impl Fn(&Decimal) -> bool + Copy { move |total| limit < *total }
pub fn totals(rule: impl Fn(&Decimal) -> bool, window: Range<usize>, orders: &[Order]) -> impl Iterator<Item = Decimal> {
    orders.iter().map(Order::total).filter(rule).get(window)
}
```

- Values every step of a traversal repeats bind once ahead of it, in a `LazyCell` when a branch skips them
- Steps chosen once per traversal are a `match` ahead of it whose arms coerce to `fn(&T) -> U`, or to `&dyn Fn(&T) -> U` when an arm captures
- Parameters state what no other argument holds, and those a caller can swap or leave at a default are fields of one `default_field_values` struct
- Each `let` binds a value read twice or hoisted out of a traversal, or a `&mut` call's result ahead of a call borrowing the same owner
- Facts one source decides bind as one tuple (`found.map_or((len, false), |at| (at + 1, true))`, `gate.then(|| (a, b)).unzip()`)
- Copies cover only what a result keeps: `into_iter()` moves owned sources, and `Cow` or `Either` passes the untouched path through borrowed
- Renderers return `impl fmt::Display` by `fmt::from_fn`, and `Display` parameters and `collect_str` in `Serialize` take `format_args!`
- Separated items render through `format_with(sep, |item, sink| sink(&format_args!(..)))`
- Each binding names its role in its own scope, and of 2 names that shadow or sit one letter apart (`stops`, `steps`), the vaguer one is renamed
- Closures calling one method are its path (`Itertools::circular_array_windows`), its trait imported by name and generic types by turbofish
- Values a std or crate conversion builds come from it (`<[_; 2]>::from(pair)`, `slice.as_array::<N>()`), in place of a pattern rebuilt by hand
- Infallible returns no step reads are discarded by `_ = call(..)`, a `match` arm included (`[] => _ = remove()`)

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

- Arms over an owned enum list each refused pair (`command @` binds it), and arms after `Err(Absent) => ..` forward other reads by `read => read?`
- `_` matches a foreign enum's rest past variants an arm reads, and a discarded error names each variant (`Err(VariantNotFound) => None`)
- Facts a value in scope proves are read from it in place of a second query, and arms a prior test or narrowed type (`NonEmptyIterator`) excludes go
- Tests on a binding move into its arm (`X(v) => test(v).then_some(v)`) when failure yields `None`, and a flag adjusting a value is a guard arm
- Scrutinees run before any guard, an effectful one (`pop_last()`) taking effect on the arms its guard refuses too
- Flags a caller names become an enum, a computed boolean the fact it reads (`a.cmp(&b)`, `0..18`), and a threshold an `Ord` rank (`None < Some(n)`)
- Patterns nest to fields an arm reads, `deref_patterns` crossing `Box` and `Vec`, `next_chunk` an iterator, and guards derive the rest by `&& let`
- Values returned whole keep their binding, arm patterns reading the fields (`match axis { Axis(i) if i >= n => Err(..), _ => Ok(axis) }`)
- Cases of one shape are one arm: `kind @ (A | B) if ..` joins equal results, `if let` guards derive a difference, `(0..n).fold(..)` repeats a step
- Arms test slices and scalars by shape (`[]`, `[x, ..]`, `..0.0`, `'a'..='z'`), a lone test calling its type's method (`is_empty`, `is_ascii_digit`)
- Bodies end in one expression, tests and benches included, a refusal yielding `Err` before one `?` (`match x { P(v) => Ok(v), _ => Err(e) }?`)
- Values chosen by one fact no pattern, range, or type states are `if c { a } else { b }`, reading that fact whole (`xs.iter().any(p)`)
- Gated effects take the gate's `Option` (`OptionFuture::from(gate.map(effect))`, `gate.map(effect).transpose()?`)

## [04]-[ITERATION]

Traversals are adapters, unfolds, folds, and recursion, and recursion to a depth no parser caps runs under `#[stacksafe::stacksafe]`:

```rust
pub enum Bundle {
    Item(Decimal),
    Parts(Vec<StackSafe<Self>>),
}
#[stacksafe::stacksafe]
pub fn priced(bundle: &Bundle) -> Result<Decimal, Overflow> {
    match bundle {
        Bundle::Item(price) => Ok(*price),
        Bundle::Parts(parts) => parts.iter().try_fold(Decimal::ZERO, |total, part| total.checked_add(priced(part)?).ok_or(Overflow)),
    }
}
```

- Recursive fields sit in `StackSafe<T>`, as its drop and clone grow the stack like `#[stacksafe]` and a bare `Box` or `Vec` drop recurses
- Functions reading a `StackSafe` field carry `#[stacksafe]`, as debug builds panic on a read outside one
- Searches run a graph crate's walker (`Dfs`), or `try_fold(seen.update(node), ..)` on an `imbl` set breaking on a find, else passing the grown set
- Path walks pass `path.update(node)` down
- Ordered events are one `Vec` a fold returns, where an index marks a position and a range an interval
- Cursors no adapter names are `successors` over a step yielding each item beside its remaining input, or `iter::from_fn` draining a handle
- `become f(..)` (`explicit_tail_calls`) reuses the caller's frame when signatures match, and `extern "tail" fn` pairs (`rust_tail_cc`) lift that rule
- Results built across items collect or fold by value, an owned output buffer or `&mut`-only foreign handle passing through the fold as its state

Adapter families name each traversal shape:

| [INDEX] | [FAMILY]  | [MEMBERS]                                                       | [SELECTION]                                               |
| :-----: | :-------- | :-------------------------------------------------------------- | :-------------------------------------------------------- |
|  [01]   | Unfold    | `successors`, `itertools::iterate`                              | `successors` ends at the first `None` step                |
|  [02]   | Thread    | `scan`, `map_while`, `take_while_inclusive`, `try_fold`         | `scan` emits each state, `try_fold` ends by `ControlFlow` |
|  [03]   | Neighbors | `array_windows`, `map_windows`, `coalesce`, `chunk_by`          | Slice `array_windows` borrows, `Itertools` clones         |
|  [04]   | Split     | `into_grouping_map_by`, `partition_map`, `partition`            | Keys fold in one pass, `partition_map` splits by `Either` |
|  [05]   | Merge     | `merge_join_by`, `kmerge_by`, `OrdMap::union_with`              | `Ordering` joins sorted inputs, `union_with` keeps one    |
|  [06]   | Select    | `exactly_one`, `all_equal_value`, `find_or_first`, `k_smallest` | Errors hold the surplus, `all_equal_value` none if empty  |
|  [07]   | Parallel  | `map_init`, `walk_tree_prefix`, `fold` then `reduce`            | `map_init` builds a handle once per rayon job             |
|  [08]   | Reduce    | `sum`, `product`, `fold`                                        | `sum` takes the type's `Sum` seed, `fold` states its own  |

## [05]-[FAILURE]

Absence is `Option`, an expected failure one error variant, failures handled apart nest (`Result<Result<T, A>, B>`), a broken invariant panics:

```rust
pub fn read(form: &Form) -> Result<Order, NEVec<OrderError>> {
    let (first, rest) = form.lines.split_first();
    Validated::from(form.id.parse::<NonZero<u64>>().map(Id::from).map_err(OrderError::from))
        .map3(Line::read(first).into(), rest.iter().map(Line::read).collect(), |id, head, tail| Order { id, lines: NEVec::from((head, tail)), state: State::Draft })
        .ok()
}
```

- `map3` and `collect::<Validated<..>>()` join every failure, `collect::<Result<C, _>>()` stops at the first, and `ok()?` feeds a step
- Checks run before the copy or allocation they guard, cheapest first unless callers rely on order
- Checks on each item run in one pass with its reduction: `process_results(|kept| kept.min())` returns a first failure, else that minimum
- Checks applying one predicate to many values run it once over an array of them (`values.as_flattened().iter().all(|v| !v.is_nan())`)
- Error wraps repeated at call sites are one `fn element(index: usize) -> impl FnOnce(E) -> Self` (`.map_err(Self::element(index))`)
- Fallible factories return `Result<impl FnOnce(A) -> B, E>`
- `?` ends a closure early (`let code = stated?;`) or a `try bikeshed Result<T, E> { .. }` (`try_blocks_heterogeneous`), converting by `#[from]`
- Work a branch can skip sits in a closure (`then(|| work)?`, `map_or_else(computed, f)`), and `bool::ok_or` lifts a test to a failure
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
        .try_fold(order, async |current: Order, (command, now)| {
            let (state, effects) = current.decided(command, now).map_err(Halt::from).map_err(NEVec::new)?;
            NEVec::try_from_vec(
                stream::iter(effects).map(|effect| apply(effect)).buffer_unordered(bound.get()).filter_map(async |outcome| outcome.err().map(Halt::from)).collect().await,
            )
            .map_or(Ok(Order { state, ..current }), Err)
        })
        .await
}
```

- `async |..|` closures lend captures to each future they return
- Trait `async fn` calls take `Send` at use (`G: Gateway<apply(..): Send>`) under `return_type_notation`
- Independent effects run concurrently: `join!` returns every outcome, `buffered(n)` keeps input order, `buffer_unordered(n)` completion order
- `join_all(calls).await` results collect into `Validated<Vec<_>, _>`, which keeps every failure of a batch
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
- Names a generic cannot carry go through one table `macro_rules!` (`unit!(Length in length, Area in area)`) emitting each impl, enum, and mapping
- `${concat(..)}` (`macro_metavar_expr_concat`) joins idents in the spelling a row states, and internal `@` arms fill a row part a row omits
- `attr()` rules (`macro_attr`) replace impls each stating one per-type fact, and the rule's attribute states only that fact
- Macro arms parse what they rewrite and forward the rest as `$($rest:tt)*`, and a row overrides a trait's default `const` by `$(, $value:expr)?`
- Type parameters replace an enum no collection mixes, and a branching `bool` const parameter is a `ConstParamTy` enum (`min_adt_const_params`)
- Derives replace hand impls: strum for variant text, lists, and narrowing, derive_more for conversions and operators, serde `try_from` for decodes
- Variant text derives from a case rule: derive_more `Display` with `rename_all`, or `IntoStaticStr` with `const_into_str` for `&'static str`
- Repeated field attributes are one `serde_with::apply`, `skip_serializing_none`, or `rename_all_fields`, and `Option` needs no `#[serde(default)]`
- Equal values across a crate, child modules included, are one item: a number a crate-level `const`, a wire string one `#[strum(serialize)]` variant
- Conversions and joins of a type live once in the crate owning it, and callers read its constructor (`Error::joined(context, errors)`)

## [08]-[SMELLS]

Each smell rebuilds into the form its section states, and a rewrite that swaps adapters or moves a call out of a checker's reach with its behavior kept leaves it in place:

| [INDEX] | [SMELL]                                                             | [REBUILD]                                                         |
| :-----: | :------------------------------------------------------------------ | :---------------------------------------------------------------- |
|  [01]   | Struct per state repeating shared fields (`PaidOrder`)              | `Order<S>`, `..self` retyping (`type_changing_struct_update`)     |
|  [02]   | Kind enum listed beside its payload enum, a getter per column       | `EnumDiscriminants`, `EnumMap<Column, f64>` built by `try_map`    |
|  [03]   | Newtype with no invariant, quantity unwrapped before arithmetic     | Foreign (`Decimal`) or checked type, unwrapped at the raw call    |
|  [04]   | `type` alias outside a trait, one-bound `trait R = Fn(&T) -> bool`  | Type or bound at each use, `nutype` where a rule holds            |
|  [05]   | One-implementor trait, unit struct per strategy, one-variant error  | Inherent `impl`, closure, `cmp::Reverse`, crate error variant     |
|  [06]   | Same `Option` field in each variant, `Option`s read together        | Field beside the sum, one `Option` of a record                    |
|  [07]   | `kind: &'static str` field, `match s.as_str() { "2.0" => .. }`      | Fieldless enum decoded by `EnumString` at the boundary            |
|  [08]   | `if let .. { Some(x) } else { None }`, `and_then` nesting a choice  | `let x = stated?;` ahead of it, `find_map(Entity::try_as_line)`   |
|  [09]   | `if a > b { a } else { b }`, `else if` chain over one value         | `max`, `clamp`, `abs_diff`, `saturating_sub`, `a.cmp(&b)`, ranges |
|  [10]   | `match` on a `bool`, `(c && x) \|\| (!c && y)`                      | `if c { x } else { y }`                                           |
|  [11]   | `then*` into `unwrap_or*`, `map_or*`, or a `match` scrutinee        | `if c { a } else { b }`, `match` on the pattern stating `c`       |
|  [12]   | `Some(_)` arm ignoring the payload, `!o.unwrap_or(false)`           | `xs.iter().any(p)`, `is_empty()`, `o != Some(true)`               |
|  [13]   | `for`, `while`, or `loop` statement, `fold` into `last_mut()`       | Named adapter, `#[stacksafe]` recursion, `Dfs`, `try_fold`        |
|  [14]   | Out-parameter, `&mut Vec<E>` gathering refusals                     | Returned record, per-field `Validated` joined by `map2` to `map4` |
|  [15]   | `RefCell` or `Rc<RefCell<_>>` scratch, `let mut` filled by setters  | Returned value, `with_<field>` chain, `MaybeDone` output          |
|  [16]   | `if cond { write(..)?; }`, a `match` arm doing nothing              | Effect over the `Option`, a `then_some` plan `try_for_each` runs  |
|  [17]   | `drop(x)` of a value without `Drop`, `drop(x?)`, `let _ = ..`       | `_ = call(..)`, `_ = call()?`                                     |
|  [18]   | `fold` pushing into a `Vec` or a record, `for_each` filling slots   | Collect family, `State { .., ..state }`, `imbl::Vector` by value  |
|  [19]   | `let P = x else { return .. }`, `return` before the tail            | `match` to `Err` then `?`, `err().ok_or(..)?`, `as_array::<N>()`  |
|  [20]   | Fn whose body is one `gen move` block, `Iterator` struct built once | `gen fn`, `gen` block at the site                                 |
|  [21]   | Iterator `try_collect`, `process_results` that only collects        | `collect()` into `Result<C, _>` or `Option<C>`                    |
|  [22]   | `join_all(..)` results collected into `Result` or `process_results` | `collect::<Validated<Vec<_>, _>>().ok()`                          |
|  [23]   | `x as usize` between integers, `nalgebra::convert` on primitives    | `From`, `*_cast` the value's range meets, `as f64` past 32 bits   |
|  [24]   | Angle as `f64` degrees or radians                                   | `uom` `Angle`, a `nutype` over it for a range                     |
|  [25]   | Renderer returning `String`, `format!` passed as `Display`          | `impl Display` by `fmt::from_fn`, `format_args!`                  |
|  [26]   | Getter or per-field `#[as_ref]` on a guarded record                 | `pub mut(self)` field                                             |
|  [27]   | Bound on a type no field, derive, or `Drop` reads                   | Bound on the `impl` block                                         |
|  [28]   | Free fns repeating a bound over `&T<P>`, repeated parameter run     | `impl<P> T<P>` methods, one generic struct holding the run        |
|  [29]   | Hand `match` from variant to its name or to a mapping per variant   | Derive with `rename_all`, table `macro_rules!` emitting both      |
|  [30]   | `match boxed.as_ref()`, one `match` per `Box` level                 | One pattern under `deref_patterns`                                |
|  [31]   | `AtomicBool` or `get_or_init` flag marking a one-shot event         | `OnceLock<()>` set by `set(())`, threads blocking on `wait()`     |
|  [32]   | `NonZero::new(10).ok_or(..)?`, helper refusing a literal            | Const literal, `as_const!`, `const_new::<N>()`                    |
|  [33]   | `Arc::clone(&x)`, `Rc::clone(&x)`                                   | `x.clone()`                                                       |
