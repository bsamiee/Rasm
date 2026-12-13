# [TRZS1000]

Suppresses `CA1000` findings on forms Taraz.Analyzers requires.

## [01]-[RULE]

| [INDEX] | [FIELD]    | [VALUE]                     |
| :-----: | :--------- | :-------------------------- |
|  [01]   | Name       | `GeneratedStatic`           |
|  [02]   | Suppresses | `CA1000`                    |
|  [03]   | Suppressor | `NestedUnionCaseSuppressor` |

## [02]-[SUPPRESSES]

Thinktecture generates static factories and members on its generic types, which callers reach through the type's arguments.
