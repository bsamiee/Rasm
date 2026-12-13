# [TRZ3004]

Catch-all arm or fallback branch over enum, name each member.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `FallbackCatchAll`               |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `CatchAllArmAnalyzer`            |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Name the remaining enum members when a fallback gives them one result. Join members that share a result with `or`. This applies to switch expressions and to `==` or `is` chains testing one value twice or covering all but one member. A result computed from the remaining value can distinguish the cases. Flags keep their combinations.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
Catch-all arm or fallback branch over `{0}` maps {1} to one result, name {1} in switch arms joined by `or` per shared result
```
