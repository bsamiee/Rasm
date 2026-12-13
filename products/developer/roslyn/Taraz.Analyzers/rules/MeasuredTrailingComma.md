# [TRZS0007]

Suppresses `MA0007` findings on forms Taraz.Analyzers requires.

## [01]-[RULE]

| [INDEX] | [FIELD]    | [VALUE]                   |
| :-----: | :--------- | :------------------------ |
|  [01]   | Name       | `MeasuredTrailingComma`   |
|  [02]   | Suppresses | `MA0007`                  |
|  [03]   | Suppressor | `TrailingCommaSuppressor` |

## [02]-[SUPPRESSES]

TRZ3117 decides each list's trailing comma from its own opening and closing tokens, `with` initializers included, where MA0007 asks for one on every multi-line list.
