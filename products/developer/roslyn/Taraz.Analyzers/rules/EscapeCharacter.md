# [TRZ3116]

Escape character spelled by its code point, write `\e`.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `EscapeCharacter`                |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `EscapeCharacterRule`            |
|  [05]   | Code fix | `ExpressionsCodeFix`             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

C# 13 and later write U+001B as `\e` in character and string literals, in place of a `\u001B`, `\U0000001B`, or `\x1B` escape, a cast of its code point to `char`, `Convert.ToChar`, or `char.ConvertFromUtf32`.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` spells the escape character by its code point, write `\e`
```
