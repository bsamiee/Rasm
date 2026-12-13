# [TRZ3110]

Throwing member with a `Try` sibling, call the `Try` form.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `TrySibling`                     |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `TrySiblingAnalyzer`             |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Members whose declaring type also declares `Try<Name>` (`TryGetValue` for an indexer) taking the member's parameters, then an `out` of its result, and returning `bool` throw on the input the sibling refuses, which the sibling turns into a value the caller handles.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` throws where `{1}` returns the failure as data, call `{1}`
```
