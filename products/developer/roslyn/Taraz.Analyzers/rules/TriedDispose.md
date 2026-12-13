# [TRZ1024]

Release run through `Try`, acquire through `use`.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `TriedDispose`                   |
|  [02]   | Category | `Code.LanguageExt`               |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `TriedDisposeAnalyzer`           |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

`Try.lift(<dispose>).Run()` discards the release failure and runs the release wherever the call sits, where `use` ties the release to the effect owning the resource.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` releases `{1}` through `Try`, acquire through `use` and release at the owning `Bracket`, `Finally(IO.lift(<release>))` for a release holding no handle
```
