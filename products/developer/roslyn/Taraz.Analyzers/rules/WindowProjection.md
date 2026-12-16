# [TRZ3030]

Pass an immediately consumed projection to the matching window overload.

The projection must use the matching window overload. `WindowLeft` and `WindowRight` can yield a single element, so only index zero is safe throughout those projections.

## [01]-[REPORTS]

```csharp
int[] changes = samples.Window(2).Select(static pair => pair[1] - pair[0]).ToArray();
int[] first = samples.WindowLeft(3).Select(static window => window[0]).ToArray();
```

## [02]-[KEEPS]

```csharp
IList<int>[] windows = samples.Window(2).Select(static pair => pair).ToArray();
IList<int>[] partial = samples.WindowRight(3).Select(static window => window).ToArray();
```
