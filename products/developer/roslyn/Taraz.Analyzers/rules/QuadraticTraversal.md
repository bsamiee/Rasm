# [TRZ1027]

`Seq.TraverseM` over `IO` builds a quadratic chain of binds.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `QuadraticTraversal`             |
|  [02]   | Category | `Code.LanguageExt`               |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `QuadraticTraversalRule`         |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

`seq.TraverseM(f)` with `f` returning `IO` binds each step inside every step before it. The nested continuations make allocation grow quadratically. Traverse the sequence once, awaiting each step in order with the same `EnvIO`. Preserve cancellation, short-circuiting, and the lifetime of resources acquired with `use`. A method signature alone cannot guarantee these properties, so this rule offers no automatic replacement.

`Option.TraverseM` runs one effect. `Traverse` allows concurrency. `TraverseM` under `Fin` is linear. The rule leaves all three alone.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` wraps every earlier step again. Use an ordered, linear traversal that shares the `IO` environment
```
