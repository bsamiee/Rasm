# [TRZS1034]

Suppresses `CA1034` findings on forms Taraz.Analyzers requires.

## [01]-[RULE]

| [INDEX] | [FIELD]    | [VALUE]                     |
| :-----: | :--------- | :-------------------------- |
|  [01]   | Name       | `NestedUnionCase`           |
|  [02]   | Suppresses | `CA1034`                    |
|  [03]   | Suppressor | `NestedUnionCaseSuppressor` |

## [02]-[SUPPRESSES]

A case can sit inside its Thinktecture union, C# closed hierarchy, or abstract hierarchy that requires an assembly-local override. Callers name the case through its owner.
