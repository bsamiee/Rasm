# [TRZ1023]

Fallible value unwrapped where its failure can be returned, bind it.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `ThrownFailureInLift`            |
|  [02]   | Category | `Code.LanguageExt`               |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `ThrownFailureInLiftRule`        |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Unwraps that throw on failure (`ThrowIfFail`, `Run`, `RunUnsafe`, `IfFail` with a throwing handler) of a `Fallible` carrier, inside a function returning a result or effect, or inside a thunk whose consumer has an overload taking a function returning the carrier (`IO.lift`, `Try.lift`), turn an expected failure into an exception caught as `Exceptional`.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` throws a failure its function can return as `{1}`, return `{2}` or bind it through `from <x> in {2}` or `Bind`
```
