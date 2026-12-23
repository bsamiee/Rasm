---
name: coding
description: "Use when writing or reviewing Rust, covering functional design with algebraic types, results, traits, and async effects"
---

# [RUST_CODING]

Code is functional and expression-oriented, and calls each dependency at the full depth of its API as part of the language:
- Use `rust:build` for manifests, lint levels, and profiles
- Use `rust:testing` for tests

[REFERENCES]:
- [01]-[FUNCTIONS](references/functions.md): Functions as values, and the borrows a signature states
- [02]-[TYPES](references/types.md): Domain type design
- [03]-[RESULTS](references/results.md): Fallible flows
- [04]-[TRAITS](references/traits.md): Capability traits
- [05]-[ITERATORS](references/iterators.md): Iterator pipelines, sequential and parallel
- [06]-[ASYNC](references/async.md): Async effects
- [07]-[BOUNDARIES](references/boundaries.md): Program input and output
- [08]-[LANGUAGE_FEATURES](references/language-features.md): Nightly language features
- [09]-[NUMERICS](references/numerics.md): Numeric code

## [01]-[FUNCTIONS]

Design the module tree around what callers import and the invariants each module protects.

- Declare the root module tree and its selected exports in `lib.rs`. Put implementations in domain modules and shared errors in `errors.rs`
- Keep implementation details private. Use `pub(super)` for a parent, `pub(in crate::domain)` for a subtree and `pub(crate)` across domains
- Read the call site and the generated API together. Give each type a public signature names a public path
- Re-export an item by name (`mod edges; pub use edges::strokes;`) from any module when it clarifies an import or shields a private implementation
- Keep one subject with its methods and trait implementations. Split a distinct responsibility into a named child module

Parameter types state every value a function accepts, and its return type every outcome a caller handles.
- Parameters run from behavior (capability traits, closures) through configuration to the runtime value, and a closure captures the leading ones
- Parameters take their target type, and callers convert through `.into()` in place of an `impl Into<T>` parameter
- Callbacks a caller awaits take `impl AsyncFn(A) -> B`, and callbacks spawned as `'static + Send` take `impl Fn(A) -> F`
- Predicates and independent yes-or-no properties use `bool`. Mutually exclusive modes take the type that names them
- Computed flags are the value they read (`a.cmp(&b)`, `Some(_)`, `0..18`, `'a'..='z'`), and a flag beside optional data is that data's `Option`
- Defaults needing no context are the field's own (`field: T = value` under `default_field_values`), and `Option` holds absence a later owner fills
- Values following a rule compute from parameters or a variant's rank (`plan >= Plan::Team`), and a table holds values no rule derives
- Facts a dependency, crate table, or the build states come from it (`Length::new::<foot>(1.0).get::<inch>()`, a builder default, `env!(..)`)
- Behavior a dependency owns (`Display`, `FromStr`, `Ord`, `to_ascii_uppercase`, `contains_rect`) is its member, in place of a rebuild from parts
- Derive a value from its owner. Keep an independent constant at the narrowest scope that shares it
- Correct a defective project rule at its source. Resolve compiler and library findings without lowering levels
- Functions carry no `#[inline]`, `#[cold]`, `hint::cold_path`, or `likely`, as LTO and rustc decide, and a hint enters beside its benchmark

Values differing per platform or build are one `cfg_select!` around the differing part, in item, expression, or type position:

```rust
pub fn raised() -> io::Result<()> {
    cfg_select! {
        target_os = "macos" => qos::raise(),
        _ => Err(io::ErrorKind::Unsupported.into()),
    }
}
```

- `#[cfg]` twins repeating a signature and `if cfg!(P) { a } else { b }` are one `cfg_select!`, and an item one platform alone holds takes `#[cfg]`
- `cfg!(P)` stays as an operand of portable code (`cfg!(panic = "abort") && owned`), type-checking both operands on every target

Members repeating one body over a type, literal, or flag are one generic item, blanket impl, or function taking it as a parameter. Members differing only in names a generic cannot carry (a method name, a module path, a unit, a variant) are one table `macro_rules!`:

```rust
macro_rules! unit {
    ($($quantity:ident in $module:ident),+) => {$(
        impl Unit<$quantity> {
            pub fn new<N>() -> Self where N: $module::Unit + Conversion<f64, T = f64> { Self { one: $quantity::new::<N>(1.0), symbol: N::abbreviation() } }
        }
    )+};
}

unit!(Length in length, Area in area);
```

Keep module declarations visible to source readers. Generate the repeated implementations or dispatch from their common declaration.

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

Pure functions take no `async`, `&mut`, or capability trait, and the composition root passes clock readings and host state in:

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

- Bodies end in one expression and hold no `return`, labeled-block `break`, or let-else, a refusal yielding `Err` or `None` before `?`
- Named `let` steps hold a value read twice, or a `&mut` call's result ahead of a call borrowing the same place
- Values read beside their parts bind once by `@` (`let first @ (value, file) = next?;`) when `Copy` or borrowed, an owned one failing to compile
- Values read once stay in the expression reading them, and each fact one source decides binds in one tuple from one call
- Types inference cannot reach sit once on a seed or constructor (`IndexMap::<_, NEVec<_>>::new()`), and bindings a callee's bound fixes take none
- Iterator pipelines hold every traversal through a named adapter (`minmax`, `counts_by`, `dedup`), and `fold` a reduction no member names
- Set operations yielding a set take their operator (`&held & &stated`, `|`, `-`, `^`)
- Match a tuple when its values decide one outcome together. Independent optional steps compose in order as `[a, b, c].into_iter().flatten()`
- Tuple scrutinees evaluate every member before any arm, and a removal runs in its arm's guard (`Ready if let Some(item) = queue.pop_last()`)
- Conditions making one value optional or fallible lift into it: `then` defers the value, and `bool::ok_or` names the failure
- Comparisons choosing a value are `cmp`, `max`, `clamp`, `abs_diff`, or `saturating_sub`, and a sign taken from another value is `copysign`
- `cmp::max_by` returns its second argument on a tie and `min_by` its first, so `max_by(b, a, ..)` matches `if d(a) < d(b) { b } else { a }`
- Postfix calls chain straight off a block-like `match { .. }` in statement position, with no binding or parentheses

Start with the data that decides a choice. Keep a typed value through the choice so the selected arm can use it.

| [INDEX] | [DECISION]                             | [FORM]                                                                   |
| :-----: | :------------------------------------- | :----------------------------------------------------------------------- |
|  [01]   | Compare values                         | `left.cmp(&right)`, `min_by_key`, `clamp`                                |
|  [02]   | Classify a range or input shape        | Range, tuple or slice pattern                                            |
|  [03]   | Use a found element                    | `find_map`, `map_or_else`, `ok_or_else`                                  |
|  [04]   | Choose an optional result              | `then` for deferred work, `then_some` for an available value             |
|  [05]   | Combine independent failures           | `partition_result` or `Validated`                                        |
|  [06]   | Combine sequences with different roles | Attach the role while each sequence still has its identity, then `chain` |

Match the input that produced a flag. Keep a predicate when the caller needs the truth value. A boolean match, an artificial option or a mutable fold hides the same branch.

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

- Matches over a crate's own enum list every variant, and `_` takes a foreign enum's unread variants, an or-pattern of all included (`Ok(_) | Err(_)`)
- Patterns bind fields an arm reads and close with `..` in place of `field: _`, and code tracking each field of an owned struct destructures it whole
- Match the original input and use a guard for a condition that depends on the pattern bindings
- Arms whose body re-decides a value computed from their bindings take an `if let` guard, and one re-deciding a local in hand joins a tuple `match`
- Arms read what their pattern and guard bind, guard bindings borrow, and a test on a binding is `then_some` in its arm where failure yields `None`
- Refusal arms list each refused pair of state and input, binding the input by `refused @ ..` for the error
- Arms no value reaches go with the shape allowing them, a type narrowed at construction replacing an `unreachable!` arm
- Matches through `Box`, `Rc`, `Arc`, `Vec`, `String`, or `Cow` are deref patterns, nested boxed fields matched in one pattern
- Decisions over a slice's length are slice patterns (`[] => .., [first, ..] => ..`, `whole @ [a, b]`) in place of `is_empty`, `len`, or fixed indices
- Character classes in multi-arm or slice patterns are ranges (`'a'..='z'`, `[] | [b'0'..=b'9', ..]`), and a lone class test is `is_ascii_*`
- Presence tests an arm reads are that read (`get(k).map_or_else(..)`, `collect::<Option<Vec<_>>>()`) in place of `contains` or `all` and a lookup
- Cases share an arm or a table row where each input keeps its result, and a flag adjusting a value is a guarded arm

### [02.2]-[CONDITIONAL_EFFECTS]

Conditions decide whether an effect is created, and the effect's shape selects the form:

| [INDEX] | [EFFECT]                                | [FORM]                                                       |
| :-----: | :-------------------------------------- | :----------------------------------------------------------- |
|  [01]   | Repeat changes nothing                  | Unconditional call                                           |
|  [02]   | Callee takes an `Option`                | `Option` as its argument (`follows_from(parent.and(id))`)    |
|  [03]   | Async, unit or optional output          | `OptionFuture::from(gate.map(effect)).await`                 |
|  [04]   | Fallible and synchronous                | `gate.map(effect).transpose()?`                              |
|  [05]   | Unit and synchronous, reading the value | `gate.into_iter().for_each(effect)`                          |
|  [06]   | Unit and synchronous, under a `bool`    | `flag.then(effect)`                                          |
|  [07]   | Reading a value one arm creates         | That arm, through `Either` and `.either(Ok, \|created\| ..)` |

- Gates wrap the work they gate (`gate.map(|held| spawn_blocking(..))`), as a gate read inside `spawn_blocking` starts a task with none held
- Match the state that requires an awaited result. Create and await the future in that arm so a cached value starts no work
- `match` with an empty arm and `into_iter().for_each(|_| ..)` over a value the closure ignores restate a branch, and the table's form replaces them
- Closures pass their result out through the return of the API calling them, and a value it cannot return takes one plain write to a captured slot
- Captured-slot writes through `insert`, `replace`, or `get_or_insert` are that write renamed, and one plain assignment replaces them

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
- Flags and `Option` fields one state reads become one variant per valid state, and fields read only together one `Option` of a record
- Results of more than one kind about one value are one `Vec` of their enum
- `Result` holds failure alone, and each refused input (a row no rule reads, a key no table holds) is one
- Variants standing for absence (`Closed`, `Unset`) are an `Option` around the enum, and foreign sentinels (id 0) become `None` where they enter
- Resolve an omitted flag to its default once. A distinct third mode (`Inherit`, `Enable`, `Disable`) calls for an enum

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
- Checks over parts of one shared state run in one read, and per-event serializers derive `Serialize` on a record borrowing long-lived data
- Keys computed per element borrow a path the item holds for its source lifetime, as a cloned key costs one clone per element
- Rewrites add no copy: a guard borrows and its arm moves (`match earlier { earlier if fits => Ok(earlier), earlier => Err(earlier) }`)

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

Input boundaries select the result type, functions keep it, and one point converts it by the target's method (`ok_or`, `ok`, `transpose`).

### [04.1]-[COMPOSITION]

Each step is a function, and its operator follows its signature and whether steps depend on each other:

| [INDEX] | [SIGNATURE]                         | [OPERATOR]                                                 | [BEHAVIOR]                      |
| :-----: | :---------------------------------- | :--------------------------------------------------------- | :------------------------------ |
|  [01]   | `T -> Result<U, E>`                 | `?` in sequence, `and_then` in a chain                     | Continues with a dependent step |
|  [02]   | `Option<T>` or `bool` to `Result`   | `ok_or`, `bool::ok_or`                                     | Names the error absence means   |
|  [03]   | Slice or variant a later step reads | `as_array::<N>()`, `try_as_<variant>()`, then `ok_or(..)?` | Binds it or refuses             |
|  [04]   | Independent `Result`s               | `Validated::from`, `map2` to `map4`                        | Joins every failure             |
|  [05]   | Items with `T -> Result<U, E>`      | `collect::<Result<Vec<U>, _>>()`, `collect()` under a type | Stops at the first failure      |
|  [06]   | Items with `T -> Result<U, E>`      | `collect::<Validated<Vec<U>, E>>()`                        | Joins every failure             |
|  [07]   | Refusals of checks over one value   | `NEVec::try_from_vec(all).map_or(Ok(value), Err)`          | Value, or every refusal         |
|  [08]   | Items, both sides read              | `partition_result`                                         | Splits successes from failures  |

- Checks over one built value each return `impl Iterator<Item = E>`, chained and collected once
- `NEVec` implements no `FromIterator`, and a `NonEmptyIterator` collects into it through `FromNonEmptyIterator`
- Failures across elements are one variant over an `NEVec` of element and typed source pairs
- Refusal arms moving a value the success path reads thread it through the success side (`derived.map(|kind| (kind, target)).ok_or_else(..)?`)
- Map a successful tail with `x.await.map(Wrap)`. Use `a.and(b)` for an existing result and `a.and_then(|_| run())` to defer a call
- Build owned diagnostics in `map_err` or `ok_or_else` so successful calls skip formatting and copying the input
- Success effects between a `?` and the tail are `inspect` on the result (`bound.inspect(|(address, _)| tracing::info!(..)).map_err(..)`)
- Infallible callbacks a foreign API types as fallible return `Ok::<_, !>(..)`, and the chain reads the value through `into_ok()`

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

Choose an error by the recovery available to the caller. Preserve the concrete source and add facts the source lacks.
- Failures differing only in subject share a variant carrying the subject's existing type. Split variants when callers handle them differently
- Group failures at a boundary that shares a recovery decision. Independent operations can expose distinct errors
- Borrow context or reuse a shared handle when errors would otherwise clone a record
- Box a rare payload when shrinking frequent `Result` values or futures offsets the allocation. `result_large_err` measures only the error
- Messages render fields their source omits and branch through `fmt::from_fn`, `Report` printing each source after them
- Fields named `source` hold the typed foreign error in place of `Box<dyn Error>`, and `FromStr` returns the parsing error
- Refusals the crate decides are its own variant of typed facts, in place of a foreign or text error built from a string (`io::Error::other(..)`)
- Take field names from the decoder path or the argument's own metadata. A second enum spelling those names can drift
- Context one scope's failures share is one variant holding its `#[source]` fault
- Quantities, sizes, and durations print with `uom` `into_format_args(<unit>, Abbreviation)`, `bytesize::ByteSize`, and `SignedDuration` under `{:#}`
- Crates serving tools or commands add the retry or next call as data of their protocol error
- Foreign errors describing the whole failure stay direct, or reach one variant through `#[error(transparent)]` and `#[from]`
- Boundaries `map_err` a foreign error into its variant beside an operation field and the path, key, or position it omits, alike at every call
- `thiserror` treats `#[from]` as a source. For an aggregate such as `NEVec<E>`, derive `From` separately or use `map_err` to supply it as data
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

Inner layers return failures unreported, accumulated failures exit with their first item's status, and child status checks read `status.exit_ok()?` (`exit_status_error`), or `status.success().ok_or_else(|| <Variant> { status, stderr })?` where the refusal holds captured output.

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

- Exported non-generic types whose fields are all `Copy` derive `Copy`, small ones passing by value
- Arrays listing every variant are `VariantArray::VARIANTS`, or `ValueEnum::value_variants()` where clap derives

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
- Guards around an `AsyncFn*` call (`catch_unwind`, `timeout`, `instrument`) wrap `async { f(x).await }`, as `f(x)` runs code before the guard exists
- Synchronous scopes catch their own unwind (`panic::catch_unwind`), as routing them through `block_on` panics a body that enters an executor

Effects are independent when the domain says so, a held collection sizing a batch and a bound the caller passes sizing a fan-out over input:

| [INDEX] | [SCENARIO]                       | [FORM]                                               | [BEHAVIOR]                         |
| :-----: | :------------------------------- | :--------------------------------------------------- | :--------------------------------- |
|  [01]   | Fixed set of independent effects | `tokio::join!`, then `Validated` `map2` to `map4`    | Concurrent, joins every failure    |
|  [02]   | Fixed set, one failure returned  | `tokio::join!`, then `?` at each outcome's use       | Concurrent, every branch finishes  |
|  [03]   | Batch, one call per held item    | `join_all`, then `collect::<Validated<Vec<_>, _>>()` | Concurrent, joins every failure    |
|  [04]   | Fan-out over input               | `buffer_unordered(bound.get())`                      | At most `bound`, every failure     |
|  [05]   | Ordered results                  | `buffered(bound.get())`                              | At most `bound`, input order       |
|  [06]   | Dependent effects                | `.await?` in sequence                                | Serial, stops at the first failure |
