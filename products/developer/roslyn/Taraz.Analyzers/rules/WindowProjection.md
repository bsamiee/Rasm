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

The span-selector overload allocates one buffer of the requested width even when the source has too few elements to form a window. Check the source length when the width can exceed it. Keep the consuming traversal local because enumerators created from the same buffered sequence share that buffer. Keep independent windows when they escape into the results. The rule leaves open-ended sources alone because advancing an enumerator can have side effects and the two overloads advance at different times.
