# [TRZ3023]

Call a static method's target directly when its wrapper forwards every parameter unchanged to another type and each caller binds the same overload.

```csharp
internal static int Shift(int value) => Movement.Step(value);
```

Replace calls to `Shift` with `Movement.Step`.

Method-group references, optional arguments, and wrappers that change types or perform initialization keep their declarations.
