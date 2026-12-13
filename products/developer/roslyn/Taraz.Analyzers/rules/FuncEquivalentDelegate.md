# [TRZ3017]

Delegate restates a `Func` or `Action`, use the generic delegate.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `FuncEquivalentDelegate`         |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `FuncEquivalentDelegateAnalyzer` |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Delegates `Func` or `Action` express, with no attribute, `ref`, `out`, `in`, `params`, pointer, optional, or repeated parameter type, no event handler shape, and at most sixteen parameters, add a name the call site does not read.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
Delegate `{0}` restates a `Func` or `Action` signature, use the matching `Func` or `Action`, a delegate repeating a parameter type stays
```
