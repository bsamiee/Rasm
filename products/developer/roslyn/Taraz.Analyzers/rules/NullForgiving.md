# [TRZ3105]

Null-forgiving operator on a nullable result, lift the absence.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `NullForgiving`                  |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `NullForgivingRule`              |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Members annotated to return null state that their result can be absent. `!` on that result hides the absence and fails later with a null dereference; `Optional(...)` names the outcome. Results an override or interface implementation passes to a host signature that cannot carry null are exempt.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` silences a nullable result, lift it through `Optional` into `Option` or `Fin` with the failure it stands for
```
