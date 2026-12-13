# [TRZ1108]

Smart enum items scanned for a key, call the generated lookup.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `EnumScan`                       |
|  [02]   | Category | `Code.Thinktecture`              |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `EnumScanAnalyzer`               |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Keyed smart enums generate `Get` and `TryGet` over a frozen lookup. A search of `Items` repeats that lookup when it compares an unchanged key with the generated equality. String keys default to ordinal case-insensitive equality and can declare a different comparer.

The rule recognizes a direct search, a search following one `Where` predicate, and a LanguageExt search over `toSeq(Items)`. It also recognizes the key projected through the generated `IConvertible<TKey>.ToValue`. A search with an extra predicate or caller-supplied default keeps its own behavior.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` searches `{1}.Items` by its key, call `{1}.TryGet(<key>, out var <item>)` or `{1}.Get(<key>)` for a required key
```
