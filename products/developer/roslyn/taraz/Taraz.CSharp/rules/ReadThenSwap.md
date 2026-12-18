# [TRZ1022]

`Swap` writing a value computed from an earlier read of the same atom overwrites concurrent changes, so read inside the transition.

Values read before an unconditional write and released after it leak whatever another thread stored in between. `nameof` expressions hold text and supply no cell value.

## [01]-[REPORTS]

```csharp
int observed = cell.State.Value;
cell.State.Swap(_ => observed + 1);
static IO<int> Raised(Atom<int> state) => from observed in state.ValueIO from next in state.SwapIO(_ => observed + 1) select next;
static IO<Unit> Emptied(Atom<Seq<Stream>> open) =>
    from held in open.ValueIO
    from cleared in open.SwapIO(static _ => [])
    from released in IO.lift(() => held.Iter(static stream => stream.Dispose()))
    select released;
```

## [02]-[KEEPS]

```csharp
cell.State.Swap(current => current + 1);
int copied = source.State.Value;
target.State.Swap(_ => copied);
```
