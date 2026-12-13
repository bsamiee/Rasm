# [TRZ3119]

Imperative statement, write the expression form.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `Statement`                      |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `StatementAnalyzer`              |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Use queries and folds for traversal, `switch` or `?:` for decisions, and one binding per value. Buffer kernels keep direct writes through span indexers, `ref foreach`, and resolved buffer APIs. Local arrays can be filled or shuffled before a return while their references stay in the method. Assignments that feed buffer writes or advance their traversal stay with the loop.

Referenced `void` contracts keep their implementation shape. `IDE0045`, `IDE0046`, and `IDE0066` own the respective expression conversions.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` is a {1}, write {2}
```
