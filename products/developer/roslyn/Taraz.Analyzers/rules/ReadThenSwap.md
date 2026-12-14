# [TRZ1022]

Atom read before a separate write, read inside one transition.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `ReadThenSwap`                   |
|  [02]   | Category | `Code.LanguageExt`               |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `ReadThenSwapRule`               |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

`Swap` can overwrite concurrent changes when it builds a replacement from a separate read. A read must still reach an update of its own atom.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{2}` on `{0}` depends on the separate read `{1}`, derive the update inside one `Swap`, `SwapKey`, or `atomicIO` transaction
```
