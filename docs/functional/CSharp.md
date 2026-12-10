# [CSHARP]

Functional, expression-oriented C# over LanguageExt, Thinktecture, Mapperly, and SuperLinq, from declared shapes to derived code.

## [01]-[SHAPES]

Each concept has one owner type, a closed sum of its states over refined fields, and every other shape derives from it:
- Types exist only for an enforced invariant, a matched case, or owned operations, so a type read once or a record carrying only arguments is a tuple
- Mirrors of an owner (DTO, Raw, Input, Patch, Options) go, as the owner binds through its generated converters and `with` states each patch
- Siblings differing by a type become one generic (`Id<T>` never reads `T`), by payload one sum of cases, and by data one smart enum table
- `DomainType<D, R>` gives each refinement a static `From` decoder and a `To` projection, so generic code decodes through `D.From` and no caller casts
- `closed` bases refuse cases from other assemblies, so a `switch` naming every case needs no discard and a new case reports CS8509 where unhandled
- Products multiply states where sums add them (`bool` beside `T?` holds 4), so each state holds only what it proves (`Placed` holds its `Draft`)

```csharp
public readonly record struct Id<T>(Guid Value);
[ValueObject<TypeParamRef1>(SkipFactoryMethods = true)]
public sealed partial class Positive<T> : DomainType<Positive<T>, T> where T : struct, INumber<T> {
    public static Fin<Positive<T>> From(T value) =>
        guard<Error>(value > T.Zero, () => new Rejected.Invalid<T>(value)).ToFin().Map(_ => new Positive<T>(value));
    public T To() => _value;
}
public closed record Order {
    public sealed record Draft(Id<Order> Id, Seq<(Positive<int> Count, Positive<decimal> Price)> Lines) : Order;
    public sealed record Placed(Draft Cart, DateTimeOffset At) : Order;
    public decimal Total => this switch {
        Draft { Lines: var lines } => lines.Fold(0m, static (sum, line) => sum + (line.Count.To() * line.Price.To())),
        Placed { Cart.Total: var total } => total,
    };
}
```

## [02]-[FUNCTIONS]

Parameters run from configuration to policy to data, so one body serves partial application, pipelines, and every container:
- `par` fixes leading arguments, `curry` splits arity, and a data-last `Func` field passes point-free (`orders.Map(Retail)`) where method groups fail
- `union Due(DateTimeOffset, TimeSpan)` replaces an overload per input type: one struct parameter converting from each case, matched exhaustively
- Extension blocks add properties, operators, and static factories to types another library declares (`Func<T, bool>`), never to an owned type
- `INumber<T>` replaces an overload per numeric type, `params ReadOnlySpan<T>` one per arity, and `Monad<M>, Fallible<M>` one per container
- `K<F, A>` operators: `f * fa * fb` applies a lambda by its natural type, `ma >> f` binds, `ma >> mb` sequences, and `+ma` narrows to `F<A>`
- Same-typed parameters take distinct refined types so a swapped call fails to compile, and a group becomes a type only for a rule across it

```csharp
public union Due(DateTimeOffset, TimeSpan) {
    public DateTimeOffset From(DateTimeOffset now) => this switch { DateTimeOffset at => at, TimeSpan span => now + span };
}
public static class Orders {
    public static readonly Func<Tier, decimal, Order, decimal> Quote = static (tier, tax, order) => order.Total * (1m - tier.Rate) * (1m + tax);
    public static readonly Func<Order, decimal> Retail = par(Quote, Tier.Basic, 0.2m);
    public static K<M, Order.Placed> Place<M>(Order.Draft draft, Due due, DateTimeOffset now) where M : Monad<M>, Fallible<M> =>
        guard<Error>(!draft.Lines.IsEmpty, () => new Rejected.Invalid<Order.Draft>(draft)).Bind(_ => M.Pure(new Order.Placed(draft, due.From(now))));
}
```

## [03]-[BRANCHING]

Each `if` becomes a case the compiler checks, a table row, a composed predicate, or a delegate an item holds:
- Tuple switches are decision tables, where the compiler rejects a subsumed row (CS8510) and warns on an uncovered combination (CS8509)
- Predicates compose as values under extension operators (`Large & not(Late)`), and `(When, Then)` rows read by `Find` replace first-match chains
- Flag parameters become a smart enum item delegate (`tier.Shipping(weight)`) or a union case, and generated `Switch` and `Map` dispatch per item
- Comparisons become relational, property, and list patterns (`At.Hour: >= 17`), and null checks become `Option` combinators (`Filter`, `Map`, `|`)
- Preconditions are lazy `guard<Error>(rule, () => error)` clauses, and `when`, `unless`, and `Monad.iff` choose effects by a flag

```csharp
public static class Predicates {
    extension<T>(Func<T, bool>) {
        public static Func<T, bool> operator &(Func<T, bool> left, Func<T, bool> right) => value => left(value) & right(value);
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
    public decimal Fee(Order order) => (order, Rate) switch {
        (Order.Draft, _) => 0m,
        (Order.Placed { At.DayOfWeek: DayOfWeek.Saturday or DayOfWeek.Sunday }, > 0m) => order.Total * Rate,
        (Order.Placed, _) => Shipping(order.Total),
    };
}
```

## [04]-[ITERATION]

Each loop is a named traversal taking its seed, step, and stop condition as arguments, and laziness supplies the early exit:
- Loops, `try`, `using`, and `lock` have no expression form, so traversals, `Try.lift`, `use` under `Bracket()`, and `Atom` replace them
- `Fold` on a recursive union is its catamorphism: recursion lives once, and each result (`Value`, `Depth`) is one algebra of per-case functions
- C# has no guaranteed tail calls, so pure recursion past a small fixed depth runs through `Trampoline<A>` and an effectful loop through `Monad.recur`
- Fixed points seed a frontier beside the visited set in a lazy `Generate`, each step expands only new nodes, and `First` ends at an empty frontier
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
- `IsType<E>` and `Filter<E>` find typed leaves inside `ManyErrors`, where a type pattern on the `Error` misses every accumulated failure
- `ChronicleT<Ch, M, A>` keeps a value beside non-fatal records: `dictate` adds a record, `confess` ends the run, and `condemn` fails on any record
- Generic cases of a `closed` base must use their type parameter in the base (CS9383), so an error union with generic cases stays `abstract`
- `IO.lift` and `Try.lift` wrap one throwing call as `Exceptional`, and the host splits defects from `Expected` once through `IsExpected`

```csharp
public abstract record Rejected(string Message) : Expected(Message, 1_001) {
    public sealed record Invalid<T>(T Value) : Rejected($"{Value} is invalid");
    public sealed record Missing<T>(Id<T> Id) : Rejected($"{Id} is missing");
}
public static class Checkout {
    public static Fin<Seq<(Positive<int> Count, Positive<decimal> Price)>> Lines(Seq<(int Count, decimal Price)> rows) =>
        rows.Traverse(static row => (Positive<int>.From(row.Count), Positive<decimal>.From(row.Price)).Apply(static (count, price) => (count, price)))
            .As();
}
```

## [06]-[EFFECTS]

Pure functions decide, `IO` and `Eff` describe, dependencies arrive as values, and the host runs each effect once:
- One record of `Func` and `IO` fields (`Now` in place of `TimeProvider`) holds what its member workflow reads, `Has<Eff<RT>, T>` serves many readers
- `Traverse`, tuple `Apply`, and `*` start every `IO.liftAsync` effect before awaiting any, while `from`, `>>`, and `TraverseM` run in order
- `Atom.Swap` and `atomic` over `Ref` rerun their update after a conflicting write, so the update function stays free of effects

```csharp
public sealed record Fulfilment(Func<Id<Order>, IO<Option<Order.Draft>>> Draft, Func<Order, IO<Unit>> Save, IO<DateTimeOffset> Now) {
    public IO<Order.Placed> Place(Id<Order> id, Due due) =>
        from found in Draft(id)
        from draft in IO.lift(found.ToFin(new Rejected.Missing<Order>(id)))
        from now in Now
        from placed in Orders.Place<IO>(draft, due, now).As()
        from _ in Save(placed).Retry(Schedule.exponential(TimeSpan.FromMilliseconds(50)) | Schedule.recurs(3))
        select placed;
}
```

## [07]-[DENSITY]

N near-identical declarations collapse into one table, one generic body, one wrapping case, or one generator:
- Fields per enum member become one `Enum.GetValues<E>()` table, and a union keying a table merges into one smart enum whose `Items` derive lookups
- Flags and toggles repeated on every case become one wrapping case, and `Inverted()` on an `Invert` returns its inner case
- Kernels per operation become one generic body: `TensorPrimitives` over spans, or a `static abstract` call the JIT specializes per `struct` argument
- Mapperly derives each mapping into a schema another system owns (`OrderMessage`), and one generic user mapping converts a whole refinement family
- `[GeneratedRegex]` and Parsec combinators (`chainl1` for left-associative operators) replace hand-written scanners and parsers
- Collection expression arguments (`[with(comparer), ..items]`) replace a constructor call followed by `Add` statements

```csharp
public closed record Transform {
    public sealed record Gamma(double Exponent) : Transform;
    public sealed record Invert(Transform Of) : Transform;
    public Transform Inverted() => this switch { Invert invert => invert.Of, _ => new Invert(this) };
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

| [INDEX] | [SMELL]                                                          | [REBUILD]                                                         |
| :-----: | :--------------------------------------------------------------- | :---------------------------------------------------------------- |
|  [01]   | One id struct or value object per entity or numeric rule         | `Id<T>` over a phantom parameter, `Positive<T>` over `INumber<T>` |
|  [02]   | Record read once, carrying only arguments, or mirroring an owner | Tuple, owner's converters, `with`, Mapperly into a foreign schema |
|  [03]   | Union or enum listing the keys of a separate table               | Smart enum whose items hold each row                              |
|  [04]   | Wrapper record per alternative of an existing type               | `union` over the existing types                                   |
|  [05]   | Interface and class per strategy, or `bool` flag parameter       | Smart enum item delegate, union case argument                     |
|  [06]   | Positional record of many `string` and number parameters         | Refined value objects, grouped only under a rule across them      |
|  [07]   | Static class holding unrelated members                           | Each member on the type it reads                                  |
|  [08]   | Ternary or `if` on a comparison choosing a value                 | Relational pattern, `guard`, decision table                       |
|  [09]   | Nested one-arm `x switch { var y => … }`, early `return` in Bind | Query `let` and `guard` clauses                                   |
|  [10]   | `out` parameter, `object?` subject, or `ValueUnsafe`             | `Option` or tuple return, typed subject                           |
|  [11]   | Lambda mutating captured state, `ConcurrentDictionary` as a set  | `Fold` or `Scan` state, `Atom<HashSet<K>>.Swap`                   |
