# [CSHARP]

Functional, expression-oriented C# over LanguageExt, Thinktecture, SuperLinq, and Mapperly: shapes, signatures, decisions, traversals, failures, effects, and derivation.

## [01]-[SHAPES]

Each concept has one owner type, a closed sum of its states over refined fields, and every other shape derives from it:
- Types exist for an invariant a factory enforces, a case consumers match, or owned operations, and any other product is a tuple under a `using` alias
- One generic replaces thin siblings: `Id<T>` never reads `T` and keys every entity, `Positive<T>` over `INumber<T>` refines every positive measure
- `closed` bases refuse cases from other assemblies, so a `switch` naming every case needs no discard and a new case reports CS8509 where unhandled
- Products multiply states where sums add them (`bool` beside `T?` holds 4), so each state holds only what it proves (`Placed` holds its `Draft`)
- Records print every public property, so a member returning its own type is a method, as a property recurses through `PrintMembers` without end

```csharp
global using Line = (Positive<int> Count, Positive<decimal> Price);

public readonly record struct Id<T>(Guid Value);
[ValueObject<TypeParamRef1>(SkipFactoryMethods = true)]
public sealed partial class Positive<T> where T : struct, INumber<T> {
    public static Fin<Positive<T>> Validated(T value) =>
        guard<Error>(value > T.Zero, new Rejected.Invalid<T>(value)).ToFin().Map(_ => new Positive<T>(value));
}
public closed record Order {
    public sealed record Draft(Id<Order> Id, Seq<Line> Lines) : Order;
    public sealed record Placed(Draft Cart, DateTimeOffset At) : Order;
    public decimal Total => this switch {
        Draft { Lines: var lines } => lines.Fold(0m, static (sum, line) => sum + ((int)line.Count * (decimal)line.Price)),
        Placed { Cart: var cart } => cart.Total,
    };
}
```

## [02]-[FUNCTIONS]

Parameters run from configuration to policy to data, so one body serves partial application, pipelines, and every container:
- `par` fixes leading arguments, `curry` splits arity, and a data-last `Func` field passes point-free (`orders.Map(Retail)`) where method groups fail
- `union Due(DateTimeOffset, TimeSpan)` replaces an overload per input type: one struct parameter converting from each case, matched exhaustively
- `extension(Order)` adds static factories (`Order.Start(id)`), and `extension(Due due)` members also compile to static `Pricing.From(due, now)`
- `INumber<T>` replaces an overload per numeric type, `params ReadOnlySpan<T>` one per arity, and `Monad<M>, Fallible<M>` one per container
- `K<F, A>` operators: `f * fa * fb` applies a lambda by its natural type, `ma >> f` binds, `ma >> mb` sequences, and `+ma` narrows to `F<A>`
- Parameters past 3, or 2 of one type, group into records per concern, and returns stay total (`Fin`, `Option`, tuple, `Unit`), never `out`

```csharp
public union Due(DateTimeOffset, TimeSpan);
public static class Pricing {
    public static readonly Func<Tier, decimal, Order, decimal> Quote = static (tier, tax, order) => order.Total * (1m - tier.Rate) * (1m + tax);
    public static readonly Func<Order, decimal> Retail = par(Quote, Tier.Basic, 0.2m);
    extension(Due due) {
        public DateTimeOffset From(DateTimeOffset now) => due switch { DateTimeOffset at => at, TimeSpan span => now + span };
    }
    public static K<M, Order.Placed> Place<M>(Order.Draft draft, Due due, DateTimeOffset now) where M : Monad<M>, Fallible<M> =>
        guard<Error>(!draft.Lines.IsEmpty, new Rejected.Invalid<Order.Draft>(draft)).Bind(_ => M.Pure(new Order.Placed(draft, due.From(now))));
}
```

## [03]-[BRANCHING]

Each `if` becomes a case the compiler checks, a table row, a composed predicate, or a delegate an item holds:
- Tuple switches are decision tables reporting each uncovered combination, and `(When, Then)` rows read by `Find` replace first-match chains
- Extension operators on `Func<T, bool>` make predicates an algebra (`Large & !Late`), composed as values before any input exists
- Flag parameters become an item, delegate, or case (`tier.Shipping(weight)`), generated `Switch(state, …)` arms stay `static`, and `Map` takes values
- Comparisons become relational and property patterns (`At.Hour: >= 17`), and absence becomes `Option` combinators (`Filter`, `Map`, `IfNone`)
- Preconditions are `guard<Error>(rule, error)` bound into any `Fallible` monad, and `Monad.iff` picks one of 2 effects from an effectful `bool`

```csharp
[SmartEnum]
public sealed partial class Tier {
    public static readonly Tier Basic = new(0m, static weight => weight * 2m);
    public static readonly Tier Gold = new(0.05m, static _ => 0m);
    public decimal Rate { get; }
    [UseDelegateFromConstructor]
    public partial decimal Shipping(decimal weight);
}
public static class Routing {
    extension<T>(Func<T, bool>) {
        public static Func<T, bool> operator &(Func<T, bool> left, Func<T, bool> right) => value => left(value) && right(value);
        public static Func<T, bool> operator !(Func<T, bool> rule) => value => !rule(value);
    }
    private static readonly Func<Order, bool> Large = static order => order.Total > 500m;
    private static readonly Func<Order, bool> Late = static order => order is Order.Placed { At.Hour: >= 17 };
    private static readonly Seq<(Func<Order, bool> When, Tier Then)> Routes = [(Large & !Late, Tier.Gold), (Large, Tier.Basic)];
    public static Option<Tier> Routed(Order order) => Routes.Find(route => route.When(order)).Map(static route => route.Then);
    public static decimal Fee(Order order, Tier tier) => (order, tier.Rate) switch {
        (Order.Draft, _) => 0m,
        (Order.Placed { At.DayOfWeek: DayOfWeek.Saturday or DayOfWeek.Sunday }, > 0m) => order.Total * tier.Rate,
        (Order.Placed, _) => tier.Shipping(order.Total),
    };
}
```

## [04]-[ITERATION]

Each loop is a named traversal taking its seed, step, and stop condition as arguments, and laziness supplies the early exit:
- `Fold` on a recursive union is its catamorphism: recursion lives once, and each result (`Value`, `Depth`) is one algebra of per-case functions
- `Generate` and `Enumerable.InfiniteSequence` yield lazily until `First` ends them, and `List.unfold` threads state until its step returns `None`
- Fixed points seed a frontier beside the visited set, so each step expands only new nodes and the walk ends when the frontier empties
- `FoldWhile` and `FoldUntil` test `(State, Value)` before each step, `FoldM` stops at the first failure, and `TakeUntil` keeps the element ending it
- `ScanBy`, `AggregateBy`, `CountBy`, and `Index()` replace accumulators, `Lag` and `Segment` read neighbors, and `TraverseDepthFirst` walks trees

```csharp
public closed record Expr {
    public sealed record Num(decimal Amount) : Expr;
    public sealed record Add(Expr Left, Expr Right) : Expr;
    public R Fold<R>(Func<decimal, R> num, Func<R, R, R> add) => this switch {
        Num { Amount: var amount } => num(amount),
        Add { Left: var left, Right: var right } => add(left.Fold(num, add), right.Fold(num, add)),
    };
    public decimal Value => Fold(static amount => amount, static (left, right) => left + right);
    public int Depth => Fold(static _ => 1, static (left, right) => 1 + int.Max(left, right));
}
public static class Traversals {
    public static Set<A> Closure<A>(Set<A> seed, Func<A, Set<A>> next) =>
        SuperEnumerable.Generate((Seen: Set<A>(), Edge: seed), step => (step.Seen + step.Edge, step.Edge.Bind(next) - step.Seen - step.Edge))
            .First(static step => step.Edge.IsEmpty).Seen;
}
```

## [05]-[FAILURE]

Expected failures are cases of one error union rooted in `Expected`, and each composition step picks short-circuit or accumulation:
- Tuple `Apply`, `*`, and `Traverse` join every error into `ManyErrors`, `>>` and `TraverseM` stop at the first, `Validation<F, A>` takes any monoid
- `a | b` returns its first success or last failure, `a + b` its first success or every failure, and `@catch(predicate, f)` recovers one class
- `MapFail` adds context, `BindFail` lets recovery fail, `Partition` splits failures from successes, and `IsType<E>` reaches leaves of `ManyErrors`
- `ChronicleT<Ch, M, A>` holds a value beside non-fatal records: `Dictate` adds, `Confess` ends, `Memento` recovers, and `Condemn` fails on any record
- Generic cases of a `closed` base must use their type parameter in the base (CS9383), so an error union with generic cases stays `abstract`
- `IO.lift` and `Try.lift` wrap one throwing call as `Exceptional`, and the host splits defects from `Expected` once through `IsExpected`

```csharp
public abstract record Rejected(string Message) : Expected(Message, 1_001) {
    public sealed record Invalid<T>(T Value) : Rejected($"{Value} is invalid");
    public sealed record Missing<T>(Id<T> Id) : Rejected($"{Id} is missing");
}
public static class Checkout {
    public static Fin<Line> Parsed((int Count, decimal Price) raw) =>
        (Positive<int>.Validated(raw.Count), Positive<decimal>.Validated(raw.Price)).Apply(static (count, price) => (count, price)).As();
    public static Fin<Seq<Line>> Lines(Seq<(int Count, decimal Price)> raw) => raw.Traverse(Parsed).As();
}
```

## [06]-[EFFECTS]

Pure functions decide, `IO` and `Eff` describe, dependencies arrive as values, and the host runs each effect once:
- One record of `Func` and `IO` fields (`Now` in place of `TimeProvider`) holds what its member workflow reads, `Has<Eff<RT>, T>` serves many readers
- `Traverse`, tuple `Apply`, and `*` start every `IO.liftAsync` effect before awaiting any, while `from`, `>>`, and `TraverseM` run in order
- Schedule `|` takes each shorter delay and `&` each longer one, `use` under `Bracket()` releases on both paths, and `Atom.Swap` reruns a pure update
- `Fork` returns `Await` and `Cancel`, `Monad.recur` loops an effect in constant stack, and `Source<A>` streams values arriving over time

```csharp
public sealed record Fulfilment(Func<Id<Order>, IO<Option<Order.Draft>>> Draft, Func<Order, IO<Unit>> Save, IO<DateTimeOffset> Now) {
    public IO<Order.Placed> Place(Id<Order> id, Due due) =>
        from found in Draft(id)
        from draft in IO.lift(found.ToFin(new Rejected.Missing<Order>(id)))
        from now in Now
        from placed in Pricing.Place<IO>(draft, due, now).As()
        from _ in Save(placed).Retry(Schedule.exponential(TimeSpan.FromMilliseconds(50)) | Schedule.recurs(3))
        select placed;
}
```

## [07]-[DENSITY]

N near-identical declarations collapse into one table, one generic body, one wrapping case, or one generator:
- Fields per enum member become one `Enum.GetValues<E>()` table, and smart enum `Items` derive every menu, list, and lookup
- Flags and toggles repeated on every case become one wrapping case, and `Inverted()` on an `Invert` returns its inner case
- Kernels per operation become one generic body: `TensorPrimitives` over spans, or a `static abstract` call the JIT specializes per `struct` argument
- Mapperly maps refined fields through private conversions (`Id<Item> -> Guid`), and Parsec `chainl1` and `[GeneratedRegex]` replace hand parsers
- Collection expression arguments (`[with(comparer), ..items]`) replace a constructor call followed by `Add` statements

```csharp
public closed record Transform {
    public sealed record Gamma(double Exponent) : Transform;
    public sealed record Invert(Transform Of) : Transform;
    public Transform Inverted() => this switch { Invert invert => invert.Of, _ => new Invert(this) };
    public double Apply(double x) => this switch { Gamma gamma => double.Pow(x, gamma.Exponent), Invert invert => 1d - invert.Of.Apply(x) };
}
public static class Derived {
    public static readonly FrozenDictionary<decimal, Tier> ByRate = Tier.Items.ToFrozenDictionary(static tier => tier.Rate);
    public static T Sum<T>(params ReadOnlySpan<T> values) where T : INumber<T> => TensorPrimitives.Sum(values);
}
```

## [08]-[SMELLS]

Each smell sits beside its rebuild:

| [INDEX] | [SMELL]                                                          | [REBUILD]                                                         |
| :-----: | :--------------------------------------------------------------- | :---------------------------------------------------------------- |
|  [01]   | One id struct or value object per entity or numeric rule         | `Id<T>` over a phantom parameter, `Positive<T>` over `INumber<T>` |
|  [02]   | Record with no invariant, case, or member (DTO mirror, line)     | Named tuple under a `using` alias                                 |
|  [03]   | Wrapper record per alternative of an existing type               | `union` over the existing types                                   |
|  [04]   | Interface and class per strategy, or `bool` flag parameter       | Smart enum item delegate, union case argument                     |
|  [05]   | Positional record of many `string` and number parameters         | Refined value objects grouped per concern                         |
|  [06]   | Ternary or `if` on a comparison choosing a value                 | Relational pattern, `guard`, decision table                       |
|  [07]   | `Fold(Fail, (held, f) => held.BindFail(…))` for a first success  | `a \| b \| c`, or `+` to keep every error                         |
|  [08]   | Nested one-arm `x switch { var y => … }`, early `return` in Bind | Query `let` and `guard` clauses                                   |
|  [09]   | `out` parameter, `object?` subject, or `ValueUnsafe`             | `Option` or tuple return, typed subject                           |
|  [10]   | Lambda mutating captured state, `ConcurrentDictionary` as a set  | `Fold` or `Scan` state, `Atom<HashSet<K>>.Swap`                   |
|  [11]   | `if` with effects inside `Iter`, `try` and `finally` in `Bind`   | `Filter` then `Iter`, `use` under `Bracket()`                     |
|  [12]   | Index loop with a manual accumulator over a span                 | `TensorPrimitives` call, `Span2D<T>` rows in a span kernel        |
