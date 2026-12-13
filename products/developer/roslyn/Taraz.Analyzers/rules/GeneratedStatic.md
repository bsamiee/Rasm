# [TRZS1000]

Suppresses `CA1000` findings on forms Taraz.Analyzers requires.

## [01]-[RULE]

| [INDEX] | [FIELD]    | [VALUE]                     |
| :-----: | :--------- | :-------------------------- |
|  [01]   | Name       | `GeneratedStatic`           |
|  [02]   | Suppresses | `CA1000`                    |
|  [03]   | Suppressor | `NestedUnionCaseSuppressor` |

## [02]-[SUPPRESSES]

Thinktecture generates static factories and members on generic types. Its generated complex value objects also call the concrete `IValidationError<T>.Create` implementation to report a null member. This implementation is identified through the bound interface contract on the error type.
