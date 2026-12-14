# [TRZ3043]

Release creates the value it releases, test whether it was created.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `TeardownConstruction`           |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `TeardownConstructionRule`       |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Reads of `Lazy<T>.Value`, `ThreadLocal<T>.Value`, or a property whose getter assigns through `??=`, inside `Dispose`, `DisposeAsync`, or a finalizer.

Members that test `IsValueCreated`, or that read the field the getter assigns, stay silent.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` creates its value when nothing read it before, inside `{1}`, {2}
```
