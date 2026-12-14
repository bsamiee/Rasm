# [TRZ1005]

`Seq` accumulator copied per step, call `Add`.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `SeqSpread`                      |
|  [02]   | Category | `Code.LanguageExt`               |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `SeqSpreadRule`                  |
|  [05]   | Code fix | `LanguageExtCodeFix`             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

`Seq` fold accumulators and loop locals append through `Add` in place of `[.. <seq>, <item>]`.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` copies `{1}` on every step, write `{1}.Add({2})`
```
