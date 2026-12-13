# [TRZS1034]

Suppresses `CA1034` findings on forms Taraz.Analyzers requires.

## [01]-[RULE]

| [INDEX] | [FIELD]    | [VALUE]                     |
| :-----: | :--------- | :-------------------------- |
|  [01]   | Name       | `NestedUnionCase`           |
|  [02]   | Suppresses | `CA1034`                    |
|  [03]   | Suppressor | `NestedUnionCaseSuppressor` |

## [02]-[SUPPRESSES]

Place cases inside their Thinktecture union, closed C# hierarchy, or abstract hierarchy requiring an assembly-local override. Callers name each case through its owner.
