---
name: rust-coding
description: "Use when writing or reviewing Rust, covering functional design with algebraic types, results, traits, and async effects"
---

# [RUST_CODING]

Design around the values callers can construct and the operations those values support. Use dependency operations that already express the calculation, ownership, or failure contract.

- Use `rust:rust-build` for manifests, lint levels, and profiles
- Use `rust:rust-testing` for tests

[REFERENCES]:
- [01]-[FUNCTIONS](references/functions.md): Functions as values, and the borrows a signature states
- [02]-[TYPES](references/types.md): Domain representations, staged construction, and keyed state
- [03]-[RESULTS](references/results.md): Fallible flows
- [04]-[TRAITS](references/traits.md): Capability traits
- [05]-[ITERATORS](references/iterators.md): Cardinality, lending, and sequential or parallel traversal
- [06]-[ASYNC](references/async.md): Ownership across suspension, polling, and cancellation
- [07]-[BOUNDARIES](references/boundaries.md): Program input and output, including unsafe interfaces
- [08]-[LANGUAGE_FEATURES](references/language-features.md): Nightly language features
- [09]-[NUMERICS](references/numerics.md): Numeric code

## [01]-[FUNCTIONS]

Design the module tree around what callers import and the invariants each module protects.

- Declare the root module tree and selected exports in `lib.rs`. Define errors with their operation or with the failure contract several operations share
- Keep implementation details private. Use `pub(super)` within the parent, `pub(in path)` within a named ancestor or `pub(crate)` across the crate
- Give types and bounds in public signatures reachable public paths. Keep implementation modules private when their exports already supply those paths
- Name each re-export in `lib.rs`. A public capability module owns its operations. Keep intermediate modules free of forwarding exports
- Keep one subject with its methods and trait implementations. Split a distinct responsibility into a named child module

Parameter types state every value a function accepts, and its return type every outcome a caller handles.
- Parameters run from behavior (capability traits, closures) through configuration to the runtime value, and a closure captures the leading ones
- Parameters take their target type, and callers convert through `.into()` in place of an `impl Into<T>` parameter
- Use `AsyncFn` or `AsyncFnMut` for calls that can borrow the callback across suspension. A spawned future must meet the executor's bounds on its own captures and output
- Predicates and independent yes-or-no properties use `bool`. Keep a mode, a found value, or an `Ordering` in its own type through the call that uses it
- Use field defaults when the field owns the value. Keep `Option` when a caller can distinguish absence or when a later stage fills it
- Values following a rule compute from parameters or a variant's rank (`plan >= Plan::Team`), and a table holds values no rule derives
- Facts a dependency, crate table, or the build states come from it (`Length::new::<foot>(1.0).get::<inch>()`, a builder default, `env!(..)`)
- Behavior a dependency owns (`Display`, `FromStr`, `Ord`, `to_ascii_uppercase`, `contains_rect`) is its member, in place of a rebuild from parts
- Derive a value from its owner. Keep an independent constant at the narrowest scope that shares it
- Correct a defective project rule at its source. Resolve compiler and library findings without lowering levels
- Keep a codegen hint beside the benchmark that justifies it

Values differing per platform or build are one `cfg_select!` around the differing part, in item, expression, or type position:

```rust
pub fn raised() -> io::Result<()> {
    cfg_select! {
        target_os = "macos" => qos::raise(),
        _ => Err(io::ErrorKind::Unsupported.into()),
    }
}
```

- Use `#[cfg]` for an item available only on that target. `cfg!(P)` yields a value and leaves both branches subject to type checking

Consolidate repeated bodies into a generic item, blanket impl, or function with value parameters. Use a table `macro_rules!` where identifiers or item syntax differ. Keep module declarations visible and generate the repeated implementations or dispatch from their common declaration.

Keep a function for a distinct algorithm, resource lifetime or recovery decision even with one caller.

- Move a simple expression into its only reader when doing so preserves evaluation order and the scope of borrows
- Calls repeated over inputs one pipeline joins run once over them (`iter::chain(a, b).map(step)`), and other repeats share a `let` closure
- Nested `fn` items stay for recursion, `const`, or a borrow of an input in the output
- Nested `fn` items hide every outer item of their name for the whole block, closures included, so each takes a name no outer item holds

### [01.1]-[TOTAL_FUNCTIONS]

Total functions produce a declared output for each declared input, a partial one narrowing its input to a constructed type or widening its output:
- `Tier` from a `u32` is partial when some counts are invalid, `impl From<Quantity> for Tier` holds for every constructible `Quantity`
- Empty collections are results, and `Option<Vec<T>>` exists only where a consumer treats no collection and an empty one apart
- Inputs a dependency asserts on are refused at construction or before its call by a refusal naming the value
- Associated constants a generic body needs in range take `const { assert!(<test>, "<invariant>") }`, failing at monomorphization
- Bodies that can no longer fail drop their `Result`, and a zero-argument function naming one fixed value is a `const`

### [01.2]-[PURITY]

Supply observations such as time and host state as values. A pure calculation can reuse private scratch storage. Its result depends on its arguments, and callers observe no change to external state.

```rust
#[must_use]
pub fn expired(leeway: SignedDuration, now: Timestamp, token: &Token) -> bool { now.duration_since(token.expires) > leeway }
```

### [01.3]-[TEXT]

Renderers return `impl fmt::Display` built by `fmt::from_fn`, composing as format arguments and copied once where text is stored:

```rust
pub fn amount(unit: &Unit, value: f64) -> impl fmt::Display {
    fmt::from_fn(move |formatter| match rounded(value, unit.step) {
        None => write!(formatter, "{value}"),
        Some(total) => write!(formatter, "{total}{}", unit.symbol),
    })
}
```

Returned `impl Display` captures every input lifetime, so `amount` borrows `unit` with no `use<..>`, and a renderer returns `String` only where its text is stored or measured, a trait object names the method, or a foreign renderer writes it:
- Strings hold text a reader receives or a wire's fixed token, and a kind, key, or name derives from its owner (a type, a variant, a field)
- Parameters bounded by `Display` take `format_args!(..)` in place of `format!` or `.to_string()`, and text of differing types joins as `Either<L, R>`
- Joined text in a format argument is `Itertools::format(sep)`, and per-item `format!` collected then joined is one `format_with(sep, ..)`
- `Format` and `FormatWith` panic on a second render, and a `Display` read more than once builds its `format` inside its `fmt::from_fn` closure
- Text a variant name states derives once: `derive_more::Display` with `#[display(rename_all = "<case>")]` where it prints
- Enums serializing under serde `rename_all` print those names through `fmt::from_fn(|formatter| value.serialize(formatter))`
- `&'static str` reads of a variant take `strum::IntoStaticStr` with `const_into_str`
- Tables no case rule derives stay a `match`, and aliases of a token are `#[strum(to_string = "<token>", serialize = "<alias>")]`
- Encoders returning text some implementors hold return `Cow<'_, str>`, held text `Cow::Borrowed` and fresh text `Cow::Owned`
- Integer text read once within a statement is `value.format_into(&mut NumBuffer::new())`, and stored integer text `to_string()`

## [02]-[EXPRESSIONS]

Returned values are one struct literal setting each stated field, and a field its package derives from others comes from that package's consuming method (`Item { .. }.with_<field>(value)`):

```rust
impl From<&[Reading]> for Profile {
    fn from(readings: &[Reading]) -> Self {
        Self {
            count: readings.len(),
            span: readings.iter().map(|reading| reading.at).minmax().into_option(),
            peak: readings.iter().max_by(|left, right| left.celsius.total_cmp(&right.celsius)).map(|reading| reading.sensor),
        }
    }
}
```

- Return the result as the tail expression. Use `?` at the step that can stop the calculation with a typed residual
- Bind once where a value is reused, a name makes the next calculation readable, or evaluation order shortens a conflicting borrow
- Types inference cannot reach sit once on a seed or constructor (`IndexMap::<_, NEVec<_>>::new()`), and bindings a callee's bound fixes take none
- Iterator pipelines hold every traversal through a named adapter (`minmax`, `counts_by`, `dedup`), and `fold` a reduction no member names
- Set operations yielding a set take their operator (`&held & &stated`, `|`, `-`, `^`)
- Match a tuple of already available values when they jointly decide the outcome. A tuple scrutinee evaluates every operand before selecting an arm
- Choose `min`, `max`, `clamp`, `abs_diff`, `saturating_sub`, or `copysign` when the named operation is the required result. `cmp::max_by` gives a tie to the second argument and `cmp::min_by` to the first
- Postfix calls chain straight off a block-like `match { .. }` in statement position, with no binding or parentheses

Start with who knows the answer. Change the input or the result at that point so subsequent code has fewer cases to handle.

| [INDEX] | [FOUND]                                  | [REBUILD]                                                   |
| :-----: | :--------------------------------------- | :---------------------------------------------------------- |
|  [01]   | Mode flag dispatched at each call       | Operation selected once, passed as a capability or closure |
|  [02]   | Length test followed by fixed indexing  | Array from construction or borrowed array at the boundary  |
|  [03]   | Membership test followed by a lookup    | One lookup carrying the entry                              |
|  [04]   | Input role recovered from position      | Roles attached at the producer, paired values in one record |
|  [05]   | Same continuation in multiple arms      | Each arm supplies the continuation's input                 |
|  [06]   | Boolean match or temporary `Option`    | Required value produced directly, distinct outcomes typed |

### [02.1]-[PATTERN_MATCHING]

Match distinct domain cases once, where their payloads or behavior diverge.

```rust
pub enum Notice<'a> {
    Track(&'a Tracking),
    Arrival(&'a Timestamp),
    Refund(&'a ReturnReason),
}

impl Delivery {
    pub fn notice(&self) -> Option<Notice<'_>> {
        match self {
            Self::Pending => None,
            Self::Shipped { tracking, .. } => Some(Notice::Track(tracking)),
            Self::Delivered { at } => Some(Notice::Arrival(at)),
            Self::Returned { reason, .. } => Some(Notice::Refund(reason)),
        }
    }
}
```

`Notice<'_>` borrows its variant's payload. A separate consumer decides which notices qualify for an action, such as sending only recent arrivals.

- Enumerate crate-owned variants so an added case requires a decision. Use a wildcard where an open foreign enum needs a fallback and an or-pattern for cases sharing one outcome
- Bind the fields the arm reads and use `..` for the rest. Destructure the whole record when the calculation depends on accounting for every field
- Use a guard when a case's data needs a further test. Bindings are shared borrows during the guard, and a guard can run more than once for overlapping or-patterns. Commit mutations after selecting the arm
- Exclude impossible cases at construction. Use `whole @ [a, b]` to retain a borrowed array alongside the elements an arm reads
- Use range or slice patterns when different input shapes drive different behavior. Use an array view when a later calculation accepts a fixed width

### [02.2]-[CONDITIONAL_EFFECTS]

Let the producer return the work it actually decided, then run that work. A command that may emit several operations returns those operations in order. Use a single optional payload when a command can emit one operation or none.

- Pass a meaningful `Option` directly to a callee accepting one. For a payload that requests work, use `Option::map` with `transpose` for a fallible call or `OptionFuture::from` for a future
- Start a task only once its input exists. Create and await cache-miss work where the cache assigns it, so a hit starts no task
- Pass callback output through the calling API. If it provides no output channel, bind the captured slot directly where the callback produces the result

### [02.3]-[RECURSION]

Depth bound and the shape of the work select the form:

| [INDEX] | [APPROACH]                           | [USE_WHEN]                          | [COST]                             |
| :-----: | :----------------------------------- | :---------------------------------- | :--------------------------------- |
|  [01]   | Direct recursion                     | Depth a parser or type caps         | Each level holds a stack frame     |
|  [02]   | `become f(..)`                       | Unbounded depth, self call last     | Caller and callee signatures match |
|  [03]   | `#[stacksafe::stacksafe]` fn         | Uncapped depth, work after a call   | Stack segments on the heap         |
|  [04]   | `recursion::try_expand_and_collapse` | Uncapped tree folded to one value   | `MappableFrame` impl for the tree  |
|  [05]   | `iter::successors`                   | Unbounded depth, each state read    | Holds one state per step           |
|  [06]   | `try_fold` over a state range        | Unbounded depth, final state read   | Intermediate states are lost       |
|  [07]   | Graph walker (`Dfs`, `dfs_reach`)    | Each visited node yielded to a pull | Visit map over every node          |
|  [08]   | Arena with typed keys                | Shared or cyclic successors         | Graph built before the walk        |

- `become` (`explicit_tail_calls`) runs in the caller's frame, and `extern "tail" fn` pairs (`rust_tail_cc`) call each other across signatures
- Stack depth includes native callees and implicit `Drop`, `Clone`, and equality traversal, and a tree of uncapped depth keeps its nodes in an arena
- Use the graph's visit map for reachability. For external object identifiers, a single set can serve a whole traversal
- Distinguish cycles from shared descendants. Remove path entries on unwind. Use persistent sets when branches coexist

## [03]-[TYPES]

Types make every constructible value valid, and counting their values (struct counts multiply, enum counts add) exposes states no domain holds.

### [03.1]-[ALGEBRAIC_TYPES]

Mutually exclusive states with different data take one variant each. Independent properties stay separate so each can change on its own.

```rust
#[derive(Debug, Clone, PartialEq, Eq, strum::EnumDiscriminants)]
#[strum_discriminants(name(Stage), derive(PartialOrd, Ord, Hash, enum_map::Enum))]
pub enum Delivery {
    Pending,
    Shipped { carrier: Carrier, tracking: Tracking },
    Delivered { at: Timestamp },
    Returned { at: Timestamp, reason: ReturnReason },
}
```

- `IntoDiscriminant::discriminant` returns a fieldless `Stage` ranked in declaration order, and `EnumMap<Stage, V>` holds one value per stage
- Data every variant shares goes in a struct beside a field holding the enum
- Variants differing only by a tag are one struct keyed by a fieldless enum, and fields named per key (`early_start`, `late_start`) one `EnumMap`
- Put fields read only together in one record. Put related flags and payloads in a variant for each state the domain can reach
- Results of more than one kind about one value are one `Vec` of their enum
- `Result` holds failure alone, and each refused input (a row no rule reads, a key no table holds) is one
- Use `Option` for absence and decode foreign sentinels at entry. Keep named cases for states that carry meaning, such as `Inherit` alongside `Enable` and `Disable`

### [03.2]-[CONSTRAINED_VALUES]

Rules the domain owns (a range, a sorted list) become types only their constructor builds, and each operation takes and returns the type:
- `nutype` declares a validated newtype with its `<Name>Error` enum, or returns the crate error through `validate(with = <fn>, error = <Error>)`
- Floats ruled by sign and finiteness alone take their `typed_floats` type (`tf64::StrictlyPositiveFinite`), and `nutype` holds a rule beyond it
- Angles ruled by a range are a `nutype` over `uom` `Angle`, in place of `f64` degrees or radians
- Values whose consumers read a derived quantity are a struct holding it, its constructor computing and testing it once
- Concepts with no rule keep a foreign or generic type, written at each use by imported name (`BTreeMap::<K, V>::from`) in place of a `type` alias
- Plain `pub` fields hold values no rule across fields constrains, each in its foreign type and unwrapped at the raw call reading it
- Money is `Decimal`, and time is jiff's `Timestamp`, `Zoned`, `Span`, or `SignedDuration`

Guarded records expose each field as `pub mut(self)` (`mut_restriction`), read anywhere and written in their module alone, in place of a getter or a per-field `#[as_ref]`:

```rust
#[derive(Debug, Clone)]
pub struct Trajectory {
    pub mut(self) times: Vec<Time>,
    pub mut(self) values: DMatrix<f64>,
    factor: Lu<f64, Dyn, Dyn>,
}
```

Consumers read `&trajectory.values`, and caches (`factor`) stay private:
- `derive_more::AsRef` serves a reader generic over `AsRef<T>`, and a field read by name stays `pub mut(self)`
- Values computed from fields are methods, and a stored field takes no getter
- Records a `syn`-parsed derive reads (serde, `derive_more::Debug`) keep private fields, as `syn` parses no `mut(..)`

Literals of refined types build in a const context (`NonZero::<T>::MIN` for a lone 1), and helpers or error variants refusing a literal at run time go.

### [03.3]-[OWNERSHIP]

Ownership states who decides a value's lifetime:
- Functions storing an argument take it by value, the caller deciding whether to clone, readers take `&T`, and writers alone `&mut T`
- Results that outlive their input own the parts they retain. Borrow a view when its caller already keeps the input alive
- Small shared slices can keep a whole allocation alive. Copy a long-lived fragment when that releases a large buffer sooner
- Single-pass readers take `IntoIterator<Item: Borrow<T>>`, serving a borrowed `Vec`, an owned one, and `iter::once(value)` alike
- Buffers kept across calls hold at most the depth or batch their reader takes
- Values tasks share for reading are `Arc<str>`, `Arc<[T]>`, or the handle a dependency states for them
- Owned sources move into their result through `into_iter()`
- Return `Cow<'_, T>` when an unchanged result can borrow from input the caller already retains
- Readers of shared state project the fields they read through a closure (`read(|held| held.items.get(index).map(reader))`)
- Read related shared fields through one snapshot or guard, and serialize through a record borrowing long-lived data
- Keys computed per element borrow a path the item holds for its source lifetime, as a cloned key costs one clone per element

### [03.4]-[IMMUTABILITY]

Fallible transitions borrow the old state and return the next, and infallible ones consume the state and return the next (`fn held(self) -> Self`):

```rust
impl Account {
    pub fn post(&self, amount: Decimal) -> Result<Self, LedgerError> {
        Ok(Self { balance: self.balance.checked_add(amount).ok_or(LedgerError::Refused { account: self.id, reason: Refusal::Overflow })?, ..*self })
    }
}
```

- Struct update copies unchanged fields from a state (`..*self`), a foreign default, or a foreign value (`..event`)
- Functions cloning a value to patch it through `&mut` are transformers returning the new value (`fn shifted(object: &Object) -> Object`)
- Fold results are read by field (`.into_value().failures`), and a cheap shared handle enters the seed by clone in place of returning through the fold

### [03.5]-[COLLECTIONS]

Collections follow their most frequent operation, picked again when a rebuild changes its reads, and one keyed map's value holds what parallel tables kept per key or dense index:

| [INDEX] | [OPERATION]                      | [COLLECTION]                                                |
| :-----: | :------------------------------- | :---------------------------------------------------------- |
|  [01]   | Ordered reads                    | `Vec<T>`, `Box<[T]>` once frozen                            |
|  [02]   | Snapshots shared or versioned    | `imbl::Vector`, `imbl::OrdMap`                              |
|  [03]   | Keyed, insertion order read      | `IndexMap`, `IndexSet`                                      |
|  [04]   | Keyed, key order read            | `BTreeMap`, `BTreeSet`                                      |
|  [05]   | Keyed, no order read             | `HashMap`, `HashSet`, `Vec` over a dense index              |
|  [06]   | Membership over a dense index    | `FixedBitSet`, collected from the indices                   |
|  [07]   | One value per enum variant       | `EnumMap`                                                   |
|  [08]   | At least one element             | `NEVec`, `NESet`, built by `nev!`, `nes!`, `nebts!`, `nem!` |
|  [09]   | Nodes referring to each other    | `SlotMap` with typed keys                                   |
|  [10]   | Fixed run of lazily filled cells | `Box<[OnceLock<T>]>` built by `Vec::from_fn`                |

## [04]-[RESULTS]

Every fallible function returns its outcome as a value, and one type serves one concern:

| [INDEX] | [TYPE]                             | [CONCERN]                                   |
| :-----: | :--------------------------------- | :------------------------------------------ |
|  [01]   | `Option<T>`                        | Absence that holds no reason                |
|  [02]   | `Result<T, E>`                     | Expected failure, `?` stops at the first    |
|  [03]   | `Result<T, NEVec<E>>`              | Every refusal of one pass                   |
|  [04]   | `Validated<T, E>`                  | Value built from independent fallible parts |
|  [05]   | `ControlFlow<B, C>`                | Early exit from a fold with a value         |
|  [06]   | `impl Stream<Item = Result<T, E>>` | Values over time, each failure one item     |

### [04.1]-[COMPOSITION]

- Sequence dependent steps with `?` or `and_then`. Use `and` when the second outcome is already available. Use `map` for a successful transformation or `inspect` for an observation
- Translate absence or failure at its consuming boundary. Build owned diagnostics inside `map_err` or `ok_or_else`. Move an input into either outcome at the point of selection
- Collect a fallible traversal into `Result` when the first failure ends it, `Validated` when independent failures accumulate, or `partition_result` when both populations are read
- Keep an infallible callback's error uninhabited (`Ok::<_, !>(..)`) and read it with `into_ok()` when the host API requires a `Result`

### [04.2]-[ERRORS]

Panics mark a broken invariant. Group failures by what callers can recover from. Use a typed source directly when it explains the whole failure, and derive `Display` once for errors that add context.

```rust
#[derive(Debug, thiserror::Error)]
pub enum LedgerError {
    #[error("{account} is {reason}")]
    Refused { account: AccountId, reason: Refusal },
    #[error("{account} is unreadable")]
    Store { account: AccountId, source: io::Error },
}
```

- Group failures by recovery and carry the existing type of the subject, operation, or location. A protocol can carry a retry directive as data
- Preserve a foreign cause through a typed `source` field. Use it directly or use `#[error(transparent)]` if it already explains the entire failure
- Borrow context or reuse a shared handle to avoid cloning a record. Render location from the decoder path or the argument's metadata
- Box a rare payload when shrinking frequent `Result` values or futures offsets the allocation. `result_large_err` measures only the error
- `thiserror` treats `#[from]` as a source. Supply an aggregate such as `NEVec<E>` as data through `map_err` or a separate conversion
- Recover only the foreign case the local contract covers. Match `io::ErrorKind::NotFound` to `Ok(None)` when it means absence and pass through other I/O errors

## [05]-[TRAITS]

Traits state a capability a consumer needs, and dispatch follows what varies and who knows the cases:

| [INDEX] | [SITUATION]                           | [FORM]                                 |
| :-----: | :------------------------------------ | :------------------------------------- |
|  [01]   | Closed set of cases the crate knows   | `enum` with a `match`                  |
|  [02]   | Implementation chosen at compile time | Generic parameter with a `where` bound |
|  [03]   | One unnamed return type               | `impl Trait` return                    |
|  [04]   | Open set chosen at run time           | `&dyn Trait` or an owning pointer      |
|  [05]   | Async capability chosen at run time   | `dynosaur` dynamic type over the trait |

- Callers choose generic arguments. Implementations choose associated types. A generic associated type can name a view per borrow
- Statically dispatched traits declare `async fn`, and a spawner bounds the future there (`G: Gateway<apply(..): Send>`, `return_type_notation`)
- Exported traits whose implementations read crate internals are `pub impl(crate) trait` (`impl_restriction`), and traits consumers fill stay open
- Bounds name the traits whose members a generic body calls, and bounds more than one function reads are stated once on their `impl` block
- Keep the type-dependent part generic. Move substantial common work into a concrete function shared by all instantiations
- Type definitions carry a bound only where a field projects through it, a derive needs it to type-check, or a `Drop` impl mirrors it
- Members restated across traits are one supertrait, and a trait with one implementor no caller fills is an inherent `impl` on a crate type
- Operations on a foreign type are functions generic over the bound they read, and traits enter for many implementations or a contract a caller fills
- Use a blanket implementation for behavior shared by every eligible type. It commits that part of the implementation space

### [05.1]-[DERIVES]

Implementations a derive generates are derived, and a hand-written `impl` states only behavior no derive covers:

| [INDEX] | [CAPABILITY]                         | [DERIVE]                                                                        |
| :-----: | :----------------------------------- | :------------------------------------------------------------------------------ |
|  [01]   | Error message and source chain       | `thiserror::Error`                                                              |
|  [02]   | Text name and parse of an enum       | `derive_more` `Display`, `FromStr`, `strum` `IntoStaticStr`, serde `rename_all` |
|  [03]   | Variant list, count, discriminants   | `strum` `VariantArray`, `EnumCount`, `EnumDiscriminants`                        |
|  [04]   | Variant built from or read as data   | `derive_more` `From`, `TryInto`, `strum` `EnumTryAs`                            |
|  [05]   | Checked newtype and its error        | `nutype`                                                                        |
|  [06]   | Arithmetic and totals per field      | `derive_more` `Add`, `Sum`                                                      |
|  [07]   | Traits adding no bound on a generic  | `derive_where`                                                                  |
|  [08]   | Wire encode and decode               | `serde`, field conversions through `serde_with`                                 |
|  [09]   | Impl no crate derives                | `macro_rules!` `derive()` rule (`macro_derive`)                                 |
|  [10]   | Impls each stating one per-type fact | `macro_rules!` `attr()` rule (`macro_attr`) on each type, at any count          |

- Derive `Copy` when callers can duplicate the value freely. A handle that transfers authority or advances a protocol may need a consuming operation even when every field is `Copy`
- Arrays listing every variant are `VariantArray::VARIANTS`, or `ValueEnum::value_variants()` where clap derives

## [06]-[EFFECTS]

Pure transitions return their effects as data beside the next state, and one async function interprets them through a closure its caller supplies:

```rust
pub async fn run(
    apply: impl AsyncFn(Effect) -> Result<(), LedgerError>,
    bound: NonZero<usize>,
    account: Account,
    commands: impl Stream<Item = Command>,
) -> Result<Account, NEVec<LedgerError>> {
    commands
        .map(Ok)
        .try_fold(account, async |held, command| {
            let (next, effects) = held.decided(command).map_err(NEVec::new)?;
            let failures = stream::iter(effects)
                .map(|effect| apply(effect))
                .buffer_unordered(bound.get())
                .filter_map(async |outcome| outcome.err())
                .collect().await;
            NEVec::try_from_vec(failures).map_or(Ok(next), Err)
        })
        .await
}
```

`Account::decided` returns `Result<(Account, Vec<Effect>), LedgerError>`, and the run ends at the first refused command or failed effect, every effect of one command running to its outcome.

Async functions hold I/O:
- Blocking or CPU-bound work runs on `spawn_blocking` or the `rayon` pool, and a runtime worker runs futures alone
- Acquisition and release pair in one scope through `Drop` or `mem::DropGuard`, and `DropGuard::dismiss(guard)` keeps the value once work commits
- Independent releases each run and join their failures through `Validated`, where a `?` between them skips every later release
- Apply timeouts, unwind handling, and instrumentation to `async { f(x).await }` when the `AsyncFn*` may be an ordinary callback that does work while constructing its future
- Catch synchronous unwinds with `panic::catch_unwind` in the owning scope. Entering a runtime with `block_on` can panic on a worker already running it
