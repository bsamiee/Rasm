# [TRZ3022]

Global namespace qualifier, import the name.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `AliasQualifier`                 |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `QualifiedNameRule`              |
|  [05]   | Code fix | `TarazCodeFix`                   |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Import the intended namespace where it resolves directly, and rename a source declaration that hides it. A name a reference hides keeps its qualifier.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` uses the global namespace qualifier, resolve namespace and type conflicts at their owning declarations and import the required type or namespace with `using`
```
