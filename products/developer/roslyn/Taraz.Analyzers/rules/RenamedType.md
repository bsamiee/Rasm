# [TRZ3014]

Using alias renames a type or namespace, write its name at each use.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `RenamedType`                    |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `QualifiedNameAnalyzer`          |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Write types, delegates, and namespaces by their own names, which an alias choosing between 2 imported types of one name keeps, and give a tuple shape a nested `readonly record struct` in the type reading it.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` renames a {1}, write the {1} at each use, a tuple as a nested `readonly record struct` of its owner
```
