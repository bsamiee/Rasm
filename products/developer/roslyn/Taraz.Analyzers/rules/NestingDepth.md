# [TRZ3047]

Fourth nesting level, rebuild the nested steps as one chain.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `NestingDepth`                   |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `NestingDepthRule`               |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Loops, `switch` statements and expressions, `if` statements, conditional expressions, and callbacks holding more than one statement or a branch each open a level inside the member declaring them, and the fourth level reports.

```csharp
foreach (Item item in items)
    if (item.Ready)
        while (item.Pending)
            item = item.Step() switch { { Done: true } done => done, var next => next.Retry() };
```

## [03]-[ACCEPTS]

`else if` branches, conditionals in another's false arm, one-arm `var` switches, and constructs in a condition or governing expression open no level. Conditionals with an arm holding no value (`null`, `default`, `[]`, a zero enum member, LanguageExt `None`, or a collection type's own `Empty`) open none, as the other arm holds one step.

## [04]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` opens a fourth nesting level, rebuild nested decisions, loops, or callbacks as one switch expression, query expression, or pipeline over their inputs
```
