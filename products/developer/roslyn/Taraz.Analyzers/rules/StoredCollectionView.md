# [TRZ3118]

Copy or view of a held collection stored, derive it at each use.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `StoredCollectionView`           |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `StoredCollectionViewRule`       |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Instance fields and properties initialized, or assigned in a constructor, with `ToArray`, `AsSpan`, `ToImmutableArray`, `ToSeq`, a lone spread, or a `Memory` over another member of the same type hold a second copy that drifts from the first. A record property redeclared over its own parameter, and a copy of a class parameter no member reads, hold the only one.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` stores a copy or view of held collection `{1}`, derive the view from `{1}` at each use
```
