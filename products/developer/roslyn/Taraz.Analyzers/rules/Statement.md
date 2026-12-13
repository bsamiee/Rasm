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

Loops become queries and folds, statement conditionals become `switch` or `?:` expressions, and reassigned locals become one binding per value. Ref locals and span element writes in methods taking a span, and `void` overrides of a referenced type's member, stay. Conditionals and switches `IDE0045`, `IDE0046`, and `IDE0066` report stay theirs.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` is a {1}, write {2}
```
