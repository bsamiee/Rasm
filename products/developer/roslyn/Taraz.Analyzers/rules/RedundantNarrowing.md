# [TRZ1007]

Redundant `As` or downcast operator, delete the narrowing.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `RedundantNarrowing`             |
|  [02]   | Category | `Code.LanguageExt`               |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `RedundantNarrowingRule`         |
|  [05]   | Code fix | `LanguageExtCodeFix`             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Delete `As()`, unary `+`, and `>> lower` narrowings of a `K<F, A>` conversion returning the converted value's type.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` narrows `{1}` to itself, write `{2}`
```
