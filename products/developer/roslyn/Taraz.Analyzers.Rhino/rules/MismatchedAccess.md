# [TRZ2307]

Input read under another `Access` than it declares, match the declaration.

## [01]-[REPORTS]

```csharp
protected override void AddInputs(InputAdder inputs) => inputs.AddNumber("Values", "V", "Values to sum", Access.Twig);

protected override void Process(IDataAccess access) => access.GetItem(0, out double value);
```

## [02]-[KEEPS]

```csharp
protected override void AddInputs(InputAdder inputs) => inputs.AddNumber("Values", "V", "Values to sum", Access.Twig);

protected override void Process(IDataAccess access) => access.GetTwig(0, out Twig<double> values);
```
