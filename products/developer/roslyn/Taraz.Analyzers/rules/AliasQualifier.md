# [TRZ3022]

Global namespace qualifier, import the name.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `AliasQualifier`                 |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `QualifiedNameAnalyzer`          |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Import the intended namespace where it resolves directly. Resolve any conflicting source declarations or dependencies at their origin.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` uses the global namespace qualifier, resolve namespace and type conflicts at their owning declarations and import the required type or namespace with `using`
```
