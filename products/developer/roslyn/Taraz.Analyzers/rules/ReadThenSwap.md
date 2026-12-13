# [TRZ1022]

Atom read before a separate write, read inside one transition.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `ReadThenSwap`                   |
|  [02]   | Category | `Code.LanguageExt`               |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `ReadThenSwapAnalyzer`           |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Updates based on a separate read of the same atom can overwrite changes made between the operations. A read must still reach an update of the same atom instance.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{1}` is read outside `{2}` on `{0}`, derive the update inside one `Swap`, `SwapKey`, or `atomicIO` transaction
```
