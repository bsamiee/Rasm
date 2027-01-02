---
name: dotnet-coding
description: "Use when writing or reviewing C#, covering functional design with result and effect types"
---

# [DOTNET_CODING]

Covers C# design from signature shape to host boundary over LanguageExt and Thinktecture types.

[REFERENCES]:
- [01]-[FUNCTIONS](references/functions.md): Behavior held as function values and programs composed from them
- [02]-[SEQUENCES](references/sequences.md): Collection work as deferred stages and folds
- [03]-[RESULTS](references/results.md): Outcomes as values that workflows compose under result equations and hosts translate
- [04]-[IMMUTABLE_DATA](references/immutable-data.md): Change modeled as successive snapshots, with persistent structures and their costs
- [05]-[EFFECTS](references/effects.md): Side effects described as values around a pure core and run once by host
- [06]-[STATE](references/state.md): Behavior depending on earlier inputs, with state as explicit input and its successor as output
- [07]-[STREAMS](references/streams.md): Values that arrive over time and processes that serialize changes to one shared value
- [08]-[EVENT_SOURCING](references/event-sourcing.md): Entity transitions stored as source of truth, with every snapshot and view derived from them
- [09]-[LANGUAGE_FEATURES](references/language-features.md): Features that replace a family of members or hand-written form with one declaration
- [10]-[ANALYZERS](references/analyzers.md): Roslyn analyzers and fixes, with findings established by resolved semantics and edits preserving meaning
- [11]-[INTEROP](references/interop.md): C# half of a C interface, from generated bindings to statuses, handles, and callbacks

## [01]-[FUNCTIONS]

Parameters run from configuration to policy to data, and one body then serves partial application, pipelines, and every container:

```csharp
internal static class Prices {
    public static readonly Func<decimal, decimal, Line, decimal> Quote = static (discount, tax, line) => line.Total * (1m - discount) * (1m + tax);
    public static readonly Func<Line, decimal> Retail = par(Quote, 0m, 0.2m);
    public static decimal Sum<F>(Func<Line, decimal> price, K<F, Line> lines) where F : Foldable<F> => lines.Fold(0m, (sum, line) => sum + price(line));
}
```

- `Func` and `Action` hold function values, declared delegates stay for `ref`, `out`, `in`, `params`, and pointer parameters
- Multi-argument method groups defeat generic type inference, and a `Func` field passes to `Map` by name
- Extension members sit in one `extension(<receiver>)` block per receiver with its type parameters and constraints, on types another library declares
- Owned enums declare no members, so their operations sit in an `extension(<enum>)` block beside the enum
- Members differing in a number, sign, flag, or applied function are one member taking that value as a parameter
- Options of one host call keep the host's type, name, and default as `init` members of the request record describing that call
- Flags one member reads stay `bool`, and a smart enum item or union case holds a choice members share or a caller stores
- Runtime, package, host, and sibling library members are called at each use, found by searching those owners for the type a new member returns
- Paths a caller names arrive as arguments, and sibling paths derive from them (`Path.ChangeExtension(file, ".tmp")`)
- Types exist for an enforced invariant, a matched case, owned operations, or one value public signatures repeat, and arguments read once are a tuple
- Same-typed parameters take distinct refined types, and a swapped call then fails to compile
- `public` marks what a library's clients construct, match, receive, or call, cases and results included, and other declarations stay `internal`

### [01.1]-[HONEST_SIGNATURES]

Signatures state each outcome, and narrowing an input to a refined type or widening the output to `Option<A>` or `Fin<A>` closes a gap:
- `Unit` gives an effect a value, and `fun` converts an `Action` into a `Func<Unit>`
- Lambdas returning a value take their `Func` type from their declaration or a type argument
- `?` appears only where an external representation requires it, and `Optional` converts it to `Option<A>` there for a step that maps or binds it
- Missing values are `None`, and a host reading `""` gets it from one `Option<string>` conversion
- `Optional` lifts a nullable result into an outcome naming its failure, where `!`, `object?` casts, and `ValueUnsafe` skip the check

### [01.2]-[PURITY]

Pure functions read their arguments and immutable values alone, and the clock and the reader's culture enter as arguments:

```csharp
internal static class Stamps {
    public static string Format(Instant now, CultureInfo culture, string label) => string.Create(culture, $"{now} - {label}");
}
```

### [01.3]-[HIGHER_ORDER_FUNCTIONS]

Dependencies are the functions a consumer calls: a validator is `T -> Fin<T>`, a lookup `Id<T> -> IO<Option<T>>`, a write `T -> IO<Unit>`, and a clock `IO<Instant>`. Call sites select the form:
- Behaviors sharing a signature and varying as data -> collection of functions
- First match over values -> ordered `(When, Then)` rows read by `Find`
- One operation of a wide API -> closure over the rest
- One container-specific overload per type -> `K<F, A>` under `Monad<F>` or `Foldable<F>`

## [02]-[EXPRESSIONS]

Bodies are single expressions, and each choice is a case the compiler checks, a table row, a composed predicate, or a delegate an item holds:
- Reductions take their named member (`Min(seed)`, `Max(seed)`), then `Fold` with a seed
- Values read twice bind once in a query `let` or a `switch` pattern testing them, and one read once sits inline, a constant restating its literal too
- Intermediates of a `Map` or `Bind` step take a query over the same container, `let` naming each
- Declarations name their type and take the value from it (`new()`, `[]`, `default`), and `var` stays in patterns
- Members with an `out` parameter take `out <Type> <name>` inline, read by a later operand (`&&` right side, conditional arm, next tuple element)
- Text that differs by case is one expression choosing between complete values, with no fragment spliced in
- `with(comparer)` inside a collection expression builds a configured collection in one expression
- String-keyed collections and text comparisons name their `StringComparer` or `StringComparison`, ordinal included
- CA1416 reads `OperatingSystem.IsMacOS() ? <call> : <other>` in the body making the call, and no guard through a lambda, query, or `switch`
- Guarded delegates pass a method marked `[SupportedOSPlatform]` as a method group, as the attribute on a lambda has no effect

### [02.1]-[PATTERN_MATCHING]

Switch expressions over a closed base name every case, and relational patterns split one case by its data:

```csharp
internal closed record Entry {
    internal sealed record Flat(decimal Amount, decimal Rate) : Entry;
    internal sealed record Tiered(decimal Amount, decimal Rate, decimal Bonus) : Entry;
    internal sealed record Settled : Entry;

    public decimal Interest
        => this switch {
            Flat { Amount: var amount, Rate: var rate } => amount * rate,
            Tiered { Amount: > 20_000m } tiered => tiered.Amount * (tiered.Rate + tiered.Bonus),
            Tiered tiered => tiered.Amount * tiered.Rate,
            Settled => 0m,
        };
}
```

- Tuple switches are decision tables keyed by every condition the branch tests, where a subsumed row is CS8510 and an uncovered combination CS8509
- Values every row reads bind ahead of the table, and a step after the `switch` applies what every row shares
- List patterns bind delimited fields, headers, and footers by position
- Patterns call getters, indexers, and `Deconstruct` in unspecified order, and those members stay pure
- Text, codes, and other fallible input decode once on entry into `Option<A>`, a smart enum item, or a closed union, which every match reads

### [02.2]-[TUPLES]

Named tuple elements group values a later projection reads, return a second result in place of `out`, and key a table row:

```csharp
internal static class Reports {
    public static Seq<(Item Item, Seq<string> Tags)> Tagged(Func<Item, Seq<string>> tags, Seq<Item> items)
        => items.Map(item => (Item: item, Tags: tags(item))).Filter(static row => !row.Tags.IsEmpty);
}
```

### [02.3]-[RECURSION]

C# guarantees no tail call, and depth bound and successor sharing select the form:

| [INDEX] | [APPROACH]                              | [USE_WHEN]                                                                      |
| :-----: | :-------------------------------------- | :------------------------------------------------------------------------------ |
|  [01]   | Union `Fold` with one function per case | Recursive union of small fixed depth                                            |
|  [02]   | `Trampoline<A>`                         | Pure recursion of unbounded depth, each recursive call inside `Trampoline.More` |
|  [03]   | `Monad.recur`                           | Effectful transition, only the final value needed                               |
|  [04]   | `SuperEnumerable.Generate`              | Pure transition, `First` or `TakeUntil` states its end                          |
|  [05]   | `LanguageExt.List.unfold`               | Step emits a value apart from its state, `None` ends                            |
|  [06]   | `SuperEnumerable.TraverseDepthFirst`    | Tree read as a sequence of nodes                                                |
|  [07]   | Graph traversal                         | Shared or cyclic successors (dependencies, references)                          |

Fixed points seed a frontier beside the visited set, and each step expands only new nodes:

```csharp
using SuperLinq;

internal static class Traversals {
    public static Set<A> Closure<A>(Func<A, Set<A>> next, Set<A> seed)
        => SuperEnumerable.Generate((Seen: Set<A>(), Edge: seed), step => (step.Seen + step.Edge, step.Edge.Bind(next) - step.Seen - step.Edge))
            .First(static step => step.Edge.IsEmpty).Seen;
}
```

Graphs build once into a read-only graph a record holds, and cyclic graphs order through their condensation with each cycle as one component.

## [03]-[IMMUTABILITY]

Transitions take the old state and return its replacement, and immutability extends through every referenced value:
- Types are sealed records, classes, and unions, and a `struct` serves a native call, a package API, or a JIT-specialized generic kernel
- Constructors and factories enforce each invariant, and no invalid snapshot exists
- Record members returning their own record type are methods, as a generated `ToString` prints such a property inside itself without end
- `required` marks each member a caller states, and optional parts are `init` members or defaulted parameters in place of a positional `None`
- Mutable input collections copy at the boundary through `toSeq(...).Strict()`, and element types stay immutable
- `Lens<A, B>` with `lens(outer, inner)` updates a nested field in place of a chain of `with` expressions
- Mutable host options extending another copy it through the copy constructor and set the difference in an initializer (`new(source) { ... }`)

Collections follow their most frequent operation: `Seq<A>` for ordered reads, `Lst<A>` for indexed edits, `Map<K, V>` or `HashMap<K, V>` for keyed lookups successors update, `FrozenDictionary<K, V>` for a table built once and only read, `Set<A>` or `HashSet<A>` for uniqueness, and `Iterable<A>` for a lazy source.

## [04]-[RESULTS]

One result type serves one concern:

| [INDEX] | [TYPE]             | [CONCERN]                                     |
| :-----: | :----------------- | :-------------------------------------------- |
|  [01]   | `Option<A>`        | Absence without an `Error`                    |
|  [02]   | `Fin<A>`           | Expected failure, `Bind` stops, `Apply` joins |
|  [03]   | `Either<L, R>`     | Value of either type, neither an error        |
|  [04]   | `Validation<F, A>` | Failures of a monoid `F` other than `Error`   |
|  [05]   | `ChronicleT`       | Value beside non-fatal records                |
|  [06]   | `Try<A>`           | Synchronous exception capture, deferred       |
|  [07]   | `IO<A>`            | Side effects with a failure channel           |
|  [08]   | `Eff<RT, A>`       | Effects that read a capability                |

- Input boundaries select the type, and one named boundary converts it through the method naming the target (`ToFin`, `ToOption`, `ToSeq`)
- `Run` and `RunSafe` are host operations, and `Match`, `IfNone`, and `IfFail` end a result whose consumer needs the plain value
- Values and errors convert to `Fin<A>` implicitly, and `Pure(x)` and `Fail<Error>(e)` lift where no target type fixes the result
- Empty `Seq<A>` values are results, and `Option<Seq<A>>` exists where a consumer tells no collection from an empty one
- Operational failures stay errors, as `None` hides them from the consumer

### [04.1]-[COMPOSITION]

Step signatures and their dependence select the operator:

| [INDEX] | [SIGNATURE]                | [OPERATOR]                             | [BEHAVIOR]                                                  |
| :-----: | :------------------------- | :------------------------------------- | :---------------------------------------------------------- |
|  [01]   | `T -> R`                   | `Map`                                  | Transforms a present value and preserves the result type    |
|  [02]   | `T -> bool`                | `Filter` on `Option`, `guard` on `Fin` | Keeps a value only when it passes, `guard` names the error  |
|  [03]   | `T -> F<R>`                | `Bind`, one `from` per step in LINQ    | Continues with a dependent step, the first failure stops it |
|  [04]   | `(F<A>, F<B>)` independent | Tuple `Apply`, `f * fa * fb`           | Joins every error under `Fin`, overlaps under `IO`          |
|  [05]   | `Seq<A>` with `A -> F<B>`  | `Traverse`, `TraverseM`                | `Traverse` accumulates or overlaps, `TraverseM` stops first |

- Errors from one traversed element hold the element index
- Nested `Bind` calls become a query when an inner step reads the callback value, and an inner step reading nothing bound moves to the outer chain
- When overload resolution repeatedly binds a nested query or lambda (CS9236), move the per-item body to a method
- Names a query reads take no query keyword (`group`, `join`, `on`, `by`, `into`, `ascending`), which the query parses as its clause
- Final `from` clauses holding a pure value become `select <value>`, and a longer query keeps the `from` of its last effect
- Two-step queries whose `select` returns the second step are `first.Bind(second)`, effectful steps included
- Nested contexts (`IO<Option<A>>`) stay nested, and the consumer matches the inner `Option` once
- `a | b` returns its first success or last failure, and `a + b` its first success or every failure

```csharp
internal static class Workflow {
    public static Fin<Account> Debited(Account account, decimal amount)
        => from valid in Positive<decimal>.From(amount)
           let balance = account.Balance - valid.To()
           from _ in guard<Error>(balance >= account.Limit, () => new Rejected.Invalid<decimal>(balance))
           select account with { Balance = balance };
}
```

### [04.2]-[ERRORS]

Expected failures are cases of one error union per package rooted in `Expected`, and a generic case holds the rejected value under its own type. Each case states its message once, and `From` on a refined type decodes raw input through `DomainType<D, R>`:

```csharp
public abstract record Rejected(string Message, int Code) : Expected(Message, Code) {
    public sealed record Invalid<T>(T Value) : Rejected($"{Value} is invalid", 1_001);
    public sealed record Missing<T>(T Key) : Rejected($"{Key} is missing", 1_002);
}

[ValueObject<TypeParamRef1>(SkipFactoryMethods = true)]
public sealed partial class Positive<T> : DomainType<Positive<T>, T> where T : struct, INumber<T> {
    public static Fin<Positive<T>> From(T value) => guard<Error>(value > T.Zero, () => new Rejected.Invalid<T>(value)).ToFin().Map(_ => new Positive<T>(value));
    public T To() => _value;
}
```

- `guard<Error>(rule, () => error)` builds its error only for a failed rule, and `found.ToFin(error)` names a missing value
- Each case takes its own nonzero code, as `Is` and `Catch(int)` match errors by code
- `IsType<E>` and `Filter<E>` find typed errors inside `ManyErrors`, where a type pattern on the `Error` misses an accumulated failure
- `Errors.Cancelled`, `Errors.TimedOut`, `Errors.Closed`, and `Errors.ParseError` stand for those failures, a captured cancel or timeout included
- `IO.lift` and `Try.lift` capture exceptions through `Error.New`. Use `HasException<E>` to identify a retained exception
- Boundaries wrap a captured exception only to add a value it lacks (a path), through `Catch`, and keep the exception as its cause
- Host calls answering `bool`, `-1`, or `null` become `Fin` at the call, and a step the caller continues past keeps its error in the outcome
- Each answer converts by what the member's implementation means by it, as a setter can answer `false` after an append and `true` after a replace
- Messages print values through their formatter, and the command layer adds a remedy and localizes a caption once where it is declared

Use `dotnet:thinktecture` for value type validation.

### [04.3]-[UNIONS]

Each state a consumer inspects is one case holding only what that state proves, and a product of `bool` and `Option` fields multiplies states a sum would exclude:

```csharp
internal closed record Order {
    internal sealed record Draft(Id<Order> Id, Seq<(int Count, decimal Price)> Lines) : Order;
    internal sealed record Placed(Draft Cart, Instant At) : Order;

    public decimal Total
        => this switch {
            Draft { Lines: var lines } => lines.Sum(static line => line.Count * line.Price),
            Placed { Cart.Total: var total } => total,
        };
}
```

- States differing by a tag are one record keyed by a smart enum item, and types differing by a parameter are one generic (`Id<T>`)
- Special values of one formula are one record of its parameters, and a toggle repeated on every case is one wrapping case
- Alternatives among existing types are a `union` over those types, in place of a wrapper record per alternative
- Callers switch only where behavior depends on the case, and pass the union onward elsewhere
- Unions fit a growing set of operations, and abstract members fit a growing set of cases

### [04.4]-[ANTI_PATTERNS]

| [INDEX] | [WRONG_FORM]                                                             | [CORRECT_FORM]                                              |
| :-----: | :----------------------------------------------------------------------- | :---------------------------------------------------------- |
|  [01]   | `Match` in a pipeline or fold step unwraps a value the next step relifts | `Bind` the next step, `Map` and `MapFail` inside a fold     |
|  [02]   | `IfNone` with an arbitrary default hides absence                         | `ToFin` with an `Error`                                     |
|  [03]   | Matching on message text couples the consumer to prose                   | `IsType<E>` or `Filter<E>`                                  |
|  [04]   | `OptionT<IO, A>` or a match per step over an `Option` inside an effect   | `IO<Option<A>>` matched once by its consumer                |
|  [05]   | `Fin`, `Either<Error, A>`, `Validation`, or `Try` inside an effect       | `Expected` on `IO`, `ValidationT<Error, IO, A>` accumulates |
|  [06]   | `Run` in a pipeline, constructor, or pure member runs the effect early   | Keep the `IO` and `Bind`                                    |
|  [07]   | `Some` as a null guard                                                   | `Optional` at the null boundary                             |
|  [08]   | Result and error in separate fields or one fold state, `default` on fail | One result type, `FoldM` over a step returning it           |
|  [09]   | Fields present together or meaningful under one flag                     | One `Option` of a record or one union case                  |
|  [10]   | Union case that extends a sibling case                                   | Sibling cases with their own data                           |
|  [11]   | `from` chain or `ToValidation` round trip over independent checks        | Tuple `Apply` or `Traverse` over `Fin` checks               |
|  [12]   | `object?` subject or eager error argument                                | Generic error case under a lazy `guard`                     |
|  [13]   | Ternary or `if` on a comparison, or an `Epsilon` clamp hiding one        | Relational pattern arm, `guard`, or decision table          |
|  [14]   | Nested one-arm `x switch { var y => … }`, early `return` in a `Bind`     | Query `let` and `guard`                                     |
|  [15]   | DTO, options, or patch record restating an owner                         | Owner's converters, `with`, or a generated mapping          |
|  [16]   | Interface and class per strategy                                         | Smart enum item delegate                                    |
|  [17]   | Lambda mutating captured state                                           | `Fold` or `Scan` state, `Atom.Swap`                         |
|  [18]   | `option.Case is T held` reading an `Option` through `object?`            | `Filter`, `Map`, `IfNone`, or `Match` on the `Option`       |
|  [19]   | `Some(value).Filter(rule).Traverse(effect)` over a plain value           | `switch` binding the value, `IO.pure(unit)` in its last arm |

## [05]-[EFFECTS]

`IO<A>` describes a side effect with a failure channel, performs nothing until the host runs it, and holds a rejection as an `Expected` on that channel:
- `IO.lift` defers a thunk, and `IO.lift(Fin<A>)` puts an evaluated rejection on the channel
- `IO.liftAsync` adapts a task thunk, its `EnvIO` overload passes `env.Token`, and each operation waiting on I/O enters through it
- `iff(flag, then, else)` picks `then` or `else`, and `when` and `unless` run one effect or none, each flag a `bool` or an effect returning one
- `ma >> f` binds, `ma >> mb` sequences, and `+ma` narrows `K<F, A>` to its concrete type

Hosts run `IO` once with `RunSafe()` and classify failures by `IsExpected`. Cancellation of the `EnvIO` token can throw `OperationCanceledException` even under `RunSafe`.

```csharp
internal static class Host {
    public static int Exit(IO<Unit> handler)
        => handler.RunSafe().Match(
            Succ: static _ => 0,
            Fail: static error => error.IsExpected ? 4 : 1);
}
```

### [05.1]-[DEPENDENCIES]

Consumers receive the narrowest dependency they read: a value for a stable snapshot, an `IO<A>` for an operation run on demand, one record of `Func` and `IO` fields for a workflow, a runtime `RT` behind `Has<Eff<RT>, T>` for capabilities many workflows share, and one interface for a seam each platform implements in full:

```csharp
internal sealed record Fulfilment(Func<Id<Order>, IO<Option<Order.Draft>>> Draft, Func<Order, IO<Unit>> Save, IO<Instant> Now) {
    public IO<Order.Placed> Place(Id<Order> id)
        => from found in Draft(id)
           from draft in IO.lift(found.ToFin(new Rejected.Missing<Id<Order>>(id)))
           from now in Now
           let placed = new Order.Placed(draft, now)
           from _ in Save(placed).Retry(Schedule.exponential(TimeSpan.FromMilliseconds(50)) | Schedule.recurs(3))
           select placed;
}
```

- Composition roots alone name `TimeProvider.System`, and fill clock fields from it (`IO.lift(time.GetCurrentInstant)`)
- Elapsed time comes from `GetTimestamp()` and `GetElapsedTime(start).ToDuration()`, each read inside its consuming `IO`
- `Duration` is the one time type model fields hold, and a `TimeSpan`, tick, or second count appears only at an API taking one
- Hosts log through `ILogger` with `[LoggerMessage]` members from one `LoggerFactory` per session
- `use` pairs acquisition with a synchronous release, as `Bracket()` blocks on each release, and a commit follows successful work outside release

### [05.2]-[POLICIES]

Failure policies are distinct operations the application composes around a library's result:
- Fallback runs a lower-priority effect when the preferred one fails, `primary | secondary`, or `primary | @catch(predicate, f)` for one error class
- Retry reruns a transient failure on a schedule, `Retry(Schedule.exponential(delay) | Schedule.recurs(attempts))`
- Recovery maps a final error to a value at the host, `IfFail` on the `Fin<A>`

Keep state unshared, and when one logical value must be shared, serialize its changes:
- `Atom<A>` replaces the value with compare-and-swap
- `AtomHashMap<K, V>` holds a registry with `FindOrAdd`
- `Ref<A>` under `atomic` commits coordinated updates
- `Conduit` reduced under `Fork` serializes commands as an agent
- Conflicts rerun the update function, the function stays free of effects

Delivery shape selects the construct:
- `Source<A>` fits values that arrive over time, logic across events or sources (sequences, transitions, windows), and one-way dataflow
- Independent events take a callback or an `IO<A>`, request-response work stays out of a stream
- Coordination that needs explicit queues and exact sequencing takes a `Conduit` as the queue or `Pipes` as the pipeline

## [06]-[NUMERICS]

Numeric facts come from the package that states them. Per-sample passes read spans and SIMD lanes alone, with `Matrix<double>`, quantities, and `BigInteger` outside the pass:
- Roots, quadrature, splines, fits, quantiles, factorizations, and antiderivatives are package members
- `TryFindRoot` receives a signed margin, bracket, caller accuracy, and iteration limit, a missed root stays a typed failure
- Per-sample passes prepare native transforms once, bulk kernels or runtime-supported vectors consume allocation-free samples
- Conversions every pass needs (a host buffer's 2D view, a matrix to lanes) sit once at the type that owns them
- Exact integer-plus-fraction arithmetic on a hot path is fixed-point on `long` or `Int128`, a shift for the cell and a mask for the local part
- `Length` and `Angle` name parameters, bounds, and presentation units, a `float` holds samples and a host unit scale enters once at the boundary
- Pure geometry takes package value types, a host frame enters where a result lowers to a host type, one extension family converts between them

| [INDEX] | [FACT]         | [MEMBER]                             |
| :-----: | :------------- | :----------------------------------- |
|  [01]   | Scalar root    | `Bisection.TryFindRoot`              |
|  [02]   | Quadrature     | `Integrate.GaussKronrod`             |
|  [03]   | Spline         | `CubicSpline.InterpolatePchipSorted` |
|  [04]   | Fit            | `Fit.Polynomial`                     |
|  [05]   | Quantile       | `SortedArrayStatistics.Quantile`     |
|  [06]   | Factorization  | `Matrix<double>.Svd`                 |
|  [07]   | Antiderivative | `Polynomial.Integrate`               |

- Use `dotnet:dotnet-memory` for spans, pooled buffers, 2D views, parallel passes, and span kernels
- Use `dotnet:dotnet-ui` for drawn surfaces, shaped text, vector art, color, and host controls
