# [TRZ1022]

`Swap` writing a value computed from an earlier read of the same atom overwrites concurrent changes, so read inside the transition.

A `nameof` expression in the update carries text and cannot supply an earlier cell value.

## [01]-[REPORTS]

```csharp
int observed = cell.State.Value;
cell.State.Swap(_ => observed + 1);
```

## [02]-[KEEPS]

```csharp
cell.State.Swap(current => current + 1);
int copied = source.State.Value;
target.State.Swap(_ => copied);
```
