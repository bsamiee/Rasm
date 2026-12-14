# [TRZ1009]

`Option` to nullable outside its conversion member, call `ValueUnsafe` or `ToNullable` by element kind.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `OptionHandlerNullable`          |
|  [02]   | Category | `Code.LanguageExt`               |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `OptionHandlerRule`              |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

`Option` converts to a nullable through `ValueUnsafe` for a reference element and `ToNullable` for a value element. An identity match, `Case` cast, or `IsSome` conditional can restate the conversion. A match that projects the value keeps its handler. Choose a fallback explicitly when `None` must yield a nonnullable value.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`Option` value `{0}` reaches a nullable outside its conversion member, write `{1}`
```
