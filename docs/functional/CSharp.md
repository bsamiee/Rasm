# [CSHARP]

Functional, expression-oriented C# over LanguageExt, Thinktecture, Mapperly, and SuperLinq, from declared shapes to derived code.

## [01]-[SHAPES]

Each concept has one owner type, a closed sum of its states over refined fields, and every other shape derives from it:
- Name types that enforce an invariant, identify a case, or give fields stable public meaning. Use tuples for local intermediate values
- Structs serve a native layout, a package contract, or a kernel the JIT specializes, and every other type is a sealed record, class, or union
- Derive codecs from the declaring type. Keep a separate representation when another system owns the schema or missing fields change update behavior
- Siblings differing by a type become one generic (`Id<T>` never reads `T`), by payload one sum of cases, and by data one smart enum table
- `DomainType<D, R>` gives each refinement a static `From` decoder and a `To` projection, so generic code decodes through `D.From` and no caller casts
- Seal terminal cases and match each case explicitly so a new case is visible to every consumer with case-dependent behavior
- Decode the default state of a struct at the boundary. Arrays, generic buffers, and deserialization can produce it without a constructor call
- Use a typed non-boxing access pattern for value cases when profiling identifies boxing. Keep the default and normal access patterns consistent
- Choose wire tags from the data contract. A property name that disambiguates object cases can become optional or overlap after a schema change
- Products multiply states where sums add them (`bool` beside `T?` holds 4), so each state holds only what it proves (`Placed` holds its `Draft`)
- `Option<bool>` standing for leave, enable, or disable is a choice an enum or union names, and one `None` never stands for 2 reasons

```csharp
public sealed record Id<T>(Guid Value);
[ValueObject<TypeParamRef1>(SkipFactoryMethods = true)]
public sealed partial class Positive<T> : DomainType<Positive<T>, T> where T : struct, INumber<T> {
    public static Fin<Positive<T>> From(T value) => guard<Error>(value > T.Zero, () => new Rejected.Invalid<T>(value)).ToFin().Map(_ => new Positive<T>(value));
    public T To() => _value;
}
public closed record Order {
    public sealed record Draft(Id<Order> Id, Seq<(Positive<int> Count, Positive<decimal> Price)> Lines) : Order;
    public sealed record Placed(Draft Cart, DateTimeOffset At) : Order;
    public decimal Total
        => this switch {
            Draft { Lines: var lines } => lines.Sum(static line => line.Count.To() * line.Price.To()),
            Placed { Cart.Total: var total } => total,
        };
}
```

## [02]-[FUNCTIONS]

Parameters run from configuration to policy to data, so one body serves partial application, pipelines, and every container:
- `par` fixes leading arguments, `curry` splits arity, and a data-last `Func` field passes point-free (`orders.Map(Retail)`) where method groups fail
- `union Due(DateTimeOffset, TimeSpan)` replaces an overload or wrapper case per input type: one parameter converting from each, matched exhaustively
- Extension blocks add properties, operators, and static factories to types another library declares (`Func<T, bool>`), never to an owned type
- Owned enums are the exception: they declare no members, so their operations sit in an `extension(<enum>)` block beside them
- `INumber<T>` replaces an overload per numeric type, `params ReadOnlySpan<T>` one per arity, and `Monad<M>, Fallible<M>` one per container
- `K<F, A>` operators: `f * fa * fb` applies a lambda by its natural type, `ma >> f` binds, `ma >> mb` sequences, and `+ma` narrows to `F<A>`
- Same-typed parameters take distinct refined types so swapped calls fail to compile, each decoded where read (`Table.Validated(raw).Bind(Uploaded)`)

```csharp
public union Due(DateTimeOffset, TimeSpan) {
    public Fin<DateTimeOffset> From(DateTimeOffset now) => this switch {
        DateTimeOffset at => at,
        TimeSpan span => Try.lift(() => now + span).Run(),
        null => new Rejected.Invalid<Due>(this),
    };
}
public static class Orders {
    public static readonly Func<Tier, decimal, Order, decimal> Quote = static (tier, tax, order) => order.Total * (1m - tier.Rate) * (1m + tax);
    public static readonly Func<Order, decimal> Retail = par(Quote, Tier.Basic, 0.2m);
    public static Fin<Order.Placed> Place(Order.Draft draft, Due due, DateTimeOffset now)
        => from _ in guard<Error>(!draft.Lines.IsEmpty, () => new Rejected.Invalid<Order.Draft>(draft)).ToFin()
           from at in due.From(now)
           select new Order.Placed(draft, at);
}
```

## [03]-[BRANCHING]

Bodies are single expressions, and each choice is a checked case, table row, composed predicate, or item delegate:
- Expression bodies join their signature where both fit one line of `max_line_length`, else `=>` starts the next line, one indent in
- Tuple switches are decision tables keyed by every condition the branch tests, a subsumed row failing (CS8510) and an uncovered one warning (CS8509)
- Values every row reads bind ahead of the table, a host call one row needs sits in its `when`, and a step after the `switch` applies what rows share
- Predicates compose as values under extension operators (`Large & not(Late)`), and `(When, Then)` rows read by `Find` replace first-match chains
- Strategy interfaces and overrides per case become an item delegate (`tier.Shipping(weight)`) or one generated `Switch` on the base
- Options of one host call keep the host's type, name, and default as `init` members of the request record describing that call
- Flags one member reads stay `bool`, and a smart enum item or union case holds a choice members share or a caller stores
- Comparisons become relational, property, and list patterns (`> 0d and < double.PositiveInfinity` also rejects NaN, `{ IsEmpty: true }` over `when`)
- Divisors that can be zero take their own arm (`total switch { > 0d => part / total, _ => 0d }`) in place of a clamp to `double.Epsilon`
- Held values choose through `Option` combinators (`held.Filter(rule).IfNone(() => Built())`)
- `Option.Traverse` runs an effect over a given `Option` and `Option.Fold(value, step)` applies an optional step, where `Match` relifts `None` by hand
- Effects gated by the shape of a plain value are arms of one `switch` (`size switch { { Width: > 0 } held => Drawn(held), _ => IO.pure(unit) }`)
- Preconditions are lazy `guard<Error>(rule, () => error)` clauses, `iff(flag, a, b)` picks between effects, and `when` and `unless` run one or none
- Flag pairs nest `iff` inside `when` (`when(changed, iff(on, start, stop))`) in place of a table whose rows return `IO.pure(unit)`
- Host predicates with `out` results chain under `&&`, `is var x` names each value between them, and one conditional states result and fallback
- Rewriting and lowering one union is one `Switch` returning `Either<T, R>`, where `Left` holds a rewritten case its caller lowers again

```csharp
public static class Predicates {
    extension<T>(Func<T, bool>) {
        public static Func<T, bool> operator &(Func<T, bool> left, Func<T, bool> right) => value => left(value) && right(value);
    }
}
[SmartEnum]
public sealed partial class Tier {
    public static readonly Tier Basic = new(0m, static weight => weight * 2m);
    public static readonly Tier Gold = new(0.05m, static _ => 0m);
    private static readonly Func<Order, bool> Large = static order => order.Total > 500m;
    private static readonly Func<Order, bool> Late = static order => order is Order.Placed { At.Hour: >= 17 };
    private static readonly Seq<(Func<Order, bool> When, Tier Then)> Routes = [(Large & not(Late), Gold), (Large, Basic)];
    public decimal Rate { get; }
    [UseDelegateFromConstructor]
    public partial decimal Shipping(decimal weight);
    public static Option<Tier> Routed(Order order) => Routes.Find(route => route.When(order)).Map(static route => route.Then);
    public decimal Fee(Order order)
        => (order, Rate) switch {
            (Order.Draft, _) => 0m,
            (Order.Placed { At.DayOfWeek: DayOfWeek.Saturday or DayOfWeek.Sunday }, > 0m) => order.Total * Rate,
            (Order.Placed, _) => Shipping(order.Total),
        };
}
```

## [04]-[ITERATION]

Iteration is a named traversal taking its seed, step, and stop condition as arguments, and laziness supplies the early exit:
- `Try.lift` captures a throwing call, and `use` under `Bracket()` scopes a resource whose release finishes synchronously, as scope end blocks on it
- Counters are `Enumerable.Sequence` or `InfiniteSequence(0, 1).TakeWhile(rule)`
- Values read twice in a sequence take their own `Map` stage, a query `let` binds each further one, and a plain value is a local in a block body
- `switch` arms in `SelectMany` yield rows of every case, `_ => []` for none
- `Fold` on a recursive union of bounded depth is its catamorphism, a stack frame per level, and each result (`Value`, `Depth`) is one algebra
- C# guarantees no tail call. For unbounded recursion, defer calls and continuations with `Trampoline.More` or use `Monad.recur` for effects
- Fixed points seed a frontier beside the visited set in a lazy `Generate`, each step expands only new nodes, and `First` ends at an empty frontier
- `FoldWhile` and `FoldUntil` test `(State, Value)` before each step, and `TakeUntil` keeps the element ending it
- `FoldM` over a step returning `Fin` stops at the first failure, so its state holds no error field
- Sequence dependent effects with `FoldM`. Collect results only when the caller consumes them, and keep provider queries deferred through projection
- When overload resolution repeatedly binds a nested query or lambda (CS9236), move the per-item body to a method
- `ScanBy`, `AggregateBy`, `CountBy`, and `Index()` replace accumulators, `Zip(Tail, f)` and `Segment` read pairs and runs, `TraverseDepthFirst` trees
- Pair items and running totals in a single `Scan` state. Zipping a sequence with its scan uses two enumerators and can repeat effects or provider work
- Callers holding a derived value pass it to the function taking it, so each traversal runs once per result

```csharp
public closed record Expr {
    public sealed record Num(decimal Amount) : Expr;
    public sealed record Add(Expr Left, Expr Right) : Expr;
    public R Fold<R>(Func<decimal, R> num, Func<R, R, R> add)
        => this switch {
            Num { Amount: var amount } => num(amount),
            Add { Left: var left, Right: var right } => add(left.Fold(num, add), right.Fold(num, add)),
        };
    public decimal Value => Fold(static amount => amount, static (left, right) => left + right);
    public int Depth => Fold(static _ => 1, static (left, right) => 1 + int.Max(left, right));
}
public static class Traversals {
    public static Set<A> Closure<A>(Set<A> seed, Func<A, Set<A>> next)
        => SuperEnumerable.Generate((Seen: Set<A>(), Edge: seed), step => (step.Seen + step.Edge, step.Edge.Bind(next) - step.Seen - step.Edge))
            .First(static step => step.Edge.IsEmpty).Seen;
}
```

## [05]-[FAILURE]

Expected failures are cases of one error union rooted in `Expected`, and each composition step picks short-circuit or accumulation:
- Combine independent checks under an accumulating applicative. Use a monadic bind when the next check needs the successful value
- `a | b` returns its first success or last failure, `a + b` its first success or every failure, and `@catch(predicate, f)` recovers one class
- `IsType<E>` and `Filter<E>` find typed leaves inside `ManyErrors`, where a type pattern on the `Error` misses every accumulated failure
- `ChronicleT<Ch, M, A>` keeps a value beside non-fatal records: `dictate` adds a record, `confess` ends the run, and `condemn` fails on any record
- Generic cases of a `closed` base must use their type parameter in the base (CS9383), so an error union with generic cases stays `abstract`
- `Try.lift` and `IO.lift` capture exceptions through `Error.New`, and the host distinguishes expected failures from defects with `IsExpected`

```csharp
public abstract record Rejected(string Message) : Expected(Message, 1_001) {
    public sealed record Invalid<T>(T Value) : Rejected($"{Value} is invalid");
    public sealed record Missing<T>(Id<T> Id) : Rejected($"{Id} is missing");
}
public static class Checkout {
    public static Fin<Seq<(Positive<int> Count, Positive<decimal> Price)>> Lines(Seq<(int Count, decimal Price)> rows)
        => rows.Traverse(static row => (Positive<int>.From(row.Count), Positive<decimal>.From(row.Price)).Apply(static (count, price) => (count, price)))
            .As();
}
```

## [06]-[EFFECTS]

Pure functions decide, `IO` and `Eff` describe, dependencies arrive as values, and the host runs each effect once:
- One record of `Func` and `IO` fields (`Now` in place of `TimeProvider`) holds what its member workflow reads, `Has<Eff<RT>, T>` serves many readers
- Use applicative composition for independent effects and bind for dependencies. Decide ordering and concurrency from the chosen interpreter
- `Atom.Swap` and `atomic` over `Ref` rerun their update after a conflicting write, so each update stays pure
- Execute host effects on their owning dispatcher or transaction. Publish an update only when its source revision is still current
- Give independent effects a degree of parallelism derived from the resource. Pass cancellation through to the operation that can stop it
- Retry a write when its operation is idempotent or its commit has failed conclusively. Preserve the same operation identity across attempts
- `memo` holds results weakly and a collection empties it, so it removes repeats inside one computation, and a result kept longer has an owner

```csharp
public sealed record Fulfilment(Func<Id<Order>, IO<Option<Order.Draft>>> Draft, Func<Order.Placed, IO<Unit>> Commit, IO<DateTimeOffset> Now) {
    public IO<Order.Placed> Place(Id<Order> id, Due due)
        => from found in Draft(id)
           from draft in IO.lift(found.ToFin(new Rejected.Missing<Order>(id)))
           from now in Now
           from placed in IO.lift(Orders.Place(draft, due, now))
           from _ in Commit(placed)
           select placed;
}
```

## [07]-[DENSITY]

N near-identical declarations collapse into one table, one generic body, one wrapping case, or one generator:
- Fields per enum member become one `Enum.GetValues<E>()` table, smart enum `Items` derive lookups, and combined items derive from their parts
- Toggles on every case become one wrapping case, a field every case repeats an abstract `{ get; init; }` property, and one every arm sets a `with`
- Kernels per operation become one generic body: `TensorPrimitives` over spans, or a `static abstract` call the JIT specializes per `struct` argument
- Mapperly derives each mapping into a schema another system owns (`OrderMessage`), and one generic user mapping converts a whole refinement family
- `[GeneratedRegex]` and Parsec combinators (`chainl1` for left-associative operators) replace hand-written scanners and parsers
- Collection expression arguments (`[with(comparer), ..items]`) build a configured collection in one expression

```csharp
public closed record Transform {
    public sealed record Gamma(double Exponent) : Transform;
    public sealed record Invert(Transform Of) : Transform;
    public Transform Inverted() => this switch { Invert invert => invert.Of, Gamma => new Invert(this) };
    public double Apply(double x) => this switch { Gamma gamma => double.Pow(x, gamma.Exponent), Invert invert => 1d - invert.Of.Apply(x) };
}
[Mapper(RequiredMappingStrategy = RequiredMappingStrategy.Target)]
public static partial class Wire {
    public static partial OrderMessage ToMessage(this Order.Draft draft);
    private static Guid Key<T>(Id<T> id) => id.Value;
    private static T Value<T>(Positive<T> value) where T : struct, INumber<T> => value.To();
}
```

## [08]-[SMELLS]

Each smell sits beside its rebuild:

| [INDEX] | [SMELL]                                                                  | [REBUILD]                                                   |
| :-----: | :----------------------------------------------------------------------- | :---------------------------------------------------------- |
|  [01]   | Static class of unrelated members, static fed its one caller's fields    | Each member on the type whose state it reads                |
|  [02]   | One-arm `x switch { var y => … }`, `from y in Some(x)`                   | Own `Map` stage, query `let`, or local in a block body      |
|  [03]   | Declared `out`, sentinel, `object?`, `ValueUnsafe`, `Match` per overload | `Option` or tuple, typed subject, host sentinel at lowering |
|  [04]   | Lambda mutating captured state, `ConcurrentDictionary` as a set          | `Fold` or `Scan` state, `Atom<HashSet<K>>.Swap`             |
|  [05]   | `Fold` or `Range(0, n).Iter` restating a named operation                 | `Sum(selector)`, `Max(seed)`, `string.Join`, `Exists`       |
|  [06]   | `Filter` discarding a finished `Traverse`                                | `switch` arms ahead of the traversal                        |
|  [07]   | Lookup by reference of a record copied through `with`                    | Property holding the original, passed to each copy          |
|  [08]   | `option.Case is T held` reading an `Option` through `object?`            | `Filter`, `Map`, `IfNone`, or `Match` on the `Option`       |
|  [09]   | Two-step query whose `select` returns its second `from`                  | `first.Bind(second)`                                        |
|  [10]   | `is` or `as` test over a generated union choosing a value                | Generated `Switch`, `SwitchPartially` for one case          |
|  [11]   | `ignore(c ? run() : unit)`, `Some(x).Filter(rule).Iter(run)`             | `when(c, run)`, or an effect the function returns           |
|  [12]   | Early `return` in `Bind`, thunk lifting a `Fin` in a later `from`        | `guard`, `IO.lift(fin)`                                     |
