# [TRZ1109]

Smart enum key copied to a string.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `SpanKeyLookup`                  |
|  [02]   | Category | `Code.Thinktecture`              |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `SpanKeyLookupAnalyzer`          |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per operation                    |

## [02]-[REFUSES]

Pass `ReadOnlySpan<char>` or `Span<char>` directly to the corresponding generated `Get`, `TryGet`, or `Validate` overload. The default and built-in string equality comparers let the generated frozen lookup compare the input without materializing a string. A custom comparer may still convert the input to a string inside the generated span overload.

## [03]-[MESSAGE]

```text
Pass the character span directly to `{0}`
```
