# [TRZ3040]

Outcome of a call dropped while its `out` value is read, test the outcome.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `DroppedOutcome`                 |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `DroppedOutcomeRule`             |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Calls used as a statement or assigned to `_` that return `bool` and write an `out` argument a later expression reads.

`Try` methods state in their name that the argument holds a default after a failure, and `TryFormat` into a buffer of known size cannot fail, so both stay silent.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` answers whether it worked and the answer is dropped, so `{1}` is read after a failure too, test the answer first
```
