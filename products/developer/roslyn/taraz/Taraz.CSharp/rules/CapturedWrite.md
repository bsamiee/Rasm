# [TRZ3104]

Callback value passed out through a captured write, so return it in the result.

Overrides of collection mutators carry the same write as the member they override. Nested queries own their own writes. Counters a callback increments on every run record calls and are left alone.

## [01]-[REPORTS]

```csharp
int total = 0;
items.Iter(item => total += item.Count);
return total;
```

## [02]-[KEEPS]

```csharp
items.Iter(item => {
    int total = item.Count;
    log.Write(total);
});

int runs = 0;
items.Iter(_ => runs++);
Assert.Equal(items.Count, runs);

private readonly List<Row> _rows = new();

internal int Count => _rows.Count;

internal void Registered(Seq<Row> rows) => rows.Iter(row => _rows.Add(row));

IO<Seq<Change>> Applied(Seq<Change> changes)
    => from journal in atomIO(Seq<Change>())
       from applied in changes.TraverseM(change => change.Run.Bind(_ => journal.SwapIO(held => held.Add(change)))).As()
           .Catch(error => Undone(journal.Value) >> IO.fail<Seq<Change>>(error)).As()
       select applied;

Source Deferred(Source source) {
    Atom<Seq<int>> pending = Atom(Seq<int>());
    return new(pending.ValueIO, value => source.Read.Bind(_ => pending.SwapIO(held => held.Add(value))).Map(static _ => unit));
}
```
