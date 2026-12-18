# [TRZ3142]

Captured state changed by callbacks that run at the same time, return each result or keep state per worker.

Parallel loops and parallel queries run callbacks on separate threads. Reports cover read-modify-write assignments, edits of framework collections, and shared `Random` instances. Callbacks using a lock type are left alone.

## [01]-[REPORTS]

```csharp
int total = 0;
Parallel.For(0, rows.Length, row => total += rows[row].Count);
```

## [02]-[KEEPS]

```csharp
int total = 0;
Parallel.For(0, rows.Length, row => Interlocked.Add(ref total, rows[row].Count));

int[] counts = new int[rows.Length];
Parallel.For(0, rows.Length, row => counts[row] = rows[row].Count);
```
