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

Values read from an atom and then written back through a later `Swap` or setter lose writes other threads make between the read and the write, outside `atomic`, `snapshot`, and `serial` transactions.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}.{1}` is read before a separate `{2}` of `{0}`, read in one `Swap`, through `FindOrAdd`, `TryAdd`, or `SwapKey` on `AtomHashMap`, and through before and after pairs of `Ref` under `atomicIO`
```
