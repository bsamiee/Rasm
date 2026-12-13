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

Keyed smart enums generate `Get` and `TryGet` over a frozen lookup, so a LINQ or LanguageExt search of `Items` comparing each item's key restates the lookup as a scan.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` scans every `{1}` item for a key, call generated `{1}.Get(<key>)`, or `{1}.TryGet(<key>, out var <item>)` where the key can miss
```
