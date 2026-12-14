# [TRZ3121]

Query binds a value only to return it, call `Bind` or `SelectMany`.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `QueryBind`                      |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `QueryBindRule`                  |
|  [05]   | Code fix | `TarazCodeFix`                   |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Queries of 2 `from` clauses selecting their second range variable unchanged compile to `SelectMany` with an extra projection, where `Bind`, or `SelectMany` when no `Bind` applies, states the one continuation.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` binds `{1}` only to return it, write `{2}.{3}({4} => {5})`
```
