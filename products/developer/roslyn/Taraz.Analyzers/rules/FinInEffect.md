# [TRZ1019]

Result value inside an effect, fail through the effect.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `FinInEffect`                    |
|  [02]   | Category | `Code.LanguageExt`               |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `FinInEffectRule`                |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

`IO<Fin<A>>`, `Eff<RT, Validation<E, A>>`, and their `K` forms carry 2 failure channels, so callers test the inner result beside the failure the effect already raises.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` holds failure in a result value beside the effect failure channel, return `IO<A>` or `Eff<RT, A>`, lift `Fin` or `Either` through `IO.lift` and `Validation` or `Try` through `ToFin`, and leave `FinT<IO>` `Apply` and `Traverse`, which run effects concurrently and join errors, through `.Run().As().Bind(IO.lift)`
```
