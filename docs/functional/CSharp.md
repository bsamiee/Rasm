# [CSHARP]

Functional, expression-oriented C# over LanguageExt, Thinktecture, Mapperly, and SuperLinq, from declared shapes to derived code.

Use [architecture](../architecture/CSharp.md) for assemblies, files, and visibility, [C# and .NET](../dotnet/DotNet.md) for language and runtime behavior, and [Rhino](../dotnet/Rhino.md) for plug-in code. Analyzer findings link the rule page stating their rebuild.

## [01]-[SHAPES]

Each concept has one owner type, a closed sum of its states over refined fields, and every other shape derives from it:
- Types exist for an enforced invariant, a matched case, owned operations, or one value public signatures repeat, and arguments read once are a tuple
- Structs serve a native layout, a package contract, a JIT-specialized kernel, or numbers held in bulk (`CurvePoint`) with a valid all-zero value
- Every other type is a sealed record, class, or `readonly union`
- Refined types are `[ValueObject<T>]` or `[ComplexValueObject]` classes whose `Validated` factory returns `Fin<T>` with the assembly's reason
- `DomainType<D, R>` adds a static `From` and a `To` where generic code decodes any refinement through `D.From`
- `[MethodShape]` on a factory lets interfaces, commands, and codecs reading PolyType shapes build the value through its rules
- Mirrors of an owner (DTO, Raw, Input, Patch) go, as the owner binds through its generated converters and `with` states each patch
- Siblings differing by a type become one generic (`Id<T>` never reads `T`), by payload one sum of cases, and by data one smart enum table
- `closed` bases refuse cases from other assemblies, so a `switch` naming every case needs no discard and a new case fails the build where unhandled
- `readonly union` joins existing types a caller already holds, in place of a wrapper record or an overload each
- Enum values from a host or wire can be unnamed, so keep any fallback that defines their behavior
- Products multiply states where sums add them (`bool` beside `T?` holds 4), so each state holds only what it proves (`Placed` holds its `Draft`)
- `Option<bool>` standing for leave, enable, or disable is a choice an enum or union names, and one `None` never stands for 2 reasons

```csharp
[SmartEnum]
public sealed partial class OrderReason : IFaultReason {
    public static readonly OrderReason Range = new("out of range");
    public static readonly OrderReason Empty = new("without lines");
    public static readonly OrderReason Missing = new("not found");
    public string Message { get; }
}
[ValueObject<decimal>]
[ValidationError<Fault<OrderReason>>]
public sealed partial class Price {
    [MethodShape]
    public static Fin<Price> Validated(decimal value) => TryCreate(value, out Price? price, out Fault<OrderReason>? fault) ? price : fault;
    public decimal Of(int count) => _value * count;
    static partial void ValidateFactoryArguments(ref Fault<OrderReason>? validationError, ref decimal value)
        => validationError = value > 0m ? null : Fault.Of(OrderReason.Range, value);
}
public sealed record Id<T>(Guid Value);
public closed record Order {
    public sealed record Draft(Id<Order> Id, Seq<(int Count, Price Price)> Lines) : Order;
    public sealed record Placed(Draft Cart, DateTimeOffset At) : Order;
    public decimal Total
        => this switch {
            Draft { Lines: var lines } => lines.Sum(static line => line.Price.Of(line.Count)),
            Placed { Cart.Total: var total } => total,
        };
}
```

Things a caller configures are definition records an interpreter runs (a command, a component, a panel):
- Positional parameters hold what every caller states, and `init` members the rest, each default doing nothing (`None`, `[]`, an identity function)
- Options of one host call keep the host's type, name, and default
- `IDefined<TDefinition>` gives a type one static `Definition`, so generic code reads it with no instance

## [02]-[FUNCTIONS]

Parameters run from configuration to policy to data, so one body serves partial application, pipelines, and every container:
- `par` fixes leading arguments, and a data-last `Func` field passes point-free (`orders.Map(Retail)`) where method groups fail
- `readonly union Due(DateTimeOffset, TimeSpan)` replaces overloads per input type, one parameter matched exhaustively
- Extension blocks add properties, operators, and static factories to types another library declares (`Func<T, bool>`), never to an owned type
- Owned enums are the exception: they declare no members, so their operations sit in an `extension(<enum>)` block beside them
- `INumber<T>` replaces an overload per numeric type, and `params` one per arity, `ReadOnlySpan<T>` for reads and `Seq<T>` for values kept
- `static abstract` members let one generic operation construct or describe each implementing type
- `K<F, A>` operators: `f * fa * fb` applies a lambda by its natural type, `ma >> f` binds, `ma >> mb` sequences, and `+ma` narrows to `F<A>`
- `ma >> mb` with a `K<F, Unit>` right side returns the value of `ma`, running `mb` after it
- Same-typed parameters take distinct refined types so swapped calls fail to compile
- Caller labels come from `[CallerArgumentExpression]` and `[CallerMemberName]`, never from text a caller writes
- Delegates kept for their target or metadata stay method groups, with types and arity read from `Invoke`

```csharp
public readonly union Due(DateTimeOffset, TimeSpan) {
    public DateTimeOffset From(DateTimeOffset now)
        => this switch {
            DateTimeOffset at => at,
            TimeSpan span => now + span,
            null => now,
        };
}
public static class Orders {
    public static readonly Func<Tier, decimal, Order, decimal> Quote = static (tier, tax, order) => order.Total * (1m - tier.Rate) * (1m + tax);
    public static readonly Func<Order, decimal> Retail = par(Quote, Tier.Basic, 0.2m);
    public static Fin<Order.Placed> Place(Order.Draft draft, Due due, DateTimeOffset now)
        => Fault.Unless(!draft.Lines.IsEmpty, OrderReason.Empty, draft.Id).Map(_ => new Order.Placed(draft, due.From(now)));
}
```

## [03]-[BRANCHING]

Bodies are single expressions, and each choice is a checked case, table row, composed predicate, or item delegate:
- Expression bodies join their signature where both fit one line of `max_line_length`, else `=>` starts the next line, one indent in
- Tuple switches are decision tables keyed by every condition the branch tests, where the compiler rejects a subsumed or missing row
- Values every row reads bind ahead of the table, a host call one row needs sits in its `when`, and a step after the `switch` applies what rows share
- Predicates compose as values under extension operators (`Large & not(Late)`), and `(When, Then)` rows read by `Find` replace first-match chains
- Strategy interfaces and overrides per case become an item delegate (`tier.Shipping(weight)`) or one generated `Switch` on the base
- Flags one member reads stay `bool`, and a smart enum item or union case holds a choice members share or a caller stores
- Comparisons become relational, property, and list patterns (`> 0d and < double.PositiveInfinity` also rejects NaN, `{ IsEmpty: true }` over `when`)
- Divisors that can be zero take their own arm (`total switch { > 0d => part / total, _ => 0d }`) in place of a clamp to `double.Epsilon`
- Held values choose through `Option` combinators (`held.Filter(rule).IfNone(() => Built())`)
- `Option.Traverse` runs an effect over a given `Option` and `Option.Fold(value, step)` applies an optional step, where `Match` relifts `None` by hand
- Effects gated by a plain value's shape are arms of one `switch` (`size switch { { Width: > 0 } held => Drawn(held), _ => unitIO }`)
- `iff(flag, a, b)` picks between effects, `when` and `unless` run one or none, and `when(changed, iff(on, start, stop))` nests a flag pair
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
    private static readonly Func<Order, bool> s_large = static order => order.Total > 500m;
    private static readonly Func<Order, bool> s_late = static order => order is Order.Placed { At.Hour: >= 17 };
    private static readonly Seq<(Func<Order, bool> When, Tier Then)> s_routes = [(s_large & not(s_late), Gold), (s_large, Basic)];
    public decimal Rate { get; }
    [UseDelegateFromConstructor]
    public partial decimal Shipping(decimal weight);
    public static Option<Tier> Routed(Order order) => s_routes.Find(route => route.When(order)).Map(static route => route.Then);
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
- Counters are `Enumerable.Sequence` (end inclusive) or `Enumerable.InfiniteSequence(0, 1).TakeWhile(rule)`
- Values read twice in a sequence take their own `Map` stage, a query `let` binds each further one, and a plain value is a typed local in a block body
- `switch` arms in `SelectMany` yield rows of every case, `[]` for none
- `Fold` on a recursive union of bounded depth is its catamorphism, a stack frame per level, and each result (`Value`, `Depth`) is one algebra
- C# guarantees no tail call. For unbounded recursion, defer calls and continuations with `Trampoline.More` or use `Monad.recur` for effects
- Fixed points seed a frontier beside the visited set in a lazy `Generate`, each step expands only new nodes, and `First` ends at an empty frontier
- `FoldWhile` and `FoldUntil` test `(State, Value)` before each step, and `TakeUntil` keeps the element ending it
- `FoldM` over a step returning `Fin` stops at the first failure, so its state holds no error field
- `ScanBy`, `AggregateBy`, `CountBy`, and `Index()` replace accumulators, `Zip(Tail, f)` and `Segment` read pairs and runs, `TraverseDepthFirst` trees
- Running totals are one `Scan` zipped onto its source at construction (`items.Zip(items.Scan(zero, step).Tail, pair)`), each read a `Find`
- Callers holding a derived value pass it to the function taking it, so each traversal runs once per result
- Per-item bodies under `MapM`, `Traverse`, or `Bind` are their own method, as a nested query or lambda rebinds per overload (CS9236)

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
    public static Set<A> Closure<A>(Func<A, Set<A>> next, Set<A> seed)
        => SuperEnumerable.Generate((Seen: Set<A>(), Edge: seed), step => (step.Seen + step.Edge, step.Edge.Bind(next) - step.Seen - step.Edge))
            .First(static step => step.Edge.IsEmpty).Seen;
}
```

## [05]-[FAILURE]

Expected failures of an assembly are cases of its one reason type, and what callers read from a failure picks the form:
- Reasons differing by message are smart enum items, raised with the rejected value through `Fault.Of(reason, subject)` of `Rasm.Diagnostics`
- Reasons whose data callers read are cases of a `closed` record rooted in `Expected`. Generic cases need an `abstract` base, privately constructed
- `Fault.Unless(rule, reason, subject)` states a precondition, and `guard<Error>(rule, () => error)` one whose error costs work to build
- Recovery reads reasons through `error.HasReason(reason)` and typed errors through `Filter<E>`, as either finds a leaf inside `ManyErrors`
- `Is` compares messages where the code is 0 and codes elsewhere, so a case takes a code only for a status another system issued
- `error.IsCancellation` tells an ended run from a failure, and recovery lets it pass
- Tuple `Apply`, `*`, and `Traverse` join every error into `ManyErrors`, `>>` and `MapM` stop at the first, `Validation<F, A>` takes any monoid
- `a | b` returns its first success or last failure, `a + b` its first success or every failure, and `| @catch(predicate, f)` recovers one class
- `Try.lift` and `IO.lift` capture exceptions through `Error.New`, and the host tells expected failures from defects with `IsExpected`
- Results a host reports with a value (findings, refused items) stay beside it in the record the operation returns

```csharp
public closed record Shortage(string Message) : Expected(Message, 0) {
    public sealed record Stock(string Item, int Held) : Shortage($"{Item} holds {Held}");
    public sealed record Withdrawn(string Item) : Shortage($"{Item} is withdrawn");
}
public static class Checkout {
    public static Fin<Seq<(int Count, Price Price)>> Lines(Seq<(int Count, decimal Price)> rows)
        => rows.Traverse(static row => (Counted(row.Count), Price.Validated(row.Price)).Apply(static (count, price) => (count, price)).As()).As();
    private static Fin<int> Counted(int count) => Fault.Unless(count > 0, OrderReason.Range, count).Map(_ => count);
}
```

## [06]-[EFFECTS]

Pure functions decide, `IO` describes, dependencies arrive as values, and the host runs each effect once:
- One record of `Func` and `IO` fields (`Now` in place of `TimeProvider`) holds what its member workflow reads
- `Traverse`, tuple `Apply`, and `*` start every `IO.liftAsync` effect before awaiting any, while `from`, `>>`, and `MapM` run in order
- `Retry` and `Repeat` rerun each lifted lambda, so `IO.liftAsync` starts its `Task` inside it, as a captured `Task` repeats its first outcome
- `Atom.Swap` and `atomic` can rerun their function on a conflict, so it stays pure and reads its input, never an earlier `Value`
- Observed versions can authorize a swap when a mismatch preserves the current value or returns `None` from `SwapMaybe`
- Acquire once before retryable work and release the displaced value after publication
- Updates calling the host run once under `lock`, as a rerun would repeat the call
- `use` under `Bracket()` scopes a resource whose release finishes synchronously, and `BracketFail()` one the caller keeps on success
- Scopes that retain a resource across turns own its release, asynchronous release included
- `memo` holds results weakly and a collection empties it, so it removes repeats inside one computation, and a result kept longer has an owner

`Rasm.Traversals` replaces LanguageExt members that drop cleanup, rerun with old state, or nest a bind per item:

| [INDEX] | [NEED]                                   | [MEMBER]                               | [REPLACES]                                         |
| :-----: | :--------------------------------------- | :------------------------------------- | :------------------------------------------------- |
|  [01]   | Sequential `IO` over items               | `MapM`, `IterM`, `FoldM`, `FoldWhileM` | `TraverseM`, `Foldable.foldM`, `Monad.recur` alone |
|  [02]   | Cleanup after failure and cancellation   | `Ensuring`                             | `Finally`, `Bracket(Use:, Fin:)`                   |
|  [03]   | Resource with a release that awaits      | `Using`                                | `use`                                              |
|  [04]   | Resource handed to the caller on success | `Transferring`                         | `use` with a manual release per failure            |
|  [05]   | Work a cancellation must not split       | `Uninterrupted`                        | `CancellationToken.None` passed by hand            |
|  [06]   | Every release tried, errors joined       | `RunEvery`                             | Loop stopping at the first failure                 |

```csharp
public sealed record Fulfilment(Func<Id<Order>, IO<Option<Order.Draft>>> Draft, Func<Order, IO<Unit>> Save, IO<DateTimeOffset> Now) {
    public IO<Order.Placed> Place(Id<Order> id, Due due)
        => from found in Draft(id)
           from draft in IO.lift(found.ToFin(Fault.Of(OrderReason.Missing, id)))
           from now in Now
           from placed in IO.lift(Orders.Place(draft, due, now))
           from _ in Save(placed).Retry(Schedule.exponential(TimeSpan.FromMilliseconds(50)) | Schedule.recurs(3))
           select placed;
}
```

## [07]-[DENSITY]

N near-identical declarations collapse into one table, one generic body, one wrapping case, or one generator:
- Fields per enum member become one `Enum.GetValues<E>()` table, smart enum `Items` derive lookups, and combined items derive from their parts
- Toggles on every case become one wrapping case, a field every case repeats an abstract `{ get; init; }` property, and one every arm sets a `with`
- `field` backs `init` normalization (`init => field = value.Trim()`) and lazy caches in classes, as `with` copies a record's cache stale
- Kernels per operation become one generic body: `TensorPrimitives` over spans, or a `static abstract` call the JIT specializes per `struct` argument
- `Lens<A, B>` states a field once for reads, writes, and nested updates
- Mapperly derives each mapping into a schema another system owns (`OrderMessage`), and one generic user mapping converts a whole refinement family
- `[GeneratedRegex]` and Parsec combinators (`chainl1` for left-associative operators) replace hand-written scanners and parsers
- Collection expressions spread optional parts (`.. option.ToSeq()`) and pass construction arguments first (`[with(comparer), ..items]`)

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
    private static decimal Value(Price price) => price;
}
```

## [08]-[SMELLS]

Each smell review finds sits beside its rebuild:

| [INDEX] | [SMELL]                                                               | [REBUILD]                                             |
| :-----: | :-------------------------------------------------------------------- | :---------------------------------------------------- |
|  [01]   | Static class of unrelated members, static fed its one caller's fields | Each member on the type whose state it reads          |
|  [02]   | Declared `out`, sentinel, `ValueUnsafe`, `Match` per overload         | `Option` or tuple, host sentinel at lowering          |
|  [03]   | Case wrapping one existing type                                       | `readonly union` over that type                       |
|  [04]   | Cases with the same data, with none, or switching one choice on       | One case with a parameter, smart enum items, property |
|  [05]   | `Fold` or `Range(0, n).Iter` restating a named operation              | `Max(seed)`, `string.Join`, `Exists`                  |
|  [06]   | `Filter` discarding a finished `Traverse`                             | `switch` arms ahead of the traversal                  |
|  [07]   | Lookup by reference of a record copied through `with`                 | Property holding the original, passed to each copy    |
|  [08]   | `option.Case is T held` reading an `Option` through `object?`         | `Filter`, `Map`, `IfNone`, or `Match` on the `Option` |
|  [09]   | `is` or `as` test over a generated union choosing a value             | Generated `Switch`, `SwitchPartially` for one case    |
|  [10]   | `ignore(c ? run() : unit)`, `Some(x).Filter(rule).Iter(run)`          | `when(c, run)`, or an effect the function returns     |
|  [11]   | Early `return` in `Bind`, thunk lifting a `Fin` in a later `from`     | `Fault.Unless`, `IO.lift(fin)`                        |
