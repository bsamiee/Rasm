---
name: coding
description: "Use when writing or reviewing Rust, covering functional design with algebraic types, results, traits, and async effects"
---

# [RUST_CODING]

Code is functional and expression-oriented, and treats each crate as part of the language:
- Errors and exit status: `thiserror`, `sysexits`
- Validated values and derives: `validated`, `nutype`, `derive_more`, `derive-where`, `strum`, `bon`
- Collections and iteration: `nonempty-collections`, `enum-map`, `itertools`
- Recursion: `stacksafe`, `recursion`
- Async: `tokio`, `tokio-util`, `futures`
- Wire, time, and money: `serde`, `jiff`, `rust_decimal`
- Tracing: `tracing`

[REFERENCES]:
- [01]-[FUNCTIONS](references/functions.md): Functions as values
- [02]-[TYPES](references/types.md): Domain type design
- [03]-[RESULTS](references/results.md): Fallible flows
- [04]-[TRAITS](references/traits.md): Capability traits
- [05]-[ITERATORS](references/iterators.md): Iterator pipelines, sequential and parallel
- [06]-[ASYNC](references/async.md): Async effects
- [07]-[BOUNDARIES](references/boundaries.md): Program input and output
- [08]-[LANGUAGE_FEATURES](references/language-features.md): Nightly language features
- [09]-[NUMERICS](references/numerics.md): Numeric code

## [01]-[FUNCTIONS]

Parameter types state every value a function accepts, and its return type every outcome a caller handles:
- Parameters run from behavior (capability traits, closures) through configuration to the runtime value, and a closure captures the leading ones
- Parameters state what no other argument holds, and those a caller could swap or leave at a default take names through a `#[bon::builder]` fn
- Builder fns take their subject under `#[builder(start_fn)]`
- Parameters take their target type, and callers convert through `.into()` in place of an `impl Into<T>` parameter
- Async callbacks take `impl AsyncFn(A) -> B`, filled by an `async` closure or an `async fn` passed by name (`fetch`)
- Members and local `macro_rules!` differing only in a number, type, flag, or applied function are one function taking it as a parameter
- Choices a caller names are an enum parameter of the function or closure taking them, a literal `true` or `false` argument marking one
- Computed flags are the value they read (`a.cmp(&b)`, `Some(_)`, `0..18`)
- Defaults needing no context are the field's own (`field: T = value` under `default_field_values`), and `Option` holds absence a later owner fills
- Values differing per platform or build are one `cfg_select!` around the differing part, and an item one platform alone holds takes `#[cfg]`
- Code reading the panic strategy branches on `cfg!(panic = "abort")`, so one unwinding pass compiles and lints both arms
- Values following a rule compute from parameters or a variant's rank (`plan >= Plan::Team`), and a table holds values no rule derives
- Facts a dependency, crate table, or the build states come from it (a version constant, a unit ratio, its `Display` text, `env!("CARGO_PKG_NAME")`)
- Strings hold text a reader receives or a wire's fixed token, and a kind, key, or name derives from its owner (a type, a variant, a field)
- Tokens parsed under aliases are one variant, `#[strum(to_string = "<token>", serialize = "<alias>")]` printing its token and parsing both
- Closures more than one site calls bind by `let`, the function's lifetime on each parameter they return, and a body called once stays at its call
- Nested `fn` items hold a helper more than one type calls, one whose output names an argument's lifetime, or one that is `const` or recursive
- Lints wrong for one site take `#[expect(<lint>, reason = "<fact>")]`, and a lint wrong for a whole crate leaves its manifest with that reason

### [01.1]-[TOTAL_FUNCTIONS]

Total functions produce a declared output for each declared input, a partial one narrowing its input to a constructed type or widening its output:
- `Tier` from a `u32` is partial when some counts are invalid, `impl From<Quantity> for Tier` holds for every constructible `Quantity`
- Empty collections are results, and `Option<Vec<T>>` exists only where a consumer treats no collection and an empty one apart
- Inputs a dependency asserts on are refused at construction or before its call by a refusal naming the value
- Associated constants a generic body needs in range take `const { assert!(<test>, "<invariant>") }`, failing at monomorphization

### [01.2]-[PURITY]

Pure functions take no `async`, `&mut`, or capability trait, and the composition root passes clock readings and host state in:

```rust
#[must_use]
pub fn expired(leeway: SignedDuration, now: Timestamp, token: &Token) -> bool { now.duration_since(token.expires) > leeway }
```

## [02]-[EXPRESSIONS]

Returned values are one struct literal setting each stated field, and a field its package derives from others comes from that package's consuming method (`Item { .. }.with_<field>(value)`):

```rust
impl From<&[Reading]> for Profile {
    fn from(readings: &[Reading]) -> Self {
        Self {
            count: readings.len(),
            span: readings.iter().map(|reading| reading.at).minmax().into_option(),
            peak: readings.iter().max_by_key(|reading| reading.celsius).map(|reading| reading.sensor),
        }
    }
}
```

- Named `let` steps hold a value read twice
- Values read once stay in the expression reading them, and each fact one source decides (a length, a found flag) binds in one tuple from one call
- Iterator pipelines hold every traversal through a named adapter (`minmax`, `counts_by`, `dedup`), and `fold` a reduction no member names
- Set operations yielding a set take their operator (`&held & &stated`, `|`, `-`, `^`)
- Values depending on more than one input come from one `match` over their tuple, and an input one arm alone reads goes in its guard
- Tuple scrutinees evaluate every member before any arm, and a removal runs in its arm's guard (`Ready if let Some(item) = queue.pop_last()`)
- Conditions guarding one value lift into it: `then` defers one, `bool::ok_or` names a failure, `then_some(v).map_or_else(f, Ok)` a fallible fallback
- Comparisons choosing a value are `cmp`, `max`, `clamp`, `abs_diff`, or `saturating_sub`

### [02.1]-[PATTERN_MATCHING]

Pattern matching keeps recognition, extraction, guards, and results together:

```rust
impl Notice {
    #[must_use]
    pub fn of(recent: SignedDuration, now: Timestamp, delivery: &Delivery) -> Option<Self> {
        match delivery {
            Delivery::Shipped { tracking, .. } => Some(Self::Track(tracking.clone())),
            Delivery::Delivered { at } => (now.duration_since(*at) < recent).then_some(Self::Arrived),
            Delivery::Returned { reason, .. } => Some(Self::Refund(*reason)),
            Delivery::Pending => None,
        }
    }
}
```

- Matches over a crate's own enum list every variant, a new one failing each match handling it, and `_` takes a foreign enum's unread rest
- Patterns bind the fields an arm reads and close with `..`, and code tracking each field of a crate's own struct (a renderer) destructures it whole
- Arms read what their pattern and an `if let` guard bind, and a test on a binding is `then_some` in its arm where failure yields `None`
- Refusal arms list each refused pair of state and input, binding the input by `refused @ ..` for the error
- Arms no value reaches go with the shape allowing them, a type narrowed at construction replacing an `unreachable!` arm
- Matches through a smart pointer or an owned buffer are deref patterns
- Slice patterns state each length (`[] => .., [first, ..] => ..`) in place of `first`, `split_last`, or a length test
- Cases share an arm or a table row where each input keeps its result, and a flag adjusting a value is a guarded arm

### [02.2]-[RECURSION]

Depth bound and the shape of the work select the form:

| [INDEX] | [APPROACH]                           | [USE_WHEN]                        | [COST]                             |
| :-----: | :----------------------------------- | :-------------------------------- | :--------------------------------- |
|  [01]   | Direct recursion                     | Depth a parser or type caps       | Each level holds a stack frame     |
|  [02]   | `become f(..)`                       | Unbounded depth, self call last   | Caller and callee signatures match |
|  [03]   | `#[stacksafe::stacksafe]` fn         | Uncapped depth, work after a call | Stack segments on the heap         |
|  [04]   | `recursion::try_expand_and_collapse` | Uncapped tree folded to one value | `MappableFrame` impl for the tree  |
|  [05]   | `iter::successors`                   | Unbounded depth, each state read  | Holds one state per step           |
|  [06]   | `try_fold` over a state range        | Unbounded depth, final state read | Intermediate states are lost       |
|  [07]   | Arena with typed keys                | Shared or cyclic successors       | Graph built before the walk        |

- `become` (`explicit_tail_calls`) runs in the caller's frame, and `extern "tail" fn` pairs (`rust_tail_cc`) call each other across signatures
- Stack depth includes native callees and implicit `Drop`, `Clone`, and equality traversal, and a tree of uncapped depth keeps its nodes in an arena
- Graph searches thread a persistent `seen` set through `try_fold(seen.update(node), ..)` over neighbours, breaking on a find, else growing the set
- Walks refusing a cycle on their path pass each child `path.update(node)` of an `imbl::HashSet`, refusing a node the path holds

## [03]-[TYPES]

Types make every constructible value valid, and counting their values (struct counts multiply, enum counts add) exposes states no domain holds.

### [03.1]-[ALGEBRAIC_TYPES]

Each state a consumer inspects is one variant holding exactly the data valid in that state:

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
- Flags and `Option` fields one state reads become one variant per valid state, and fields read only together one `Option` of a record
- Results of more than one kind about one value are one `Vec` of their enum
- `Result` holds failure alone, and each refused input (a row no rule reads, a key no table holds) is one
- Variants standing for absence (`Closed`, `Unset`) are an `Option` around the enum, and foreign sentinels (id 0) become `None` where they enter

### [03.2]-[CONSTRAINED_VALUES]

Rules the domain owns (a range, a sorted list) become types only their constructor builds, and each operation takes and returns the type:
- `nutype` declares a validated newtype with its `<Name>Error` enum, or returns the crate error through `validate(with = <fn>, error = <Error>)`
- Floats ruled by sign and finiteness alone take their `typed_floats` type (`tf64::StrictlyPositiveFinite`), and `nutype` holds a rule beyond it
- Values whose consumers read a derived quantity are a struct holding it, its constructor computing and testing it once
- Concepts with no rule keep the type they have, a foreign or generic type written at each use (`Vec<Line>`) in place of a `type` alias
- Guarded records declare `pub mut(self)` fields (`mut_restriction`), read and matched anywhere, built and written in their module alone
- Plain `pub` fields hold values no rule across fields constrains, each in its foreign type and unwrapped at the raw call reading it
- Constants build in a const context, an invalid value failing the build, and a `NonZero` constant is `NonZero::new(<value>).unwrap()`
- Money is `Decimal`, and time is jiff's `Timestamp`, `Zoned`, `Span`, or `SignedDuration`

### [03.3]-[OWNERSHIP]

Ownership states who decides a value's lifetime:
- Functions storing an argument take it by value, the caller deciding whether to clone, and readers borrow it
- Single-pass readers take `IntoIterator<Item: Borrow<T>>`, serving a borrowed `Vec`, an owned one, and `iter::once(value)` alike
- Buffers kept across calls hold at most the depth or batch their reader takes
- Values tasks share for reading are `Arc<str>`, `Arc<[T]>`, or the handle a dependency states for them
- Owned sources move into their result through `into_iter()`
- Steps only some inputs take return `Cow<'_, T>`, the untouched path borrowing its input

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
- Stages deciding one field change its type by a defaulted parameter (`Job<R = Option<Retry>>`), `Job { retry: .., ..stated }` copying the rest

### [03.5]-[COLLECTIONS]

Collections follow their most frequent operation, picked again when a rebuild changes its reads, and one keyed map's value holds what parallel tables kept per key:

| [INDEX] | [OPERATION]                   | [COLLECTION]                                   |
| :-----: | :---------------------------- | :--------------------------------------------- |
|  [01]   | Ordered reads                 | `Vec<T>`, `Box<[T]>` once frozen               |
|  [02]   | Snapshots shared or versioned | `imbl::Vector`, `imbl::OrdMap`                 |
|  [03]   | Keyed, insertion order read   | `IndexMap`, `IndexSet`                         |
|  [04]   | Keyed, key order read         | `BTreeMap`, `BTreeSet`                         |
|  [05]   | Keyed, no order read          | `HashMap`, `HashSet`, `Vec` over a dense index |
|  [06]   | One value per enum variant    | `EnumMap`                                      |
|  [07]   | At least one element          | `NEVec`, `NESet`                               |
|  [08]   | Nodes referring to each other | `SlotMap` with typed keys                      |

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

Input boundaries select the result type, functions keep it, and one point converts it by the target's method (`ok_or`, `ok`, `transpose`).

### [04.1]-[COMPOSITION]

Each step is a function, and its operator follows its signature and whether steps depend on each other:

| [INDEX] | [SIGNATURE]                       | [OPERATOR]                                        | [BEHAVIOR]                      |
| :-----: | :-------------------------------- | :------------------------------------------------ | :------------------------------ |
|  [01]   | `T -> Result<U, E>`               | `?` in sequence, `and_then` in a chain            | Continues with a dependent step |
|  [02]   | `Option<T>` or `bool` to `Result` | `ok_or`, `bool::ok_or`                            | Names the error absence means   |
|  [03]   | Independent `Result`s             | `Validated::from`, `map2` to `map4`               | Joins every failure             |
|  [04]   | Items with `T -> Result<U, E>`    | `collect::<Result<Vec<U>, E>>()`                  | Stops at the first failure      |
|  [05]   | Items with `T -> Result<U, E>`    | `collect::<Validated<Vec<U>, E>>()`               | Joins every failure             |
|  [06]   | Refusals of checks over one value | `NEVec::try_from_vec(all).map_or(Ok(value), Err)` | Value, or every refusal         |
|  [07]   | Items, both sides read            | `partition_result`                                | Splits successes from failures  |

- Checks over one built value each return `impl Iterator<Item = E>`, chained and collected once
- `NEVec` implements no `FromIterator`, and a `NonEmptyIterator` collects into it through `FromNonEmptyIterator`
- Failures across elements are one variant over an `NEVec` of element and typed source pairs
- Infallible callbacks a foreign API types as fallible return `Ok::<_, !>(..)`, and the chain reads its value through `into_ok()`

### [04.2]-[ERRORS]

Panics mark a broken invariant. Refusals are one crate error enum, a variant per relation a caller branches on, and its derived `Display` is the one place their text is written:

```rust
#[derive(Debug, thiserror::Error)]
pub enum LedgerError {
    #[error("{account} is {reason}")]
    Refused { account: AccountId, reason: Refusal },
    #[error("{account} is unreadable")]
    Store { account: AccountId, source: io::Error },
}
```

`Refusal` is a fieldless enum deriving `derive_more::Display` under `#[display(rename_all = "kebab-case")]`, its variant names as its text:
- Messages render fields their source omits and branch through `fmt::from_fn`, `Report` printing each source after them
- Fields named `source` hold the typed foreign error, and `FromStr` returns the crate error as its `Err`
- Field names a caller passes print through a fieldless enum under `rename_all = "snake_case"` (`Input::InitialStep` as `initial_step`)
- Context one scope's failures share is one variant holding its `#[source]` fault
- Quantities, sizes, and durations print with `uom` `into_format_args(<unit>, Abbreviation)`, `bytesize::ByteSize`, and `SignedDuration` under `{:#}`
- Crates serving tools or commands add the retry or next call as data of their protocol error
- Foreign errors describing the whole failure stay direct, or reach one variant through `#[error(transparent)]` and `#[from]`
- Boundaries `map_err` a foreign error into its variant beside an operation field and the path, key, or position it omits, alike at every call
- Functions returning `Result<_, NEVec<E>>` take one `impl From<E> for NEVec<E>`, a single-error step converting through `?`
- Absence a foreign call reports as an error (`io::ErrorKind::NotFound`) becomes `Ok(None)` through one arm matching it alone
- Discards are one arm naming each error variant they drop (`Err(strum::ParseError::VariantNotFound) => None`)

### [04.3]-[EXIT]

Entry points report each failure as `Report::new(&error)` (`error_reporter`), then convert it by value into `sysexits::ExitCode`:

```rust
impl From<LedgerError> for ExitCode {
    fn from(value: LedgerError) -> Self {
        match value {
            LedgerError::Refused { reason: Refusal::Missing, .. } => Self::NoInput,
            LedgerError::Refused { reason: Refusal::Overflow | Refusal::Frozen, .. } => Self::DataErr,
            LedgerError::Store { source, .. } => source.into(),
        }
    }
}
```

Inner layers return failures unreported, and accumulated failures exit with their first item's status.

## [05]-[TRAITS]

Traits state a capability a consumer needs, and dispatch follows what varies and who knows the cases:

| [INDEX] | [SITUATION]                           | [FORM]                                 |
| :-----: | :------------------------------------ | :------------------------------------- |
|  [01]   | Closed set of cases the crate knows   | `enum` with a `match`                  |
|  [02]   | Implementation chosen at compile time | Generic parameter with a `where` bound |
|  [03]   | One unnamed return type               | `impl Trait` return                    |
|  [04]   | Implementation chosen at run time     | `Box<dyn Trait>`, `Arc<dyn Trait>`     |
|  [05]   | Async capability chosen at run time   | `dynosaur` dynamic type over the trait |

- Associated types hold an output the implementor decides, and generic parameters a choice the caller makes
- Traits declare `async fn`, and a function spawning its future bounds it there (`G: Gateway<apply(..): Send>` under `return_type_notation`)
- Traits one crate implements are `pub impl(crate) trait` (`impl_restriction`)
- Bounds name the traits whose members a generic body calls, and bounds more than one function reads are stated once on their `impl` block
- Members restated across traits are one supertrait, and a trait with one implementor no caller fills is an inherent `impl` on a crate type
- Operations on a foreign type are functions generic over the bound they read, a trait existing for many implementations or a contract a caller fills
- Extension traits are a public `<Trait>Ext: <Trait>` with one blanket impl over `T: <Trait> + ?Sized` and provided methods continuing call chains
- Text one site renders is a `fmt::from_fn` closure, and a foreign value prints whole through its own `Display` (a flag set)

### [05.1]-[DERIVES]

Implementations a derive generates are derived, and a hand-written `impl` states only behavior no derive covers:

| [INDEX] | [CAPABILITY]                        | [DERIVE]                                                    |
| :-----: | :---------------------------------- | :---------------------------------------------------------- |
|  [01]   | Error message and source chain      | `thiserror::Error`                                          |
|  [02]   | Text name and parse of an enum      | `derive_more` `Display`, `FromStr`, `strum` `IntoStaticStr` |
|  [03]   | Variant list, count, discriminants  | `strum` `VariantArray`, `EnumCount`, `EnumDiscriminants`    |
|  [04]   | Variant built from or read as data  | `derive_more` `From`, `TryInto`, `strum` `EnumTryAs`        |
|  [05]   | Checked newtype and its error       | `nutype`                                                    |
|  [06]   | Arithmetic and totals per field     | `derive_more` `Add`, `Sum`                                  |
|  [07]   | Traits adding no bound on a generic | `derive_where`                                              |
|  [08]   | Wire encode and decode              | `serde`, field conversions through `serde_with`             |
|  [09]   | Impl no crate derives               | `macro_rules!` `derive()` rule (`macro_derive`)             |

`derive()` rules match the item `#[derive(<Macro>)]` marks, and `${count($field)}` (`macro_metavar_expr`) sizes an array by its fields.

## [06]-[EFFECTS]

Pure transitions return their effects as data beside the next state, and one async function interprets them through a closure its caller supplies:

```rust
pub async fn run(apply: impl AsyncFn(Effect) -> Result<(), LedgerError>, bound: NonZero<usize>, account: Account, commands: impl Stream<Item = Command>) -> Result<Account, NEVec<LedgerError>> {
    commands
        .map(Ok)
        .try_fold(account, async |held, command| {
            let (next, effects) = held.decided(command)?;
            NEVec::try_from_vec(stream::iter(effects).map(|effect| apply(effect)).buffer_unordered(bound.get()).filter_map(async |outcome| outcome.err()).collect().await).map_or(Ok(next), Err)
        })
        .await
}
```

`Account::decided` returns `Result<(Account, Vec<Effect>), LedgerError>`, and the run ends at the first refused command or failed effect, every effect of one command running to its outcome.

Async functions hold I/O:
- Libraries return futures and streams, and every task they spawn has an owner that joins it (`JoinQueue`, `JoinSet`, `TaskTracker`)
- Blocking or CPU-bound work runs on `spawn_blocking` or the `rayon` pool, and a runtime worker runs futures alone
- Acquisition and release pair in one scope through `Drop` or `mem::DropGuard`, and `DropGuard::dismiss(guard)` keeps the value once work commits
- Independent releases each run and join their failures through `Validated`, where a `?` between them skips every later release

Effects are independent when the domain says so, and a bound the caller passes sizes each fan-out:

| [INDEX] | [SCENARIO]                        | [FORM]                                            | [BEHAVIOR]                         |
| :-----: | :-------------------------------- | :------------------------------------------------ | :--------------------------------- |
|  [01]   | Fixed set of independent effects  | `tokio::join!`, then `Validated` `map2` to `map4` | Concurrent, joins every failure    |
|  [02]   | Fixed set, one failure returned   | `tokio::join!`, then `?` at each outcome's use    | Concurrent, every branch finishes  |
|  [03]   | Collection of independent effects | `buffer_unordered(bound.get())`                   | At most `bound`, every failure     |
|  [04]   | Ordered results                   | `buffered(bound.get())`                           | At most `bound`, input order       |
|  [05]   | Dependent effects                 | `.await?` in sequence                             | Serial, stops at the first failure |

## [07]-[TESTS]

Use `rust:testing` for tests.
