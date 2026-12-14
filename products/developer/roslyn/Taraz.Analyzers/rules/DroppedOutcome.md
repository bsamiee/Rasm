# [TRZ3040]

Outcome of a call dropped while its `out` object is dereferenced, test the outcome.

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

Calls used as a statement or assigned to `_` that return `bool` and write an `out` object whose member a later expression reads, where the declaring assembly has no nullable annotations and the compiler stays silent.

Value arguments stay silent, as a `bool` beside one often states where the value came from (a fallback tolerance, an attached pin) and the value holds either way.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` answers whether it worked and the answer is dropped, so `{1}` is null and dereferenced after a failure, test the answer first
```
