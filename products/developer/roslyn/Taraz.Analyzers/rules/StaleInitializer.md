# [TRZ3038]

Derived record member stored at construction, compute it from the members.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                     |
| :-----: | :------- | :-------------------------- |
|  [01]   | Name     | `StaleInitializer`          |
|  [02]   | Category | `Code.CSharp`               |
|  [03]   | Severity | Error                       |
|  [04]   | Analyzer | `StaleInitializerRule`      |
|  [05]   | Code fix | `TarazCodeFix`              |
|  [06]   | Reported | At the end of a compilation |

## [02]-[REFUSES]

Auto-property and field initializers of a record that read a positional parameter another member exposes with `init` or `set`. Write an expression body, or build the value in the method that needs it. The fix applies to value types and strings, as a reference type would give each read a new instance.

Records no `with` changes inside the compilation stay silent unless they are public, as do properties that redeclare their own parameter and initializers over constants.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` is computed from `{1}` once and copied by `with`, so a copy with another `{1}` keeps the old value, compute it on read
```
