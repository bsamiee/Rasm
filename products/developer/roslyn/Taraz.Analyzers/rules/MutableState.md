# [TRZ3018]

State changes after construction, write `init`, `readonly`, or `static readonly`.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `MutableState`                   |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `MutableStateAnalyzer`           |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Instance setters, non-readonly fields of records and visible fields of classes and structs, required fields, and positional record structs without `readonly` let state change after construction, and static fields without `readonly` or `const`, static events, and static properties with a setter hold state every caller in the process writes. Overrides, explicit interface implementations, writable collection properties, private setters of classes, internal setters of derived classes, and visible static fields CA2211 owns stay.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` holds {1} state that changes after construction, write {2}
```
