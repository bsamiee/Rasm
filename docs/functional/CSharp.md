# [CSHARP]

Functional, expression-oriented C# over LanguageExt, Thinktecture, SuperLinq, and Mapperly: shapes, signatures, decisions, traversals, failures, effects, and derivation.

## [01]-[SHAPES]

Each concept has one owner type, a closed sum of its states over refined fields:
- `closed` bases refuse cases from other assemblies, so a `switch` naming every case needs no discard and a new case reports CS8509 where unhandled
- `union Tender(Card, Voucher)` declares a struct over 2 records sharing no base, converts from each implicitly, and switches exhaustively
- Products multiply states where sums add them (`bool` beside `T?` holds 4), so each state holds only what it proves (`Placed` holds its `Draft`)
- `Id<Item>` never reads `Item`, refinements expose one `Validated` returning `Fin`, and smart enum items hold the data and delegates readers call

```csharp
public readonly record struct Id<T>(Guid Value);
public union Tender(Card, Voucher);
public sealed record Line(Id<Item> Item, Quantity Quantity, decimal Price);
public closed record Order {
    public sealed record Draft(Id<Order> Id, Seq<Line> Lines) : Order;
    public sealed record Placed(Draft Cart, Tender Tender, DateTimeOffset At) : Order;
    public decimal Total => this switch { Draft draft => draft.Lines.Fold(0m, static (sum, line) => sum + line.Amount), Placed placed => placed.Cart.Total };
}
[ValueObject<decimal>(SkipFactoryMethods = true)]
public sealed partial class Quantity {
    public static Fin<Quantity> Validated(decimal value) => value > 0m ? new Quantity(value) : new Rejected.Invalid(nameof(Quantity));
}
[SmartEnum<string>]
public sealed partial class Tier {
    public static readonly Tier Basic = new("basic", 0m, static weight => weight * 2m);
    public static readonly Tier Gold = new("gold", 0.05m, static _ => 0m);
    public decimal Rate { get; }
    [UseDelegateFromConstructor]
    public partial decimal Shipping(decimal weight);
}
```

## [02]-[FUNCTIONS]

Parameters run from configuration to policy to data, so one body serves partial application, pipelines, and every container:
- `par` fixes leading arguments and `curry` splits arity, so a data-last `Func` field passes point-free (`lines.Map(Retail)`) where method groups fail
- `extension(Order)` adds companion factories (`Order.Start(id)`), and `extension(Line line)` members also compile to static methods
- `INumber<T>` replaces an overload per numeric type, `params ReadOnlySpan<T>` one per arity, and `Monad<M>, Fallible<M>` one per container
- `K<F, A>` operators: `f * fa * fb` applies a lambda by its natural type, `ma >> f` binds, `ma >> mb` sequences, and `+ma` narrows to `F<A>`
- Parameters past 3, or 2 of one type, group into records per concern, and returns stay total (`Fin`, `Option`, tuple, `Unit`), never `out`

```csharp
public static class Pricing {
    public static readonly Func<Tier, decimal, Line, decimal> Quote = static (tier, tax, line) => line.Amount * (1m - tier.Rate) * (1m + tax);
    public static readonly Func<Line, decimal> Retail = par(Quote, Tier.Basic, 0.2m);
    extension(Order) {
        public static Order.Draft Start(Id<Order> id) => new(id, []);
    }
    extension(Line line) {
        public decimal Amount => (decimal)line.Quantity * line.Price;
        public decimal QuotedAt(Tier tier, decimal tax) => Quote(tier, tax, line);
    }
    public static K<M, Order.Placed> Place<M>(Order.Draft draft, Tender tender, DateTimeOffset at) where M : Monad<M>, Fallible<M> =>
        draft.Lines.IsEmpty ? M.Fail<Order.Placed>(new Rejected.Invalid(nameof(Order))) : M.Pure(new Order.Placed(draft, tender, at));
}
```

## [03]-[BRANCHING]

Each `if` becomes a case the compiler checks, a table row, a composed predicate, or a delegate an item holds:
- Tuple switches are decision tables reporting each uncovered combination, and `(When, Then)` rows read by `Find` replace first-match chains
- Extension operators on `Func<T, bool>` make predicates an algebra (`Large & !Gift`), composed as values before any input exists
- Flag parameters become an item, delegate, or case (`tier.Shipping(weight)`), generated `Switch(state, …)` arms stay `static`, and `Map` takes values
- Ternaries stay final between 2 values of one `bool` fact and `is` for a one-case `bool` question, and query `guard` replaces early returns

```csharp
public static class Routing {
    extension<T>(Func<T, bool>) {
        public static Func<T, bool> operator &(Func<T, bool> left, Func<T, bool> right) => value => left(value) && right(value);
        public static Func<T, bool> operator !(Func<T, bool> rule) => value => !rule(value);
    }
    private static readonly Func<Order, bool> Large = static order => order.Total > 500m;
    private static readonly Func<Order, bool> Gift = static order => order is Order.Placed { Tender: Voucher };
    private static readonly Seq<(Func<Order, bool> When, Tier Then)> Routes = [(Large & !Gift, Tier.Gold), (Large, Tier.Basic)];
    public static Option<Tier> Routed(Order order) => Routes.Find(route => route.When(order)).Map(static route => route.Then);
    public static decimal Fee(Order order, Tier tier) => (order, tier.Rate) switch {
        (Order.Draft, _) => 0m,
        (Order.Placed { Tender: Card }, > 0m) => order.Total * tier.Rate,
        (Order.Placed, _) => tier.Shipping(order.Total),
    };
}
```

## [04]-[ITERATION]

Each loop is a named traversal taking its seed, step, and stop condition as arguments, and laziness supplies the early exit:
- `Fold` on a recursive union is its catamorphism: recursion lives once, and each result (`Value`, `Depth`) is one algebra of per-case functions
- `Generate` and `Enumerable.InfiniteSequence` yield lazily, `Window(2)` stops one at a fixed point, and `List.unfold` threads state until `None`
- `FoldWhile` and `FoldUntil` test `(State, Value)` before each step, `FoldM` stops at the first failure, and `TakeUntil` keeps the element ending it
- `ScanBy`, `AggregateBy`, `CountBy`, and `Index()` replace accumulators, `Lag` and `Segment` read neighbors, and `TraverseDepthFirst` walks trees

```csharp
public closed record Expr {
    public sealed record Num(decimal Amount) : Expr;
    public sealed record Add(Expr Left, Expr Right) : Expr;
    public R Fold<R>(Func<decimal, R> num, Func<R, R, R> add) => this switch { Num n => num(n.Amount), Add a => add(a.Left.Fold(num, add), a.Right.Fold(num, add)) };
    public decimal Value => Fold(static n => n, static (left, right) => left + right);
    public int Depth => Fold(static _ => 1, static (left, right) => 1 + int.Max(left, right));
}
public static class Traversals {
    public static Set<A> Closure<A>(Set<A> seed, Func<A, Set<A>> next) => SuperEnumerable.Generate(seed, set => set + set.Bind(next)).Window(2).First(static pair => pair[0] == pair[1])[0];
}
```

## [05]-[FAILURE]

Expected failures are cases of one error union rooted in `Expected`, and each composition step picks short-circuit or accumulation:
- `*`, `Apply`, and `Traverse` join every error into `ManyErrors`, `>>` and `TraverseM` stop at the first, and `Validation<F, A>` takes other monoids
- `a | b` returns its first success or last failure, `a + b` its first success or every failure, and `@catch(predicate, f)` recovers one class
- `MapFail` adds context, `BindFail` lets recovery fail, `Partition` splits failures from successes, and `IsType<E>` reaches leaves of `ManyErrors`
- `IO.lift` and `Try.lift` wrap one throwing call as `Exceptional`, and the host splits defects from `Expected` once through `IsExpected`

```csharp
public closed record Rejected(string Detail) : Expected(Detail, 1_001) {
    public sealed record Invalid(string Field) : Rejected($"{Field} is invalid");
    public sealed record Missing(Guid Id) : Rejected($"{Id} is missing");
}
public sealed record RawLine(Guid Item, decimal Quantity, decimal Price);
public static class Checkout {
    public static Fin<decimal> Price(decimal value) => value > 0m ? value : new Rejected.Invalid(nameof(Price));
    public static Fin<Line> ToLine(RawLine raw) =>
        ((Quantity quantity, decimal price) => new Line(new(raw.Item), quantity, price)) * Quantity.Validated(raw.Quantity) * Price(raw.Price);
    public static Fin<Seq<Line>> Lines(Seq<RawLine> raw) => raw.Traverse(ToLine).As();
    public static Fin<Line> Stocked(Fin<Line> line, Line held) => line | @catch(static error => error.IsType<Rejected.Missing>(), _ => Fin.Succ(held));
}
```

## [06]-[EFFECTS]

Pure functions decide, `IO` and `Eff` describe, dependencies arrive as values, and the host runs each effect once:
- Records of `Func` hold what one consumer needs, and runtimes implement `Has<Eff<RT>, T>` per capability for consumers reading many
- `Traverse`, tuple `Apply`, and `*` start every `IO.liftAsync` effect before awaiting any, while `from`, `>>`, and `TraverseM` run in order
- Schedule `|` takes each shorter delay and `&` each longer one, `use` under `Bracket()` releases on both paths, and `Atom.Swap` reruns a pure update
- `Fork` returns `Await` and `Cancel`, `Monad.recur` loops an effect in constant stack, and `Source<A>` streams values arriving over time

```csharp
public sealed record Store(Func<Id<Order>, IO<Option<Order.Draft>>> Draft, Func<Order, IO<Unit>> Save);
public static class Fulfilment {
    public static IO<Order.Placed> Place(Store store, TimeProvider time, Id<Order> id, Tender tender) =>
        from found in store.Draft(id)
        from draft in IO.lift(found.ToFin(new Rejected.Missing(id.Value)))
        from placed in Pricing.Place<IO>(draft, tender, time.GetUtcNow()).As()
        from _ in store.Save(placed).Retry(Schedule.exponential(TimeSpan.FromMilliseconds(50)) | Schedule.recurs(3))
        select placed;
}
```

## [07]-[DENSITY]

N near-identical declarations collapse into one table, one generic body, one wrapping case, or one generator:
- Fields per enum member become one `Enum.GetValues<E>()` table, and smart enum `Items` derive every menu, list, and lookup
- Flags and toggles repeated on every case become one wrapping case, and `Inverted()` on an `Inverse` returns its inner case
- Kernels per operation become one generic body over a `struct` type argument, and the JIT specializes its `static abstract` call per kernel
- Mapperly maps refined fields through private conversions (`Id<Item> -> Guid`), and Parsec `chainl1` and `[GeneratedRegex]` replace hand parsers

```csharp
public enum Channel { Red, Green, Blue, Alpha }
public interface IBlend { static abstract float Apply(float under, float over); }
public readonly struct Screen : IBlend { public static float Apply(float under, float over) => 1f - ((1f - under) * (1f - over)); }
public closed record Transform {
    public sealed record Gamma(double Exponent) : Transform;
    public sealed record Inverse(Transform Of) : Transform;
    public Transform Inverted() => this is Inverse inverse ? inverse.Of : new Inverse(this);
    public double Apply(double x) => this switch { Gamma gamma => double.Pow(x, gamma.Exponent), Inverse inverse => 1d - inverse.Of.Apply(x) };
}
public sealed record LineDto(Guid Item, decimal Quantity, decimal Price);
[Mapper]
public static partial class Derived {
    public static readonly FrozenDictionary<Channel, ArrayPool<float>> Pools = Enum.GetValues<Channel>().ToFrozenDictionary(static c => c, static _ => ArrayPool<float>.Create());
    public static partial LineDto ToDto(Line line);
    private static Guid Key(Id<Item> id) => id.Value;
    private static decimal Key(Quantity quantity) => (decimal)quantity;
    public static void Composite<T>(Span<float> under, ReadOnlySpan<float> over) where T : struct, IBlend {
        for (int i = 0; i < under.Length; i++)
            under[i] = T.Apply(under[i], over[i]);
    }
}
```

## [08]-[SMELLS]

Each smell sits beside its rebuild:

| [INDEX] | [SMELL]                                                          | [REBUILD]                                                  |
| :-----: | :--------------------------------------------------------------- | :--------------------------------------------------------- |
|  [01]   | Field per enum member beside a hand-listed array of them         | `Enum.GetValues<E>()` table, smart enum `Items`            |
|  [02]   | Same flag and toggle method repeated on every case               | One wrapping case                                          |
|  [03]   | `bool` or optional flag parameters selecting behavior            | Smart enum item, delegate, or union case argument          |
|  [04]   | Positional record of 11 mostly `string` parameters               | Value objects grouped into records per concern             |
|  [05]   | `this is Active a ? … : …` standing in for a choice over cases   | Exhaustive `switch` over a `closed` base                   |
|  [06]   | `Fold(Fail, (held, f) => held.BindFail(…))` for a first success  | `a \| b \| c`, or `+` to keep every error                  |
|  [07]   | Nested one-arm `x switch { var y => … }`, early `return` in Bind | Query `let` and `guard` clauses                            |
|  [08]   | `out` parameter, `object?` subject, or `ValueUnsafe`             | `Option` or tuple return, typed subject                    |
|  [09]   | Lambda mutating captured state, `ConcurrentDictionary` as a set  | `Fold` or `Scan` state, `Atom<HashSet<K>>.Swap`            |
|  [10]   | `if` with effects inside `Iter`, `try` and `finally` in `Bind`   | `Filter` then `Iter`, `use` under `Bracket()`              |
|  [11]   | Nested index loops with a manual `index++` accumulator           | `TensorPrimitives` call, `Span2D<T>` rows in a span kernel |
