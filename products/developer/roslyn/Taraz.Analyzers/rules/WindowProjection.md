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

## [02]-[REFUSES]

```csharp
int[] changes = samples.Window(2).Select(static pair => pair[1] - pair[0]).ToArray();
```

## [03]-[REBUILT]

```csharp
int[] changes = samples.Window(2, static pair => pair[1] - pair[0]).ToArray();
```

Selector overloads reuse one buffer across the traversal, so the rule reports only a selector reading constant in-range indices and a consumer copying each result before the next step. Open-ended sources stay, as the overloads advance at different times and an advance can have side effects.

## [04]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
Pass the projection to `Window` and reuse one buffer across the traversal
```
