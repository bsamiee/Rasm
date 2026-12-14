# [TRZ1018]

Error message holds an unfilled placeholder, interpolate the value.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `ErrorMessageTemplate`           |
|  [02]   | Category | `Code.LanguageExt`               |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `ErrorMessageTemplateRule`       |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

`Error.New`, `Expected`, `Exceptional`, and records deriving from them pass their message through unformatted, so a literal `{Name}` placeholder reaches the reader as written.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
Error message `{0}` holds a `{Name}` placeholder nothing fills, write an interpolated string `$"..."`, inside `string.Create(CultureInfo.InvariantCulture, $"...")` where a number formats
```
