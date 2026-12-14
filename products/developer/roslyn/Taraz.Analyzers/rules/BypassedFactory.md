# [TRZ3042]

Constructor open beside a factory that refuses its arguments, make the constructor private.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `BypassedFactory`                |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `BypassedFactoryRule`            |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Static factories that test their parameters and return the type inside `Fin`, `Validation`, `Either`, or `Option`, when the constructor they call with those same parameters is as accessible as they are.

Constructors less accessible than their factory, constructors that throw, and factories that test none of their parameters stay silent.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` can refuse these arguments, and the constructor of `{1}` accepts them from the same callers, make the constructor private
```
