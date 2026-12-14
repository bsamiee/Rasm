# [TRZ3014]

Alias declaration, use the original name or type shape.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `AliasDeclaration`               |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `QualifiedNameRule`              |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Use the declared name or the original type shape. Resolve collisions in source declarations, namespace imports, or assembly references. The rule reports each authored `using` alias once at its declaration, including aliases that keep the original spelling. `extern alias` is accepted, as it names an assembly the build already gave an alias.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` declares an alias, use the original name or type shape and resolve conflicts at the declaration or reference
```
