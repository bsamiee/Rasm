# [TRZ2027]

Render change closes only through an effect finalizer.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `RenderChange`                   |
|  [02]   | Category | `Rhino.RhinoCommon`              |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `RenderChangeRule`               |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Rhino counts each `BeginChange` and requires a corresponding `EndChange` on the same receiver. An already failed LanguageExt `IO` does not attach `Finally`, and cancellation can interrupt the sequence before it runs. Acquire the change and register its release in one protected step, then run the work in the resource scope.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
Register one `{1}` on the same receiver per `{0}` during acquisition in a bracketed resource scope
```
