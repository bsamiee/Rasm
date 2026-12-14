# [TRZ3110]

Throwing member with a `Try` sibling, call the `Try` form.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `TrySibling`                     |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `TrySiblingRule`                 |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Diagnostics report unchecked lookups in caller-supplied dictionaries, parses of caller-supplied input, and binary reads with insufficient or unverified width. They also report source methods that call a matching `Try` operation and throw when it returns false.

Use an accessible replacement returning `bool` with the same inputs and an `out` result. Keep direct accesses with proven width, a matching key guard, or keys carried by a derived table.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` throws where `{1}` returns the failure as data, call `{1}`
```
