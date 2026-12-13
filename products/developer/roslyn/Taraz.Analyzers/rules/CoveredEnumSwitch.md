# [TRZS8524]

Suppresses `CS8524` findings on forms Taraz.Analyzers requires.

## [01]-[RULE]

| [INDEX] | [FIELD]    | [VALUE]                |
| :-----: | :--------- | :--------------------- |
|  [01]   | Name       | `CoveredEnumSwitch`    |
|  [02]   | Suppresses | `CS8524`               |
|  [03]   | Suppressor | `EnumSwitchSuppressor` |

## [02]-[SUPPRESSES]

Switch expressions naming every declared member of a non-`[Flags]` enum hold no discard arm, which TRZ3002 deletes, and CS8509 still reports a switch missing a named member.
