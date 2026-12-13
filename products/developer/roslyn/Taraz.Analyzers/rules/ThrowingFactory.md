# [TRZ1104]

Throwing factory on caller data, return `Fin` through `Validate`.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `ThrowingFactory`                |
|  [02]   | Category | `Code.Thinktecture`              |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `ThrowingFactoryAnalyzer`        |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Generated `Create` on validating value objects takes no caller data outside static initializers, and `ValidateFactoryArguments` holds no `throw`, exception throw helper, throwing `Create`, `Get`, or `Parse`, or explicit conversion from a key.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` throws on {1}, {2}
```
