# [TRZ1013]

`Catch` predicate bypassed by an evaluated failure, apply it through `@catch`.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `CatchPredicate`                 |
|  [02]   | Category | `Code.LanguageExt`               |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `CatchPredicateRule`             |
|  [05]   | Code fix | `LanguageExtCodeFix`             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

`IO` failure cases bypass the predicate passed to `Catch`, the catch operator applies the predicate before invoking recovery.

## [03]-[MESSAGE]

Diagnostics read:

```text
`Catch` ignores its predicate for an evaluated failure, use `| @catch(...)`
```
