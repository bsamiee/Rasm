# [FUNCTIONS]

Covers functions as values, from the combinators to the flow from a request to its effects.

## [01]-[COMBINATORS]

Combinators take functions and return a function, and extension operators on `Func` add the ones a library lacks:

```csharp
internal static class Predicates {
    extension<T>(Func<T, bool>) {
        public static Func<T, bool> operator &(Func<T, bool> left, Func<T, bool> right) => value => left(value) && right(value);
        public static Func<T, bool> operator |(Func<T, bool> left, Func<T, bool> right) => value => left(value) || right(value);
    }
}
```

- `compose(f, g)` applies `f` first, and method groups need its explicit type arguments
- `not(predicate)` negates a predicate value, `flip(f)` swaps both parameters of a binary function
- Values feeding more than one function bind once in a query `let` or a lambda parameter, and a tuple holds the results
- `rules.ForAll(rule => rule(value))` tests a rule collection, an empty collection passes, and rules that name their failure accumulate as validators

## [02]-[FUNCTIONS_AS_DATA]

Functions sharing one signature form a table, and a varying rule enters a larger function as a parameter. First-match decisions are ordered `(When, Then)` rows read by `Find`, where row order is part of the meaning and `None` is the uncovered case:

```csharp
internal static class Fees {
    private static readonly Func<Parcel, bool> Heavy = static parcel => parcel.Weight > 30m;
    private static readonly Func<Parcel, bool> Remote = static parcel => parcel.Zone is Zone.Island;
    private static readonly Seq<(Func<Parcel, bool> When, Func<Parcel, decimal> Then)> Rules = [
        (Heavy & Remote, static parcel => parcel.Weight * 4m),
        (Heavy | Remote, static parcel => parcel.Weight * 2m),
    ];

    public static Option<decimal> Of(Parcel parcel) => Rules.Find(rule => rule.When(parcel)).Map(rule => rule.Then(parcel));
    public static Seq<(K Key, int Count)> Counted<K>(Seq<Parcel> parcels, Func<Parcel, K> group) where K : notnull
        => toSeq(parcels.CountBy(group)).Map(static entry => (entry.Key, entry.Value));
}
```

- Rows sit in a table when rules combine, reorder, or arrive as data, and a decision over known cases is a switch expression
- Returned closures narrow an API to one operation, `key => table.Find(key)` gives a caller one lookup of a map it cannot enumerate

## [03]-[SPECIALIZATION]

Parameters run from configuration to policy to data, `par` fixes a leading group, and `curry` gives one stage per argument:

```csharp
internal static class Tables {
    public static readonly Func<int, string, string, string, Seq<Seq<string>>> Rows = static (headers, line, field, content) =>
        toSeq(content.Split(line)).Skip(headers).Map(row => toSeq(row.Split(field)));
    public static readonly Func<string, string, Seq<Seq<string>>> Windows = par(Rows, 1, "\r\n");
    public static readonly Func<string, Seq<Seq<string>>> WindowsComma = par(Windows, ",");
    public static readonly Func<string, Func<string, Seq<Seq<string>>>> Unix = curry(Rows)(0)("\n");
}
```

- Noncommutative operations take their fixed operand first and the pipeline value last
- `lpar` fixes the second argument of a binary function whose order another library set
- `curry` on a lambda needs explicit parameter types, a declared `Func` value supplies them
- `Func` fields hold a closed signature, and a static factory method adds type parameters a field cannot declare

## [04]-[ADAPTERS]

Adapters reorder an existing API into configuration, policy, and data, and acquire a short-lived resource only when the returned function runs:

```csharp
internal static class Files {
    public static Func<string, IO<A>> Reading<A>(Encoding encoding, Func<TextReader, A> read)
        => path => use(() => new StreamReader(path, encoding)).Map(reader => read(reader)).Bracket();
    public static readonly Func<string, IO<Option<string>>> FirstLine = Reading(Encoding.UTF8, static reader => Optional(reader.ReadLine()));
}
```

## [05]-[COMPOSITION_ROOT]

One record of `Func` and `IO` fields holds what its workflows read, and its methods are those workflows. The composition root fills each field once from configuration and infrastructure, and an in-memory store fills the same fields:

```csharp
internal sealed record Account(Id<Account> Id, decimal Balance) {
    public Fin<Account> Debit(Positive<decimal> amount)
        => guard<Error>(Balance >= amount.To(), () => new Rejected.Invalid<(decimal, decimal)>((Balance, amount.To())))
            .ToFin().Map(_ => this with { Balance = Balance - amount.To() });
}

internal sealed record Ledger(Func<Id<Account>, IO<Option<Account>>> Find, Func<Account, IO<Unit>> Save, Func<Account, Instant, IO<Unit>> Notify, IO<Instant> Now) {
    public IO<Account> Debit(Id<Account> id, decimal amount)
        => from valid in IO.lift(Positive<decimal>.From(amount))
           from found in Find(id)
           from account in IO.lift(found.ToFin(new Rejected.Missing<Id<Account>>(id)))
           from next in IO.lift(account.Debit(valid))
           from now in Now
           from _ in Save(next) >> Notify(next, now)
           select next;
}

internal static class Ledgers {
    public static Ledger InMemory(AtomHashMap<Id<Account>, Account> rows, TimeProvider time)
        => new(
            id => IO.lift(() => rows.Find(id)),
            account => IO.lift(() => rows.AddOrUpdate(account.Id, account)),
            static (_, _) => IO.pure(unit),
            IO.lift(time.GetCurrentInstant));
}
```

- Workflows depending on one operation take that `Func` alone
- Framework entry points call one workflow of the record and translate its `Fin`
- Capabilities many workflows share sit in a runtime record behind `Has<Eff<RT>, T>`

## [06]-[END_TO_END_FLOW]

Workflows receive input, refine it into typed values, decide through pure functions, then persist and communicate:
- Expected rejections and missing rows enter the `IO` error channel through `IO.lift(Fin<A>)`, and later steps run on success alone
- Query clauses bind each stage once and keep it inspectable, where a fluent chain hides which stage changed a value
- Saving a state and sending a notification can fail between both operations, as composition adds no atomicity
- Database transactions cannot undo an external call, and a process failing between the call and its commit leaves the call done
- Multi-system flows persist combined work atomically, process it until each effect completes, and make repeat execution idempotent
