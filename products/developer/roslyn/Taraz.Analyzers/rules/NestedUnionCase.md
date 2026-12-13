# [TRZS1034]

Suppresses `CA1034` findings on forms Taraz.Analyzers requires.

## [01]-[RULE]

| [INDEX] | [FIELD]    | [VALUE]                     |
| :-----: | :--------- | :-------------------------- |
|  [01]   | Name       | `NestedUnionCase`           |
|  [02]   | Suppresses | `CA1034`                    |
|  [03]   | Suppressor | `NestedUnionCaseSuppressor` |

## [02]-[SUPPRESSES]

Thinktecture union cases nest inside the union they close over, and callers name each case through its union.
