# [TRZ2313]

`IDataAccess.GetItem` tests the stored item against its type argument and converts nothing except an `int` to an enumeration. Reading a `double` parameter as `float` returns false for every item.

Read the type the parameter holds, then convert the value. `GetPear` converts through the conversion server. The diagnostic resolves a constant index to the slot `AddInputs` declares. Parameters accepting more than one type (`SurfaceParameter`, `CurveParameter`) are not reported.

## [01]-[REPORTS]

```csharp
protected override void AddInputs(InputAdder inputs) => inputs.AddNumber("Width", "W", "Frame width");

protected override void Process(IDataAccess access) => access.GetItem(0, out float width);
```

## [02]-[KEEPS]

```csharp
protected override void AddInputs(InputAdder inputs) => inputs.AddNumber("Width", "W", "Frame width");

protected override void Process(IDataAccess access) => access.GetItem(0, out double width);
```
