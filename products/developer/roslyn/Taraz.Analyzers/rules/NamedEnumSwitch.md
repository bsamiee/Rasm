# [TRZS0072]

Suppresses `IDE0072` findings on forms Taraz.Analyzers requires.

## [01]-[RULE]

| [INDEX] | [FIELD]    | [VALUE]                |
| :-----: | :--------- | :--------------------- |
|  [01]   | Name       | `NamedEnumSwitch`      |
|  [02]   | Suppresses | `IDE0072`              |
|  [03]   | Suppressor | `EnumSwitchSuppressor` |

## [02]-[SUPPRESSES]

TRZ3004 owns switch expressions over enums and names each member in arms joined by `or` in place of a fallback arm.
