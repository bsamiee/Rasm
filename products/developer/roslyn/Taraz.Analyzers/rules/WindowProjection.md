# [TRZ3030]

`TRZ3030` reports a sliding window that allocates a new list for each step when its immediate consumer only reads indexed values.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `WindowProjection`               |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `WindowProjectionRule`           |
|  [05]   | Code fix | `TarazCodeFix`                   |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REPORTED]

```csharp
int[] changes = samples.Window(2).Select(static pair => pair[1] - pair[0]).ToArray();
```

## [03]-[REBUILT]

```csharp
const int width = 2;
int[] changes = samples.Length < width
    ? []
    : samples.Window(width, static pair => pair[1] - pair[0]).ToArray();
```

Span-selector overload allocates one buffer of the requested width even when the source is too short to form a window. Check source length when width can exceed it. Keep traversal local because enumerators from the same buffered sequence share that buffer. Keep independent windows that escape into results. The rule leaves open-ended sources alone because the overloads advance at different times and advancing can have side effects.

## [04]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
Pass the projection to `Window` and reuse one buffer across the traversal
```
