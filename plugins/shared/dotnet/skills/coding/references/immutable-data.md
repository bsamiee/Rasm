# [IMMUTABLE_DATA]

Covers the snapshot and transition model behind immutability rules, with persistent structures and their costs.

## [01]-[TRANSITIONS]

Entities keep one identity through successive snapshots, and a transition is a function from one snapshot to the next. The case records what a state proves, and a transition that only one state allows takes that case:

```csharp
internal closed record Contract {
    internal sealed record Draft(Id<Contract> Id, Seq<string> Clauses) : Contract;
    internal sealed record Signed(Draft Terms, Instant At) : Contract;

    public static Draft Amended(Draft draft, string clause) => draft with { Clauses = draft.Clauses.Add(clause) };
    public static Signed Sealed(Instant now, Draft draft) => new(draft, now);
}
```

- Concurrent writers of a shared object lose updates and expose half-written combinations of its fields, and one reference to a snapshot swaps whole
- Accumulators local to one function stay invisible to its callers, and `Fold` states them as a seed and a step

## [02]-[SNAPSHOTS]

Factories copy a mutable input collection into a persistent one at the boundary, and nested fields update through a lens:

```csharp
internal sealed record Address(string City, string Street);

internal sealed record Person(string Name, Address Home, Seq<string> Tags) {
    public static readonly Lens<Person, string> City = lens(
        Lens<Person, Address>.New(static person => person.Home, static home => person => person with { Home = home }),
        Lens<Address, string>.New(static home => home.City, static city => home => home with { City = city }));

    public static Person Read(string name, Address home, IReadOnlyList<string> tags) => new(name, home, toSeq(tags).Strict());
    public static Person Moved(string city, Person person) => City.Set(city, person);
}
```

- `toSeq` over a list reads it on demand, and `Strict()` copies it out of reach of later changes
- Shallow copies are safe when each shared child is immutable, a read-only interface over a mutable collection is not
- Copies share unchanged children, and an update allocates its changed values and their parents alone

## [03]-[PERSISTENT_TREES]

`Map<K, V>` associates an entity identity with its current snapshot in a balanced tree. An update rebuilds the `O(log n)` path from the root to its key and shares each other subtree, so earlier versions stay readable:

```csharp
internal static class Registry {
    public static Map<Id<Contract>, Contract> Replaced(Map<Id<Contract>, Contract> contracts, Id<Contract> id, Func<Contract, Contract> next) =>
        contracts.TrySetItem(id, next);
}
```

- `Add` throws for a present key and `SetItem` for an absent one, and `AddOrUpdate` and `TrySetItem` accept both
- `Cons` keeps the newest entry of a `Seq<A>` at its front, and a long history folds in place of direct recursion

Use `dotnet:languageext` for collection representations and operation costs.
