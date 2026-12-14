# [TRZ3046]

Disposable created for one read inside a lambda, hold it under `using` or `use`.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `UnownedTemporary`               |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `UnownedTemporaryRule`           |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

`new` of a disposable inside a lambda, used only as the receiver of a call or property that returns a number, text, an enum, or nothing.

Method bodies belong to `CA2000`. `Task`, `MemoryStream`, `StringReader`, and `StringWriter` hold no resource and stay silent, as do calls whose result can hold the object.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` is created to read `{1}` and nothing can dispose it afterwards, hold it under `using` or `use`
```
