# [RESULTS]

Covers the result-type flows, from validators to the equations results satisfy.

## [01]-[VALIDATION]

Validators take raw input and return its refined value or the error of the violated rule, and a rule reading the clock takes the date as an argument. Independent rules join under tuple `Apply`:

```csharp
internal sealed record Command(string Code, LocalDate Date);

internal static class Rules {
    public static Fin<string> Code(string code)
        => guard<Error>(code is { Length: 8 or 11 } && code.All(char.IsLetterOrDigit), () => new Rejected.Invalid<string>(code)).ToFin().Map(_ => code);
    public static Fin<LocalDate> After(LocalDate today, LocalDate date) => guard<Error>(date > today, () => new Rejected.Invalid<LocalDate>(date)).ToFin().Map(_ => date);
    public static Fin<Command> Valid(LocalDate today, string code, LocalDate date) => (Code(code), After(today, date)).Apply(static (code, date) => new Command(code, date)).As();
}
```

- Failures under `Apply` hold each violated rule, `Error.Count` counts them, and `Filter<Rejected>` finds the typed ones
- `Apply` takes 2 to 10 operands with one uncurried function, and value object fields join the tuple through their factory
- Checks reading an earlier result bind, and cheap structural checks precede database or remote checks

Validator collections fold into one validator, and the traversal selects the behavior:

```csharp
internal static class Validators {
    public static Func<T, Fin<T>> FailFast<T>(Seq<Func<T, Fin<T>>> rules) => value => rules.TraverseM(rule => rule(value)).As().Map(_ => value);
    public static Func<T, Fin<T>> Harvest<T>(Seq<Func<T, Fin<T>>> rules) => value => rules.Traverse(rule => rule(value)).As().Map(_ => value);
}
```

## [02]-[WORKFLOWS]

`Where` on `Fin` fails with `Errors.None`, and a lazy `guard<Error>` clause names its error. Values and errors convert to `Fin<A>` in each arm of a target-typed switch, and the decision is one table:

```csharp
internal static class Roots {
    public static Fin<double> Ratio(double x, double y)
        => (x, y) switch {
            (_, 0d) => new Rejected.Invalid<double>(y),
            (> 0d, < 0d) or (< 0d, > 0d) => new Rejected.Invalid<(double, double)>((x, y)),
            _ => double.Sqrt(x / y),
        };
}

internal static class Pipeline {
    public static Fin<(string Key, decimal Balance)> Debited(Func<string, Option<decimal>> find, decimal limit, (string Key, decimal Amount) request)
        => from amount in Positive<decimal>.From(request.Amount)
           from balance in find(request.Key).ToFin(new Rejected.Missing<string>(request.Key))
           let next = balance - amount.To()
           from _ in guard<Error>(next >= 0m && next <= limit, () => new Rejected.Invalid<decimal>(next))
           select (request.Key, next);
}
```

Operators on `K<F, A>` state the same steps, `*` applies a lambda over independent operands and unary `+` narrows to the concrete type. One query body serves each container its caller names:

```csharp
internal static class Lifting {
    public static Fin<int> Product(Fin<int> left, Fin<int> right) => +((static (int x, int y) => x * y) * left * right);
    public static K<M, int> Total<M>(Func<string, K<M, int>> parse, string first, string second) where M : Monad<M>
        => from a in parse(first)
           from b in parse(second)
           select a + b;
    public static Option<int> Optional(string first, string second) => +Total<Option>(static text => parseInt(text), first, second);
    public static Fin<int> Named(string first, string second) => +Total<Fin>(static text => parseInt(text).ToFin(new Rejected.Invalid<string>(text)), first, second);
}
```

## [03]-[HOST_TRANSLATION]

Validation returns `Fin`, `IO.lift(Fin<A>)` places a rejection on the `IO` error channel, and `IO.lift` over one throwing call captures its exception as `Exceptional`:

```csharp
internal static class Handler {
    public static IO<Unit> Handle(LocalDate today, Action<Command> insert, string code, LocalDate date)
        => from valid in IO.lift(Rules.Valid(today, code, date))
           from _ in IO.lift(() => insert(valid))
           select unit;
}
```

Adapters at the protocol translate `None` into not found, an expected `Fail` into a rejected request with its message, and an exceptional one into a generic failure beside a log entry.

## [04]-[UNIONS]

Cases refine external input once, and application code consumes the classified case. `|` on `Option` picks the first classification present:

```csharp
internal closed record Input {
    internal sealed record Text(string Value) : Input;
    internal sealed record Number(int Value) : Input;
    internal sealed record Empty : Input;

    public static Input Classified(string text)
        => (parseInt(text).Map<Input>(static value => new Number(value))
            | Some(text).Filter(static value => !string.IsNullOrWhiteSpace(value)).Map<Input>(static value => new Text(value)))
            .IfNone(static () => new Empty());
}
```

Cases holding their own union type model a tree. `Fold` on the base holds the recursion once, takes one function per case, and hands each container function its folded children:

```csharp
internal closed record Node {
    internal sealed record Text(string Value) : Node;
    internal sealed record Many(Seq<Node> Items) : Node;
    internal sealed record Keyed(Map<string, Node> Members) : Node;

    public R Fold<R>(Func<string, R> text, Func<Seq<R>, R> many, Func<Map<string, R>, R> keyed)
        => this switch {
            Text { Value: var value } => text(value),
            Many { Items: var items } => many(items.Map(item => item.Fold(text, many, keyed))),
            Keyed { Members: var members } => keyed(members.Map(member => member.Fold(text, many, keyed))),
        };
    public int Count
        => Fold(static _ => 1, static counts => counts.Fold(1, static (sum, count) => sum + count), static counts => counts.Fold(1, static (sum, count) => sum + count));
    public int Depth => Fold(static _ => 1, static depths => 1 + depths.Fold(0, int.Max), static depths => 1 + depths.Fold(0, int.Max));
}
```

- Member lookup returns `Option<Node>`, and typed extraction returns `Fin<A>` with an error naming the wanted and the found case
- Operations that preserve a case take its case type, which removes the wrong-case error from their signature

## [05]-[EQUATIONS]

Refactoring between composition forms relies on equations each result type satisfies:

```text
Functor composition:  fa.Map(g).Map(f) == fa.Map(x => f(g(x)))
Monad right identity: m.Bind(Pure) == m
Monad left identity:  Pure(t).Bind(f) == f(t)
Monad associativity:  m.Bind(f).Bind(g) == m.Bind(x => f(x).Bind(g))
```

- Associativity lets a query replace nested `Bind` calls
- `Fin` joins failures under `Apply` and stops at the first under `Bind`, so both forms agree on success alone
