# [TRZ1027]

`TraverseM` over `IO` costs the square of the length, run the steps in one loop.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `QuadraticTraversal`             |
|  [02]   | Category | `Code.LanguageExt`               |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `QuadraticTraversalRule`         |
|  [05]   | Code fix | `TarazCodeFix`                   |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

`seq.TraverseM(f)` with `f` returning `IO` binds each step inside every step before it. 256 elements take 8.6 MB and 3.6 ms where one loop takes 92 KB and 0.03 ms. Await the steps in one loop inside `IO.liftAsync`, or call an extension of the solution declared as `IO<Seq<B>> <Name>(this Seq<A>, Func<A, IO<B>>)`, which the fix writes when it finds one in scope.

`Option.TraverseM` runs one effect, `Traverse` starts every effect before it awaits one, and `TraverseM` under `Fin` is linear, so each stays silent. A step that calls `use` is reported with no fix, as the loop releases its resources in another order.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` re-wraps every earlier step for each element, {1}
```
