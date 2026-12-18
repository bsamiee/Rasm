# [TRZ1015]

Lock on a gate created in the same call excludes no other thread, so lock a gate held in a field or delete the lock.

Analysis covers `lock`, `Lock`, and `Monitor`. Gates captured by a callback, passed to another member, or used with `Monitor.Wait` stay silent.

## [01]-[REPORTS]

```csharp
lock (new object()) _count++;
Lock gate = new();
using Lock.Scope scope = gate.EnterScope();
```

## [02]-[KEEPS]

```csharp
lock (_gate) _count++;
object gate = new();
Action step = () => { lock (gate) _count++; };
```
