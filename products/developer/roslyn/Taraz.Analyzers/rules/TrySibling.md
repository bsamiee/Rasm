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

The rule reports an unchecked lookup into a caller-supplied dictionary, a parse of caller-supplied input, or a binary read with insufficient or unverified width. It also reports calls to source methods that delegate to a matching `Try` operation and throw when it returns false.

The replacement must be accessible and return `bool` with the same inputs and an `out` parameter for the result. Proven width, a matching key guard, and keys carried by a derived table leave the access direct.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` throws where `{1}` returns the failure as data, call `{1}`
```
