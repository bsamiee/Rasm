# [TRZ1001]

Explicit result lift, write the value.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `ResultLift`                     |
|  [02]   | Category | `Code.LanguageExt`               |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `ResultLiftAnalyzer`             |
|  [05]   | Code fix | `LanguageExtCodeFix`             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Implicit conversions replace `Fin`, `Either`, `Validation`, or `Try` factory calls, case constructions, and arm casts when overloads and arm types hold. Keep syntax observed by an expression tree or `CallerArgumentExpression`.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` restates implicit conversion of `{1}` to `{2}`, write `{1}`
```
