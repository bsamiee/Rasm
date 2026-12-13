# [TRZ3119]

Imperative statement, write the expression form.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `Statement`                      |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `StatementAnalyzer`              |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Use queries and folds for traversal, `switch` or `?:` for decisions, and one binding per value. Buffer kernels keep direct writes through span indexers, `ref foreach`, resolved buffer APIs, and ordered span reductions. A seek can position the stream that fills a span, and a delegate can fill a span read by a later buffer write. Local arrays can be filled or shuffled before a return while their references stay in the method. Assignments feeding a buffer write, traversal, or `finally` cleanup stay in the scope owning the work.

With LanguageExt, `Try.lift` and `Run().IfFail(...)` express a returned value and its unconditional fallback. Typed catches narrower than `Exception`, filters, cleanup, asynchronous work, and borrowed values retain their control flow.

Early exits and branches that perform resolved host effects keep their control statements. A referenced `void` contract keeps its implementation shape. `IDE0045`, `IDE0046`, and `IDE0066` own the respective expression conversions.

A catch-all fallback for an array index or built-in arithmetic operation can use `Try.lift(...).Run().IfFail(...)` when the returned expressions can be moved into delegates. Keep the original catch when the fallback observes the exception or the body can call user code. LanguageExt can normalize exception messages and read a custom exception's virtual message during conversion.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` is a {1}, write {2}
```
