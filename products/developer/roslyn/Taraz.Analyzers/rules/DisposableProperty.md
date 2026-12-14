# [TRZ3044]

Property creates a disposable on each read, make it a method.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `DisposableProperty`             |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `DisposablePropertyRule`         |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Non-private getters that return `new` of a type implementing `IDisposable` or `IAsyncDisposable`, directly or through one branch.

Getters that keep the instance (`field ??= new(...)`), tasks, and properties a base type or interface demands stay silent.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` creates a `{1}` on every read and nothing tells the reader to dispose it, make it a method or keep one instance
```
