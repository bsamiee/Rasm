# [TRZ3023]

Call a static method's target directly when its wrapper forwards every parameter unchanged to another type and each caller binds the same overload.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                     |
| :-----: | :------- | :-------------------------- |
|  [01]   | Name     | `ForwardingMethod`          |
|  [02]   | Category | `Code.CSharp`               |
|  [03]   | Severity | Error                       |
|  [04]   | Analyzer | `SingleReaderRule`          |
|  [05]   | Code fix | None                        |
|  [06]   | Reported | At the end of a compilation |

## [02]-[REFUSES]

```csharp
internal static int Shift(int value) => Movement.Step(value);
```

Replace calls to `Shift` with `Movement.Step`.

Method-group references, optional arguments, and wrappers that change types or perform initialization keep their declarations.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` forwards its arguments unchanged to `{1}`, call `{1}` directly
```
