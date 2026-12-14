# [TRZ1104]

Throwing factory on caller data, return `Fin` through `Validate`.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `ThrowingFactory`                |
|  [02]   | Category | `Code.Thinktecture`              |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `ThrowingFactoryRule`            |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Outside static initializers, pass caller data to `Validate` when a value object implements the `ValidateFactoryArguments` partial hook. Inside that hook, assign `validationError`. Avoid `throw`, exception helpers, throwing factories, `Get`, `Parse` and explicit key conversions.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` throws on {1}, {2}
```
