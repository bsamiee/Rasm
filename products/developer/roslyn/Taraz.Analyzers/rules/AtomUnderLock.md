# [TRZ1015]

Atom write under a lock on a gate no other code takes gains nothing, so drop the lock and keep the atom update.

A local gate created outside a callback can synchronize repeated executions of that callback, even when it has only one syntactic use.

## [01]-[REPORTS]

```csharp
lock (new object()) {
    state.Swap(static current => current + 1);
}
```

## [02]-[KEEPS]

```csharp
lock (_gate) {
    state.Swap(static current => current + 1);
    _version++;
}
object gate = new();
Action step = () => { lock (gate) state.Swap(static current => current + 1); };
```
