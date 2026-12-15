# [TRZ3030]

Sliding window allocated for each step of a projection read at once, pass the projection to `Window`.

## [01]-[REPORTS]

```csharp
int[] changes = samples.Window(2).Select(static pair => pair[1] - pair[0]).ToArray();
```

## [02]-[KEEPS]

```csharp
IList<int>[] windows = samples.Window(2).Select(static pair => pair).ToArray();
```
