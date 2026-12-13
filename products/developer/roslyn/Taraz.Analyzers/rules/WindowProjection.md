# [WINDOW_PROJECTION]

`TRZ3030` reports a sliding window that allocates a new list for each step when its immediate consumer only reads indexed values.

## [01]-[REPORTED]

```csharp
int[] changes = samples.Window(2).Select(static pair => pair[1] - pair[0]).ToArray();
```

## [02]-[REBUILT]

```csharp
const int width = 2;
int[] changes = samples.Length < width
    ? []
    : samples.Window(width, static pair => pair[1] - pair[0]).ToArray();
```

Span-selector overload allocates one buffer of the requested width even when the source is too short to form a window. Check source length when width can exceed it. Keep traversal local because enumerators from the same buffered sequence share that buffer. Keep independent windows that escape into results. The rule leaves open-ended sources alone because the overloads advance at different times and advancing can have side effects.
