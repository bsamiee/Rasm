# [TRZ3001]

Private member with one reader, fold it into the reader.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                     |
| :-----: | :------- | :-------------------------- |
|  [01]   | Name     | `SingleReader`              |
|  [02]   | Category | `Code.CSharp`               |
|  [03]   | Severity | Error                       |
|  [04]   | Analyzer | `SingleReaderRule`          |
|  [05]   | Code fix | `TarazCodeFix`              |
|  [06]   | Reported | At the end of a compilation |

## [02]-[REFUSES]

Inline private constants and `Contains` sets their type reads once when inlining keeps each name word, and fold private members with one read into the reader, block-bodied, generic, and async methods included, substituting inferred type arguments and inlining awaits.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
Fold `{0}` into its one reader `{1}` and rebuild `{1}` around it
```
